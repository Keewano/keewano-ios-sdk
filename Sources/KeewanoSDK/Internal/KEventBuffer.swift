import Foundation

/// The double buffer events are collected into. `inBatch` takes events from any thread under `lock`;
/// `swap` trades it for `sendingBatch`, which the caller then persists. The caller owns the batch
/// `swap` returns until its next `swap`, so persisting it needs no lock here; the caller serializes
/// swaps.
///
/// `@unchecked Sendable`: every mutable field is touched only under `lock`. `lock` may be followed by
/// whatever `swap`'s `observe` takes, and by `onReadyToSend`'s signal, which is a leaf.
final class KEventBuffer: @unchecked Sendable {

    private static let SEND_THRESHOLD = 1024
    private static let BATCH_CUTTING_THRESHOLD = 50 * 1024

    private let lock = NSLock()
    private var inBatch: KBatch
    private var sendingBatch: KBatch

    // Keep the last current time update. Updated under `lock` and by the calling thread.
    private var frameTimestamp: Int64
    private var userId: KGuid

    private var testUserName: String?
    private var sendTestUserName: String?
    private var testUserNameToPersist: String?

    private let now: () -> Int64
    /// Wakes the send thread: the batch has grown past the send threshold, or there is a write to defer.
    private let onReadyToSend: @Sendable () -> Void

    init(
        installId: KGuid, userId: KGuid, dataSessionId: KGuid, customEventsVersion: UInt32,
        testUserName: String?, now: @escaping () -> Int64, onReadyToSend: @escaping @Sendable () -> Void
    ) {
        let collecting = KBatch(installId: installId, userId: userId, dataSessionId: dataSessionId)
        let sending = KBatch(installId: installId, userId: userId, dataSessionId: dataSessionId)
        collecting.customEventsVersion = customEventsVersion
        sending.customEventsVersion = customEventsVersion
        inBatch = collecting
        sendingBatch = sending
        self.userId = userId
        self.sendTestUserName = testUserName
        self.now = now
        self.onReadyToSend = onReadyToSend
        // Seeded from the clock here, like Android; overwritten by `markBatchStartIfNeeded()` before
        // every event write, so this initial value only matters until the first event.
        frameTimestamp = now()
    }

    /// Runs `write` against the collecting batch under `lock`, with the timestamp the event(s) carry,
    /// then cuts or schedules the batch once it has grown past the send threshold. `write` must not
    /// call back into the buffer.
    func record(_ write: (_ buf: KBuffer, _ timestamp: Int64) -> Void) {
        lock.lock(); defer { lock.unlock() }
        markBatchStartIfNeeded()
        write(inBatch.data, frameTimestamp)
        sendIfNeeded()
    }

    func setUserId(_ uid: KGuid) {
        lock.lock(); defer { lock.unlock() }
        markBatchStartIfNeeded()
        userId = uid
        inBatch.userId = uid
        inBatch.data.writeEventId(frameTimestamp, KEvents.USER_ID_ASSIGNED)
        sendIfNeeded()
    }

    /// Marks this device as a test user. The assignment happens under `lock` because `swap` reads
    /// `testUserName` while holding it; the file write is deferred to the send thread.
    func setTestUserName(_ testerName: String) {
        lock.lock(); defer { lock.unlock() }
        testUserName = testerName
        testUserNameToPersist = testerName
        onReadyToSend()
    }

    /// The tester name `setTestUserName` left for the send thread to write to disk, once.
    func takeTesterToPersist() -> String? {
        lock.lock(); defer { lock.unlock() }
        let tester = testUserNameToPersist
        testUserNameToPersist = nil
        return tester
    }

    /// The tester name the swapped-out batches upload under. Read under `lock`: `swap` *releases* the
    /// previous String when it writes this, so an unsynchronised read could retain an object being
    /// deallocated.
    var testUser: String? {
        lock.lock(); defer { lock.unlock() }
        return sendTestUserName
    }

    var hasCollectedData: Bool {
        lock.lock(); defer { lock.unlock() }
        return inBatch.data.length > 0
    }

    /// Swaps the collecting and sending batches. Returns the batch to persist, and `observe()` evaluated
    /// *at the moment of the swap*, so a decision about that batch cannot rest on a value that changed
    /// in between.
    func swap<T>(_ observe: () -> T) -> (batch: KBatch, observed: T) {
        lock.lock(); defer { lock.unlock() }
        let tmp = sendingBatch
        sendingBatch = inBatch
        inBatch = tmp

        inBatch.batchNum = 0
        inBatch.userId = userId
        inBatch.data.setLength(0)
        inBatch.cutPositions.removeAll()

        if testUserName != nil {
            sendTestUserName = testUserName
            testUserName = nil
        }
        return (sendingBatch, observe())
    }

    /// Moves both batches to a new identity, and drops what was collected since the last swap. The
    /// caller must keep a persist of the sending batch out meanwhile.
    func switchIdentity(installId newInstall: KGuid, dataSessionId newSession: KGuid) {
        lock.lock(); defer { lock.unlock() }
        // `resetState` persisted just before this, so anything in `inBatch` now was reported during the
        // reset: by automatic tracking, or by a caller that fetched the dispatcher before the facade hid
        // it. They may belong to the old identity, so they are dropped rather than relabeled.
        inBatch.data.setLength(0)
        inBatch.cutPositions.removeAll()
        userId = KGuid.empty
        for b in [inBatch, sendingBatch] {
            b.installId = newInstall
            b.userId = KGuid.empty
            b.dataSessionId = newSession
        }
    }

    /// The collecting batch's event bytes and start time, for the dispatcher's testing hook.
    func snapshot() -> (bytes: [UInt8], startTime: UInt32) {
        lock.lock(); defer { lock.unlock() }
        return (inBatch.data.toByteArray(), inBatch.batchStartTime)
    }

    private func markBatchStartIfNeeded() {
        frameTimestamp = now()
        if inBatch.data.length == 0 { inBatch.batchStartTime = UInt32(truncatingIfNeeded: frameTimestamp) }
    }

    private func sendIfNeeded() {
        let size = inBatch.data.length
        if size < Self.SEND_THRESHOLD { return }

        let cuts = inBatch.cutPositions
        let lastCutPos = cuts.isEmpty ? 0 : cuts[cuts.count - 1].pos
        if size - lastCutPos >= Self.BATCH_CUTTING_THRESHOLD {
            inBatch.cutPositions.append(CutPoint(pos: size, lastEventTime: frameTimestamp))
        }
        onReadyToSend()
    }
}
