import Foundation

/// Uploads the pending batches, oldest first, and handles what the ingress answers: refusals count
/// toward `MAX_BATCH_ATTEMPTS`, a throttle holds every upload, and a batch's custom-event mapping is
/// registered before the batch itself.
///
/// Runs on the send thread only, and so does every read and write of its state (`headBatchAttempts`,
/// `throttledUntil`, `ceMapVersion`), which is why it needs no lock.
final class KBatchUploader {

    private static let MAX_BATCHES_PER_CYCLE = 30

    /// How many times the head batch may be refused before its events are dropped and replaced by a
    /// BATCH_DROPPED marker. Bounds the damage from a single un-sendable ("poison") batch, which would
    /// otherwise block the queue behind it indefinitely. The counter is in-memory, so a process
    /// restart gives the batch a fresh budget.
    static let MAX_BATCH_ATTEMPTS = 10

    private let queue: KBatchQueue
    private let network: KTransport
    private let folder: String
    private let nanoClock: () -> Int64

    /// Consecutive refusals of the batch currently at the head of the queue. One counter suffices
    /// because a cycle stops at its first failure, which leaves the offending batch at the head; see
    /// `uploadCycle`.
    private var headBatchAttempts = 0

    /// The `nanoClock` reading before which nothing is uploaded, set by a throttled send.
    private var throttledUntil: Int64

    // The custom-event version the backend is confirmed to have a mapping for. 0 = none confirmed yet.
    private var ceMapVersion: UInt32 = 0

    init(queue: KBatchQueue, network: KTransport, folder: String, nanoClock: @escaping () -> Int64) {
        self.queue = queue
        self.network = network
        self.folder = folder
        self.nanoClock = nanoClock
        self.throttledUntil = nanoClock()
    }

    /// Where the custom-event set of `version` is persisted, so it survives to registration time.
    static func customEventSetPath(in folder: String, version: UInt32) -> String { "\(folder)/\(version).map.gz" }

    /// Nanoseconds the current throttle has left; zero or negative when uploads may go ahead.
    var throttleRemainingNanos: Int64 { throttledUntil - nanoClock() }

    /// Uploads up to `MAX_BATCHES_PER_CYCLE` pending batches, oldest first. Returns false if the cycle
    /// ended on a failure, which is the caller's signal to back off to `IDLE_WAIT_MS`.
    ///
    /// Sending stops at the first batch that doesn't get through, so batches are delivered in order
    /// and none is skipped. The failing batch therefore stays at the head of the queue, which is why
    /// `headBatchAttempts` can be a single counter. Only a *refusal* is counted — an unreachable
    /// server means we never got a verdict, and counting those would turn any offline stretch into
    /// data loss. A throttled batch is not counted either, and while the throttle lasts nothing is sent.
    ///
    /// `testUser` is read only once there is something to send. `isCancelled` is checked after each
    /// batch, since iOS does not give much grace when pausing the app.
    func uploadCycle(testUser: () -> String?, isCancelled: () -> Bool) -> Bool {
        // Skipped, not failed: a throttle that ends before the next wait is chosen must drain, not idle 30 s.
        if throttleRemainingNanos > 0 { return true }

        // Snapshot the head of the queue, then do the HTTP with no lock held.
        let cycle = queue.head(Self.MAX_BATCHES_PER_CYCLE)
        if cycle.isEmpty { return true }
        let tester = testUser()

        let b = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        var numSettled = 0
        var failed = false

        for info in cycle {
            if !queue.load(info, into: b) {
                // Unparseable or already gone: nothing to retry.
                queue.delete(info)
                numSettled += 1
                if isCancelled() { break }
                continue
            }

            // The frame carries the user and data-session ids but not the install id; that comes from
            // the file name, so a batch collected before a `resetState` still goes out under its own.
            b.installId = info.installId

            let result = sendBatch(b, testUser: tester)
            if result == .accepted {
                queue.delete(info)
                numSettled += 1
                if isCancelled() { break }
                continue
            }

            failed = true
            onHeadBatchFailed(info, result, headMoved: numSettled > 0)
            break
        }

        if numSettled > 0 {
            queue.removeHead(numSettled)
            // The batch the counter was tracking is gone.
            if !failed { headBatchAttempts = 0 }
        }
        return !failed
    }

