import Foundation

/// Core event-processing engine.
///
/// Design:
///  - **Double-buffered batching.** Events are appended to a `KEventBuffer` (see `record` and the
///    report API in KEventDispatcher+Events.swift). The send thread (`KSendThread`) swaps its batches
///    when signalled (size threshold, app backgrounding, an explicit flush), and `KBatchQueue` slices
///    the collected bytes into `.kwub` sub-batches on disk.
///  - **Durable & offline-first.** Pending batches live on disk and survive restarts; storage is
///    capped at 50 MB (oldest batches are collapsed into a BATCH_DROPPED marker when exceeded).
///  - **Consent-aware.** Nothing is uploaded while consent is `.pending`; a `.denied` decision
///    discards buffered batches without sending, and purges what is already on disk.
///  - **Throttle-aware.** `KBatchUploader` uploads the queue. A *throttled* batch (429/503) never
///    counts toward `MAX_BATCH_ATTEMPTS`: nothing is sent until the server's `Retry-After` (plus
///    jitter) has passed, or `IDLE_WAIT_MS` without a usable header. New events still reach disk
///    meanwhile, but never start an upload early.
///
/// Pause/resume is driven by the platform layer calling `onAppForeground()` / `onAppBackground()`,
/// so this class stays UIKit-free and testable off-device.
///
/// Lock order, where more than one is held: `flushLock` → the queue's lock → the buffer's lock →
/// `consentLock`. Never the reverse. `KSendThread`'s lock is a leaf. Neither `flushLock` nor the
/// queue's lock is held across a network upload.
///
/// `@unchecked Sendable` because its one mutable field is guarded by `consentLock`, and the
/// collaborators guard their own state (the uploader by running on the send thread only). That is
/// what lets the platform layer hand the dispatcher to notification observers, the path-monitor
/// queue and the background-flush thread. Unchecked, so it is an assertion: a new field added
/// outside those locks breaks it silently.
final class KEventDispatcher: @unchecked Sendable {

    static let IDLE_WAIT_MS: Int64 = 30_000

    /// See ``KBatchUploader/MAX_BATCH_ATTEMPTS``.
    static let MAX_BATCH_ATTEMPTS = KBatchUploader.MAX_BATCH_ATTEMPTS

    /// Hard cap on items in one event, so no single event can exceed the slicing threshold.
    static let MAX_ITEMS_PER_EVENT = 512

    /// Hard cap on any string payload, for the same reason (cut points fall only *between* events, so
    /// one event larger than `BATCH_CUTTING_THRESHOLD` could never be split).
    static let MAX_EVENT_STRING_CHARS = 8 * 1024

    /// Serializes collect-and-persist so the send thread and a synchronous crash-path flush cannot
    /// interleave, and keeps a persist out of `switchIdentity`. Held only across *local disk* work —
    /// never across network I/O.
    private let flushLock = NSLock()
    /// Guards `_userConsentState`.
    private let consentLock = NSLock()

    private let sendThread: KSendThread
    private let buffer: KEventBuffer
    private let queue: KBatchQueue
    private let uploader: KBatchUploader

    private var _userConsentState: UserConsentState

    private let workFolder: String
    /// The wall clock, in seconds. Internal because the pause/resume events carry a reading of it.
    let now: () -> Int64