    /// Applies a failed upload of the head batch `info`: a throttle holds every upload, a refusal counts
    /// toward `MAX_BATCH_ATTEMPTS`, and an unreachable server only ends the cycle. `headMoved` means
    /// batches ahead of it settled this cycle.
    private func onHeadBatchFailed(_ info: PendingBatchInfo, _ result: SendResult, headMoved: Bool) {
        // A new head starts its count fresh rather than inheriting the previous head's.
        if headMoved { headBatchAttempts = 0 }
        switch result {
        case .throttled(let throttleWaitMs): throttleUploads(throttleWaitMs)
        case .rejected: onBatchRefused(info)
        default: break
        }
    }

    /// Counts a refusal of the head batch, and past `MAX_BATCH_ATTEMPTS` replaces it with a BATCH_DROPPED marker.
    private func onBatchRefused(_ info: PendingBatchInfo) {
        headBatchAttempts += 1

        // The ingress deliberately keeps recoverable failures non-2xx (a 401/403 during a key
        // rotation, a transient 400) so that we retry them, and ACKs permanently-invalid
        // batches with 200 so we delete them.
        // A refusal means "try again" — but a batch that will never be accepted would hold up
        // the whole queue forever. Past the budget, replace it with a BATCH_DROPPED marker,
        // exactly as the 50 MB cap does: the events are gone either way, and a marker tells the
        // backend a gap exists here instead of the batches simply stopping.
        if headBatchAttempts >= Self.MAX_BATCH_ATTEMPTS {
            KLog.error("Batch \(info.batchNum) was refused \(headBatchAttempts) times; dropping its events.")
            // KMP-3208 tracks a dedicated SEND_FAILED reason, which needs the backend to know that
            // value. TOO_MANY_UNSENT_EVENTS is inaccurate (this batch was refused, it did not
            // overflow the disk cap), but it is a value the backend already understands, so the
            // gap is at least visible rather than reported as something unrecognized.
            queue.replaceWithDropMarker(info, KBatchDropReason.TOO_MANY_UNSENT_EVENTS)
            headBatchAttempts = 0
        }
    }

    /// Holds every upload for the wait the throttled send asked for, or `IDLE_WAIT_MS` without one.
    private func throttleUploads(_ throttleWaitMs: Int64?) {
        let waitMs = throttleWaitMs ?? KEventDispatcher.IDLE_WAIT_MS
        throttledUntil = nanoClock() + waitMs * 1_000_000
        KLog.debug("Uploads paused for \(waitMs) ms by ingress throttling; \(queue.count) batches pending.")
    }

    /// Upload of one batch. Consent states are filtered by the dispatcher.
    private func sendBatch(_ b: KBatch, testUser: String?) -> SendResult {
        // Make sure the backend knows this batch's custom-event mapping before uploading it; if we
        // can't (re)register right now, leave the batch on disk and retry later.
        let registration = ensureCustomEventsRegistered(b.customEventsVersion)
        if registration != .accepted { return registration }
        return network.sendBatch(b, testUser: testUser)
    }

    /// Ensures the backend has the custom-event mapping this batch was built against. Skips work when
    /// the version is 0 or already confirmed this run; otherwise asks the backend whether it has the
    /// mapping and, if not, loads the persisted set from disk and registers it. Returns `.accepted` once
    /// the mapping is confirmed, `.throttled` when the lookup or registration was, and `.unreachable`
    /// (so the caller retries later) for any other failure.
    private func ensureCustomEventsRegistered(_ ceVersion: UInt32) -> SendResult {
        if ceVersion == 0 || ceVersion == ceMapVersion { return .accepted }

        let lookup = network.getCustomEventIds(ceVersion)
        if lookup.isThrottled { return .throttled(throttleWaitMs: lookup.throttleWaitMs) }
        var hasMapping = lookup.hasMapping
        if lookup.needToRegister {
            let path = Self.customEventSetPath(in: folder, version: ceVersion)
            guard let ceSet = KStorage.loadCustomEventSetFromFile(path) else {
                return .unreachable
            }
            let registration = network.registerCustomEvents(
                version: ceSet.version, eventCount: Int(ceSet.eventCount), gzipData: ceSet.gzipData)
            if case .throttled = registration { return registration }
            hasMapping = registration == .accepted
        }
        if !hasMapping { return .unreachable }

        ceMapVersion = ceVersion
        return .accepted
    }
}