    init(
        workingDirectory: String,
        endpoint: String,
        appSecret: String,
        initialConsent: UserConsentState,
        installId: KGuid,
        initialUserId: KGuid,
        dataSessionId: KGuid,
        proxyAuthBearer: String? = nil,
        customEventSet: CustomEventSet? = nil,
        now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
        // Substitutable so the engine can be unit-tested without a network. Production passes nil and
        // gets the real `KNetwork` (a default that references other init params, which Swift can't
        // express as a default argument value — hence the nil sentinel).
        network: KTransport? = nil,
        // Monotonic nanoseconds. Overridable so a test can hold a throttle on or end it without waiting it out.
        nanoClock: @escaping () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds) },
        // Tests set this false to drive the send/persist logic synchronously via the `_test*` hooks,
        // free of the background thread's 30 s idle backoff. Production always starts it.
        startSendThread: Bool = true
    ) {
        self.workFolder = workingDirectory
        let queue = KBatchQueue(folder: workingDirectory)
        self.queue = queue
        self.uploader = KBatchUploader(
            queue: queue,
            network: network
                ?? KNetwork(baseEndpoint: endpoint, appSecret: appSecret, proxyAuthBearer: proxyAuthBearer),
            folder: workingDirectory, nanoClock: nanoClock)
        self.now = now
        self._userConsentState = initialConsent

        try? FileManager.default.createDirectory(atPath: workingDirectory, withIntermediateDirectories: true)
        KBatchQueue.addInstallIdToLegacyBatchNames(in: workingDirectory, installId: installId)

        // Persist the custom-event set (so it survives to registration time) and stamp its version
        // onto both batches. Version 0 means "no custom events" and short-circuits all custom-event
        // work in the send path.
        let ceSet = customEventSet ?? CustomEventSet()
        if ceSet.version != 0 {
            KStorage.saveCustomEventSetToFile(
                KBatchUploader.customEventSetPath(in: workingDirectory, version: ceSet.version), ceSet)
        }
        let thread = KSendThread()
        self.sendThread = thread
        self.buffer = KEventBuffer(
            installId: installId, userId: initialUserId, dataSessionId: dataSessionId,
            customEventsVersion: ceSet.version,
            testUserName: KStorage.loadTestUserName(Self.testUserFileName(in: workingDirectory)), now: now,
            onReadyToSend: { thread.signal() })

        sendThread.setBody { [weak self] in self?.sendThreadFunc() }
        if startSendThread {
            sendThread.start()
        }
    }

    /// Testing hook: starts the send loop after the test has set up state, so the assertion isn't
    /// racing the thread's first pass. Pair with `startSendThread: false`.
    func _testStartSendThread() {
        sendThread.start()
    }

    func stop() { sendThread.stop() }

    func sendNow() { sendThread.signal() }

    /// Testing hook only; nothing outside the tests reads it.
    var consentState: UserConsentState { userConsentState }

    private var userConsentState: UserConsentState {
        consentLock.lock(); defer { consentLock.unlock() }; return _userConsentState
    }

    /// Records the app's consent decision and returns the resulting state.
    ///
    /// Withdrawal is honoured from **any** state, including `.granted`: GDPR Art. 7(3) is specifically
    /// the right to withdraw at any time, and this is the method a customer wires their opt-out to.
    @discardableResult
    func setUserConsent(_ granted: Bool) -> UserConsentState {
        consentLock.lock()
        switch (granted, _userConsentState) {
        case (true, .notRequired):
            break  // the app declared consent isn't required; granting it explicitly changes nothing
        case (true, _):
            _userConsentState = .granted
        case (false, _):
            _userConsentState = .denied
        }
        let result = _userConsentState
        consentLock.unlock()
        sendNow()
        return result
    }

    /// Called by the platform layer when the app enters the foreground.
    /// Returns true if switched from background to foreground - on startup will return false
    func onAppForeground() -> Bool { sendThread.onAppForeground() }

    /// Called by the platform layer when the app enters the background.
    /// Returns true if in-memory data still needs flushing, so the platform layer should request
    /// background time from the OS.
    func onAppBackground() -> Bool {
        let stoppedThread = sendThread.onAppBackground()
        // The send thread flushes whatever is still in memory as it exits (see the tail of
        // `sendThreadFunc`), so a cancellation can no longer strand events — including one that
        // arrives before the thread has even reached its loop. The platform layer holds a background
        // assertion and calls `waitForBackgroundFlush` until that flush has finished. (The crash path
        // can't wait for a thread at all and uses `persistNow()`.)
        let inBatchHasDataInMem = buffer.hasCollectedData
        if stoppedThread { sendNow() }  // wake the thread so it observes the cancellation promptly
        return inBatchHasDataInMem
    }

    /// Blocks until the flush started by `onAppBackground()` has finished — that is, until the send
    /// thread has written the last in-memory batch to disk and exited — or `timeout` elapses.
    /// - Returns: true if the flush completed, false if the wait timed out (the thread is then still
    ///   running, and whatever it has not written stays in memory for the next launch).
    @discardableResult
    func waitForBackgroundFlush(timeout: DispatchTime) -> Bool {
        sendThread.waitForBackgroundFlush(timeout: timeout)
    }

    // MARK: - Background send loop

    private func sendThreadFunc() {
        queue.loadIfNeeded()

        while !sendThread.isCancelled {
            let serverReachable = sendPendingBatches()
            flushDeferredWrites()

            let signalled = sendThread.wait(nextWaitMillis(uploadsProgressing: serverReachable))

            if sendThread.isCancelled {
                break
            }

            // Persist only when signalled; a timeout is just a retry/drain tick. Collected events
            // reach disk when the batch hits SEND_THRESHOLD (`sendIfNeeded`), when the app
            // backgrounds (this thread's exit flush, plus `persistNow` from the platform layer), on
            // the crash path (`persistNow`), or on an explicit sendNow/consent change. A sub-threshold
            // batch in the foreground therefore stays in RAM until one of those happens, so a 1 ms
            // drain cadence can't spawn a stream of near-empty batch files. The cost: a foreground
            // session ending in a Swift trap, a fatal signal or an OOM/watchdog kill loses those events.
            if signalled {
                collectAndPersist(reduceStorage: true, fromSendThread: true)
            }
        }

        // One last pass on the way out, so nothing is stranded in RAM no matter *how* we left the
        // loop. Two exits reach here and neither flushes on its own:
        //
        //   1. Cancelled during the wait -> `break` above, which sits before `collectAndPersist`.
        //   2. Cancelled before this thread ever reached the loop (the app can background moments
        //      after launch) -> the `while` condition is false on its first evaluation and the body
        //      never runs at all.
        //
        // `reduceStorage: false` for the same reason the crash path uses it: don't make a shutting-
        // down thread wait on a 50 MB scan. The queue was already loaded at the top of this function,
        // so this cannot trigger the expensive first-call directory walk either.
        collectAndPersist(reduceStorage: false, fromSendThread: true)
        flushDeferredWrites()
    }

    /// Wait duration for the next loop iteration: back off when idle, drain fast when there is a
    /// queue. Anything that needs persisting sooner signals the send thread and cuts the wait short.
    private func nextWaitMillis(uploadsProgressing: Bool) -> Int64 {
        // Throttled: sleep until the throttle ends. A signal still wakes the thread to persist, but
        // the uploader sends nothing before then.
        let throttleRemainingNanos = uploader.throttleRemainingNanos
        if throttleRemainingNanos > 0 { return Self.throttleWaitMillis(throttleRemainingNanos) }

        let consentPending = (userConsentState == .pending)
        if !uploadsProgressing || consentPending || queue.isEmpty {
            return Self.IDLE_WAIT_MS
        }
        return 1
    }

    /// The send thread's wait while a throttle has `remainingNanos` left. Rounded up, because a 0 ms
    /// wait parks the thread with no timeout; capped at `IDLE_WAIT_MS`, the usual idle tick.
    static func throttleWaitMillis(_ remainingNanos: Int64) -> Int64 {
        min(Int64((Double(remainingNanos) / 1_000_000).rounded(.up)), IDLE_WAIT_MS)
    }

    /// Swaps the collected batch out and writes it to disk. Runs on the send thread when signalled
    /// (and once more as the thread exits), and synchronously on the crashing/backgrounding thread
    /// via `persistNow()`.
    private func collectAndPersist(reduceStorage: Bool, fromSendThread: Bool) {
        flushLock.lock(); defer { flushLock.unlock() }

        // Everything below assumes the queue has been read off disk (batch numbering, storage
        // accounting). The send thread loads it before its loop, but `persistNow()` callers can get
        // here first. Idempotent, so this is a bare lock acquire on the send-thread path.
        queue.loadIfNeeded()

        let (sendingBatch, consent) = buffer.swap { userConsentState }
        if sendingBatch.data.length == 0 { return }

        // Consent withdrawn (or still Denied): discard rather than persist. Checking here keeps
        // denied-consent events off the disk entirely.
        if consent == .denied {
            sendingBatch.data.setLength(0)
            sendingBatch.cutPositions.removeAll()
            queue.purge()
            return
        }

        sendingBatch.batchEndTime = UInt32(truncatingIfNeeded: now())

        // Storage accounting rewrites files and is only driven from the send thread; the crash path
        // skips it. Being briefly over the cap is fixed on the next launch, whereas making the
        // crashing thread wait for a 50 MB scan is not.
        if reduceStorage && queue.isOverDiskCap() {
            queue.persistDropMarker(for: sendingBatch)
        } else {
            queue.persistSlices(of: sendingBatch)
        }

        // A flush driven from another thread just added files to the queue, so wake the send thread:
        // it may be parked on a 30 s idle wait, and nothing else will tell it.
        if !fromSendThread { sendNow() }
    }

    /// Persists whatever has been collected so far, synchronously, on the calling thread.
    ///
    /// This is the crash path. `sendNow()` only signals the send thread, which then has to win a race
    /// against process death that includes a swap, a slice, a serialize and an `fsync` — so the report
    /// describing the crash was the one event least likely to survive it. Uploading can stay
    /// asynchronous (it happens on the next launch); only the write has to be synchronous.
    func persistNow() {
        collectAndPersist(reduceStorage: false, fromSendThread: false)
    }

    /// One upload cycle, unless consent holds uploads back. See `KBatchUploader.uploadCycle`.
    private func sendPendingBatches() -> Bool {
        if uploadsHeldByConsent() { return true }
        return uploader.uploadCycle(
            testUser: { buffer.testUser },
            isCancelled: { sendThread.isCancelled })
    }

    /// Nothing may leave the device until the app records a decision. Events keep collecting and
    /// being persisted meanwhile; this only holds back the upload. A denial also discards the queue.
    private func uploadsHeldByConsent() -> Bool {
        switch userConsentState {
        case .pending:
            return true
        case .denied:
            queue.purge()
            return true
        default:
            return false
        }
    }

    // MARK: - Collecting events

    /// Writes one event (or a group of them) into the collecting batch. Every event writer goes through
    /// here (KEventDispatcher+Events.swift); see `KEventBuffer.record`.
    func record(_ write: (_ buf: KBuffer, _ timestamp: Int64) -> Void) { buffer.record(write) }

    func setUserId(_ uid: KGuid) { buffer.setUserId(uid) }

    func setTestUserName(_ testerName: String) { buffer.setTestUserName(testerName) }

    /// Performs the disk write deferred by `setTestUserName`. Runs on the send thread, so
    /// `markAsTestUser` never touches the disk on the caller's thread.
    private func flushDeferredWrites() {
        if let tester = buffer.takeTesterToPersist() {
            KStorage.saveTestUserName(Self.testUserFileName(in: workFolder), tester)
        }
    }

    private static func testUserFileName(in folder: String) -> String { "\(folder)/test_user.info" }

    /// Testing hook: a snapshot of the currently-collecting batch's event bytes and its start time.
    /// Not part of the public API; used by unit tests to assert event encoding deterministically.
    func _testSnapshotInBatch() -> (bytes: [UInt8], startTime: UInt32) {
        buffer.snapshot()
    }

    /// Testing hook: how many `.kwub` batches are currently queued on disk.
    func _testPendingCount() -> Int {
        queue.loadIfNeeded()
        return queue.count
    }

    /// Testing hook: loads the queue (once) and runs exactly one upload cycle on the calling thread.
    /// Returns the same "did the cycle make progress" flag the send loop uses. Intended for use with
    /// `startSendThread: false`, so the cycle isn't racing a background thread.
    @discardableResult
    func _testLoadAndSendOnce() -> Bool {
        queue.loadIfNeeded()
        return sendPendingBatches()
    }

    // MARK: - Identity reset

    /// Moves this instance to a new identity: a new install id and data session, and no user id, for
    /// the batches collected from now on. Batches already on disk keep the install id in their names.
    /// Consent and the tester flag are kept.
    func switchIdentity(installId newInstall: KGuid, dataSessionId newSession: KGuid) {
        // `flushLock` keeps out a persist on the send thread, which writes the sending batch outside
        // the buffer's lock.
        flushLock.lock(); defer { flushLock.unlock() }
        buffer.switchIdentity(installId: newInstall, dataSessionId: newSession)
    }
}
