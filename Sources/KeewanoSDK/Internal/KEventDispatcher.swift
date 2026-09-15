import Foundation
import Synchronization

/// A thread you can wait for.
///
/// Foundation's `Thread` has no join, and *subclassing* it is not portable: swift-corelibs-foundation's
/// `Thread` has overridable members the Linux toolchain refuses to load from a package in Swift 5
/// language mode ("cannot inherit from class 'Thread' … compiled with Swift 6.x"). So this holds a
/// `Thread(block:)` instead of being one; the `DispatchGroup` is the join.
/// `@unchecked Sendable`: after `init` the only stored state is the `Thread` and its `DispatchGroup`,
/// neither of which this type mutates again, and `join()` is the `DispatchGroup.wait` that exists to
/// be called from another thread. Handing one thread's handle to another is the whole point of it.
final class JoinableThread: @unchecked Sendable {
    private let joinGroup: DispatchGroup
    private let thread: Thread

    init(block: @escaping @Sendable () -> Void) {
        // The group has to exist before `self` is fully initialized so the thread body can capture it.
        let group = DispatchGroup()
        joinGroup = group
        thread = Thread {
            defer { group.leave() }
            block()
        }
    }

    var name: String? {
        get { thread.name }
        set { thread.name = newValue }
    }

    func start() {
        joinGroup.enter()
        thread.start()
    }

    func join() {
        joinGroup.wait()
    }

    /// Timed Join: blocks until the thread exits or the specified absolute timeout is reached.
    /// - Parameter timeout: The DispatchTime deadline to stop waiting (e.g., `.now() + 2.0`)
    /// - Returns: `true` if the thread exited successfully; `false` if it timed out.
    @discardableResult
    func join(timeout: DispatchTime) -> Bool {
        switch joinGroup.wait(timeout: timeout) {
        case .success: return true
        case .timedOut: return false
        }
    }
}

/// Core event-processing engine.
///
/// Design:
///  - **Double-buffered batching.** Events are appended to `inBatch` under `swapLock`. A background
///    thread periodically swaps it with `sendingBatch`, slices the collected bytes into `.kwub`
///    sub-batches on disk, and uploads them.
///  - **Durable & offline-first.** Pending batches live on disk and survive restarts; storage is
///    capped at 50 MB (oldest batches are collapsed into a BATCH_DROPPED marker when exceeded).
///  - **Consent-aware.** Nothing is uploaded while consent is `.pending`; a `.denied` decision
///    discards buffered batches without sending, and purges what is already on disk.
///
/// Pause/resume is driven by the platform layer calling `onAppForeground()` / `onAppBackground()`,
/// so this class stays UIKit-free and testable off-device.
///
/// Lock order, where more than one is held: `flushLock` → `queueLock` → `swapLock` → `stateLock`.
/// Never the reverse. `flushLock`/`queueLock` are never held across a network upload.
/// `@unchecked Sendable` because every mutable field is already guarded — by `swapLock`, `flushLock`,
/// `queueLock` or `stateLock`, or by being an `Atomic`. That is precisely the invariant the class was
/// built around (the lock order is documented above), and it is what lets the platform layer hand the
/// dispatcher to notification observers, the path-monitor queue and the background-flush thread.
/// Unchecked, so it is an assertion: a new field added outside those locks breaks it silently.
final class KEventDispatcher: @unchecked Sendable {

    private static let DISK_USAGE_LIMIT = 50 * 1024 * 1024  // 50 MB
    private static let SEND_THRESHOLD = 1024
    private static let BATCH_CUTTING_THRESHOLD = 50 * 1024
    private static let MAX_BATCHES_PER_CYCLE = 30
    private static let BATCH_DROP_THRESHOLD = 70
    private static let IDLE_WAIT_MS: Int64 = 30_000

    /// Upper bound on how long collected events may sit in RAM before being written to disk. Without
    /// it, anything under `SEND_THRESHOLD` is persisted only on backgrounding or an Obj-C exception —
    /// so a session ending in a Swift trap, a fatal signal, or an OOM/watchdog kill (all SIGKILL-class:
    /// no grace period, and not seen by `NSSetUncaughtExceptionHandler`) loses its events, launch
    /// metadata included. MetricKit reports *that* the crash happened next launch, not the lost events.
    static let DEFAULT_FLUSH_INTERVAL_MS: Int64 = 5_000

    /// How many times the head batch may be refused before its events are dropped and replaced by a
    /// BATCH_DROPPED marker. Bounds the damage from a single un-sendable ("poison") batch, which would
    /// otherwise block the queue behind it indefinitely. The counter is in-memory, so a process
    /// restart gives the batch a fresh budget.
    static let MAX_BATCH_ATTEMPTS = 10

    /// Hard cap on items in one event, so no single event can exceed the slicing threshold.
    static let MAX_ITEMS_PER_EVENT = 512

    /// Hard cap on any string payload, for the same reason (cut points fall only *between* events, so
    /// one event larger than `BATCH_CUTTING_THRESHOLD` could never be split).
    static let MAX_EVENT_STRING_CHARS = 8 * 1024

    /// Serializes collect-and-persist so the send thread and a synchronous crash-path flush cannot
    /// interleave. Held only across *local disk* work — never across network I/O.
    private let flushLock = NSLock()
    /// Guards `pendingBatches` and `nextBatchNum`.
    private let queueLock = NSLock()
    /// Guards the double buffer batches as well as event-report calls by other threads to this dispatcher.
    private let swapLock = NSLock()
    /// Guards _isAppPaused, _userConsentState, sendThread, stoppingThread
    private let stateLock = NSLock()

    private let readyToSend = KAutoResetEvent()
    // Used to signal to the sendThread to exit.
    private let cancelled = Atomic<Bool>(false)
    private var sendThread: JoinableThread?
    private var stoppingThread: JoinableThread?

    private var inBatch: KBatch
    private var sendingBatch: KBatch

    /// Batch files waiting to be uploaded, oldest first. Guarded by `queueLock`.
    private let pendingBatches = PendingList()
    private var nextBatchNum = 0
    private var pendingBatchesLoaded = false

    /// Consecutive refusals of the batch currently at the head of the queue. Send-thread-only. One
    /// counter suffices because a cycle stops at its first failure, which leaves the offending batch
    /// at the head; see `sendPendingBatches`.
    private var headBatchAttempts = 0

    // Flag used by app background / foreground events processing to determine what was fired last.
    private var _isAppPaused = false

    private var _userConsentState: UserConsentState

    // Keep the last current time update. Updated under swapLock and by the calling thread.
    private var _frameTimestamp: Int64

    private var userId: KGuid
    private let workFolder: String
    private let network: KTransport
    private let now: () -> Int64
    private let flushIntervalMs: Int64

    private var onboardingMilestones: [String: Int64]?
    private var onboardingDirty = false
    private var testUserName: String?
    private var sendTestUserName: String?
    private var testUserNameToPersist: String?

    // The custom-event version the backend is confirmed to have a mapping for. Touched only by the
    // send thread. 0 = none confirmed yet.
    private var ceMapVersion: UInt32 = 0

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
        // Tests set this false to drive the send/persist logic synchronously via the `_test*` hooks,
        // free of the background thread's 30 s idle backoff. Production always starts it.
        startSendThread: Bool = true,
        // Overridable so a test can force a periodic flush without a real 5 s wait.
        flushIntervalMs: Int64 = DEFAULT_FLUSH_INTERVAL_MS
    ) {
        self.workFolder = workingDirectory
        self.network =
            network ?? KNetwork(baseEndpoint: endpoint, appSecret: appSecret, proxyAuthBearer: proxyAuthBearer)
        self.now = now
        self.flushIntervalMs = flushIntervalMs
        // Seeded from the clock here, like Android; overwritten by `setFrameTimestamp()` before every
        // event write, so this initial value only matters until the first event.
        self._frameTimestamp = now()
        self._userConsentState = initialConsent
        self.userId = initialUserId
        self.inBatch = KBatch(installId: installId, userId: initialUserId, dataSessionId: dataSessionId)
        self.sendingBatch = KBatch(installId: installId, userId: initialUserId, dataSessionId: dataSessionId)

        try? FileManager.default.createDirectory(atPath: workFolder, withIntermediateDirectories: true)
        sendTestUserName = KStorage.loadTestUserName(testUserFileName())

        // Persist the custom-event set (so it survives to registration time) and stamp its version
        // onto both batches. Version 0 means "no custom events" and short-circuits all custom-event
        // work in the send path.
        let ceSet = customEventSet ?? CustomEventSet()
        if ceSet.version != 0 {
            KStorage.saveCustomEventSetToFile(customEventSetFilename(ceSet.version), ceSet)
        }
        inBatch.customEventsVersion = ceSet.version
        sendingBatch.customEventsVersion = ceSet.version

        if startSendThread {
            spawnSendThread()
        }
    }

    private func spawnSendThread() {
        let t = JoinableThread { [weak self] in
            // Marked once, for the life of the thread: everything that runs here is SDK code, so an
            // uncaught exception raised on this thread is ours. See `KThreadMarker` for why this is a
            // thread mark rather than a look at the call stack.
            KThreadMarker.markCurrentThreadAsOwned()
            self?.sendThreadFunc()
        }
        t.name = "Keewano-Send"
        sendThread = t
        t.start()
    }

    /// Testing hook: starts the send loop after the test has buffered events, so the periodic-flush
    /// test isn't racing the thread's first idle wait. Pair with `startSendThread: false`.
    func _testStartSendThread() {
        spawnSendThread()
    }

    func stop() {
        // .releasing flushes the write to all other CPU cores instantly
        cancelled.store(true, ordering: .releasing)
        readyToSend.set()
        sendThread?.join(timeout: .now() + 2)
    }

    func sendNow() { readyToSend.set() }

    private var userConsentState: UserConsentState {
        stateLock.lock(); defer { stateLock.unlock() }; return _userConsentState
    }

    /// Records the app's consent decision and returns the resulting state.
    ///
    /// Withdrawal is honoured from **any** state, including `.granted`: GDPR Art. 7(3) is specifically
    /// the right to withdraw at any time, and this is the method a customer wires their opt-out to.
    @discardableResult
    func setUserConsent(_ granted: Bool) -> UserConsentState {
        stateLock.lock()
        switch (granted, _userConsentState) {
        case (true, .notRequired):
            break  // the app declared consent isn't required; granting it explicitly changes nothing
        case (true, _):
            _userConsentState = .granted
        case (false, _):
            _userConsentState = .denied
        }
        let result = _userConsentState
        stateLock.unlock()
        readyToSend.set()
        return result
    }

    // The idea of the background / foreground flow is that background signals the current running
    // thread to stop and saves it as the stopping thread. If foreground is then called it creates a
    // new sendThread that waits for the previous one to complete before starting its own processing.
    // The new sendThread copies the previous thread ID to its local storage and waits for it to
    // complete its run. Only then, the new sendThread will start its event processing (not before
    // checking if background happened again). The new sendThread is toggles the canceled flag back
    // to false so that the previous sendThread will not, by mistake, keep running.

    /// Called by the platform layer when the app enters the foreground.
    /// Returns true if switched from background to foreground - on startup will return false
    func onAppForeground() -> Bool {
        stateLock.lock()
        if !_isAppPaused {
            stateLock.unlock()
            return false
        }
        _isAppPaused = false
        if stoppingThread != nil && stoppingThread !== sendThread {
            stateLock.unlock()
            return true
        }
        let currentStoppingThread = stoppingThread
        let t = JoinableThread { [weak self, currentStoppingThread] in
            // Marked once, for the life of the thread: everything that runs here is SDK code, so an
            // uncaught exception raised on this thread is ours. See `KThreadMarker` for why this is a
            // thread mark rather than a look at the call stack.
            KThreadMarker.markCurrentThreadAsOwned()

            currentStoppingThread?.join()
            self?.stateLock.lock()
            if self == nil {
                self?.stateLock.unlock()
                return
            }
            self?.stoppingThread = nil
            if self?._isAppPaused == true {
                self?.stateLock.unlock()
                return
            }
            self?.cancelled.store(false, ordering: .releasing)
            self?.stateLock.unlock()
            self?.sendThreadFunc()
        }
        t.name = "Keewano-Send"
        sendThread = t
        stateLock.unlock()
        t.start()
        readyToSend.set()  // Wake up the thread when app comes back
        return true
    }

    /// Called by the platform layer when the app enters the background.
    /// Returns true if in-memory data still needs flushing, so the platform layer should request
    /// background time from the OS.
    func onAppBackground() -> Bool {
        stateLock.lock()
        if _isAppPaused {
            stateLock.unlock()
            swapLock.lock(); let inBatchHasDataInMem = inBatch.data.length > 0; swapLock.unlock()
            return inBatchHasDataInMem
        }
        _isAppPaused = true
        if stoppingThread != nil {
            stateLock.unlock()
            swapLock.lock(); let inBatchHasDataInMem = inBatch.data.length > 0; swapLock.unlock()
            return inBatchHasDataInMem
        }
        stoppingThread = sendThread
        cancelled.store(true, ordering: .releasing)
        stateLock.unlock()
        // The send thread flushes whatever is still in memory as it exits (see the tail of
        // `sendThreadFunc`), so a cancellation can no longer strand events — including one that
        // arrives before the thread has even reached its loop. The platform layer holds a background
        // assertion and calls `waitForBackgroundFlush` until that flush has finished. (The crash path
        // can't wait for a thread at all and uses `persistNow()`.)
        swapLock.lock(); let inBatchHasDataInMem = inBatch.data.length > 0; swapLock.unlock()
        sendNow()  // wake the thread so it observes the cancellation promptly
        return inBatchHasDataInMem
    }

    /// Blocks until the flush started by `onAppBackground()` has finished — that is, until the send
    /// thread has written the last in-memory batch to disk and exited — or `timeout` elapses.
    /// - Returns: true if the flush completed, false if the wait timed out (the thread is then still
    ///   running, and whatever it has not written stays in memory for the next launch).
    @discardableResult
    func waitForBackgroundFlush(timeout: DispatchTime) -> Bool {
        stateLock.lock()
        let thread = stoppingThread
        stateLock.unlock()
        guard let thread = thread else { return true }  // nothing was running — already done
        return thread.join(timeout: timeout)
    }

    // MARK: - Background send loop

    private func sendThreadFunc() {
        loadPendingBatches()
        // Monotonic clock, independent of the wall-clock `now()` used for event timestamps. Not
        // affected by suspension because this thread only runs while the app is foreground.
        var lastFlushNanos = DispatchTime.now().uptimeNanoseconds

        while !cancelled.load(ordering: .acquiring) {
            let serverReachable = sendPendingBatches()
            flushDeferredWrites()

            let signalled = readyToSend.waitOne(nextWaitMillis(uploadsProgressing: serverReachable))

            if cancelled.load(ordering: .acquiring) {
                break
            }

            // Flush on an explicit signal, or once the flush deadline passes — so events below
            // SEND_THRESHOLD still reach disk within `flushIntervalMs`, bounding what a grace-period-
            // less kill (Swift trap, fatal signal, OOM/watchdog SIGKILL) can lose.
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let elapsedMs = Int64((nowNanos &- lastFlushNanos) / 1_000_000)
            if signalled || elapsedMs >= flushIntervalMs {
                lastFlushNanos = nowNanos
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
    /// queue, but never wait past the flush deadline while events are held only in RAM.
    private func nextWaitMillis(uploadsProgressing: Bool) -> Int64 {
        swapLock.lock(); let hasUnflushed = inBatch.data.length > 0; swapLock.unlock()
        let consentPending = (userConsentState == .pending)

        var timeout: Int64 = 1
        if !uploadsProgressing || consentPending || queueIsEmpty() {
            timeout = Self.IDLE_WAIT_MS
        }
        if hasUnflushed && timeout > flushIntervalMs {
            timeout = flushIntervalMs
        }
        return timeout
    }

    private func queueIsEmpty() -> Bool {
        queueLock.lock(); defer { queueLock.unlock() }
        return pendingBatches.isEmpty
    }

    private func loadPendingBatches() {
        queueLock.lock(); defer { queueLock.unlock() }
        if pendingBatchesLoaded { return }
        pendingBatchesLoaded = true
        for info in loadUnsentBatchesList(workFolder).items { pendingBatches.add(info) }
        // Seed the counter past anything already on disk. Starting from 0 each launch let a new batch
        // land on the same `<batchEndTime>_<batchNum>.kwub` filename as a leftover from a previous
        // process and silently overwrite it — a window that opens exactly during a crash loop, when
        // the unsent file holds the crash being diagnosed.
        nextBatchNum = Int((pendingBatches.items.map { Int($0.batchNum) }.max() ?? -1) + 1)
        _ = reduceStorageSize(pendingBatches, Self.DISK_USAGE_LIMIT)
    }

    /// Swaps the collected batch out and writes it to disk. Runs on the send thread every cycle, and
    /// synchronously on the crashing/backgrounding thread via `persistNow()`.
    private func collectAndPersist(reduceStorage: Bool, fromSendThread: Bool) {
        flushLock.lock(); defer { flushLock.unlock() }

        // Everything below assumes the queue has been read off disk (nextBatchNum allocation, storage
        // accounting). The send thread loads it before its loop, but `persistNow()` callers can get
        // here first. Idempotent, so this is a bare lock acquire on the send-thread path.
        loadPendingBatches()

        let consent = swapBatches()
        if sendingBatch.data.length == 0 { return }

        // Consent withdrawn (or still Denied): discard rather than persist. Checking here keeps
        // denied-consent events off the disk entirely.
        if consent == .denied {
            discardCollectedBatch()
            queueLock.lock(); purgePendingBatches(); queueLock.unlock()
            return
        }

        sendingBatch.batchEndTime = UInt32(truncatingIfNeeded: now())

        // Storage accounting rewrites files and is only driven from the send thread; the crash path
        // skips it. Being briefly over the cap is fixed on the next launch, whereas making the
        // crashing thread wait for a 50 MB scan is not.
        var overCap = false
        if reduceStorage {
            queueLock.lock()
            overCap = reduceStorageSize(pendingBatches, Self.DISK_USAGE_LIMIT) >= Self.DISK_USAGE_LIMIT
            queueLock.unlock()
        }

        if !overCap {
            sliceAndPersist()
        } else {
            persistDropMarker()
        }

        // A flush driven from another thread just added files to the queue, so wake the send thread:
        // it may be parked on a 30 s idle wait, and nothing else will tell it.
        if !fromSendThread { readyToSend.set() }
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

    private func discardCollectedBatch() {
        sendingBatch.data.setLength(0)
        sendingBatch.cutPositions.removeAll()
    }

    /// Deletes every batch file still on disk. Used when consent is denied/withdrawn. Caller holds
    /// `queueLock`.
    private func purgePendingBatches() {
        for info in pendingBatches.items { deleteFile(batchFilename(info.batchEndTime, info.batchNum)) }
        pendingBatches.removeAll()
    }

    /// Splits the collected batch on its cut points into self-contained sub-batches on disk. The file
    /// writes happen without a lock held; only the queue append takes `queueLock`.
    private func sliceAndPersist() {
        queueLock.lock(); var nextNum = nextBatchNum; queueLock.unlock()

        var persisted = [PendingBatchInfo]()
        let subBatch = KBatch(
            installId: sendingBatch.installId, userId: sendingBatch.userId, dataSessionId: sendingBatch.dataSessionId)
        subBatch.customEventsVersion = sendingBatch.customEventsVersion

        var lastReadPos = 0
        var sliceStart = sendingBatch.batchStartTime
        let dataBuff = sendingBatch.data.rawBuffer()

        for cut in sendingBatch.cutPositions {
            let dataSize = cut.pos - lastReadPos
            subBatch.data.setLength(0)
            subBatch.batchNum = Int32(nextNum); nextNum += 1
            subBatch.batchStartTime = sliceStart
            subBatch.batchEndTime = UInt32(truncatingIfNeeded: cut.lastEventTime)
            subBatch.data.writeBytes(dataBuff, lastReadPos, dataSize)

            let written = KSerializer.saveToFile(subBatch, batchFilename(subBatch))
            persisted.append(
                PendingBatchInfo(batchEndTime: subBatch.batchEndTime, batchNum: subBatch.batchNum, size: written))

            lastReadPos = cut.pos
            sliceStart = UInt32(truncatingIfNeeded: cut.lastEventTime)
        }

        let remaining = sendingBatch.data.length - lastReadPos
        if remaining > 0 {
            subBatch.data.setLength(0)
            subBatch.batchNum = Int32(nextNum); nextNum += 1
            subBatch.batchStartTime = sliceStart
            subBatch.batchEndTime = sendingBatch.batchEndTime
            subBatch.data.writeBytes(dataBuff, lastReadPos, remaining)

            let written = KSerializer.saveToFile(subBatch, batchFilename(subBatch))
            persisted.append(
                PendingBatchInfo(batchEndTime: subBatch.batchEndTime, batchNum: subBatch.batchNum, size: written))
        }

        queueLock.lock()
        for p in persisted { pendingBatches.add(p) }
        // It is OK to assume that nextBatchNum was not updated since read at the start
        // of the method because this method runs only on the sendThread.
        nextBatchNum = nextNum
        queueLock.unlock()
    }

    /// Replaces the collected batch with a single BATCH_DROPPED marker (we are over the disk cap).
    private func persistDropMarker() {
        queueLock.lock(); let num = nextBatchNum; nextBatchNum += 1; queueLock.unlock()

        let reduced = KBatch(
            installId: sendingBatch.installId, userId: sendingBatch.userId, dataSessionId: sendingBatch.dataSessionId)
        reduced.batchStartTime = sendingBatch.batchStartTime
        reduced.batchEndTime = sendingBatch.batchEndTime
        reduced.customEventsVersion = sendingBatch.customEventsVersion
        reduced.batchNum = Int32(num)

        writeEventId(reduced.data, Int64(reduced.batchStartTime), KEvents.BATCH_DROPPED)
        reduced.data.writeUInt32(UInt32(truncatingIfNeeded: KBatchDropReason.TOO_MANY_UNSENT_EVENTS))

        let written = KSerializer.saveToFile(reduced, batchFilename(reduced))
        queueLock.lock()
        pendingBatches.add(
            PendingBatchInfo(batchEndTime: reduced.batchEndTime, batchNum: reduced.batchNum, size: written))
        queueLock.unlock()
    }

    /// Swaps the collecting and sending batches, and returns the consent state observed *at the moment
    /// of the swap*, so the caller's decision about the batch it just took cannot be based on a value
    /// that changed in between.
    private func swapBatches() -> UserConsentState {
        swapLock.lock(); defer { swapLock.unlock() }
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
        stateLock.lock(); let consent = _userConsentState; stateLock.unlock()
        return consent
    }

    /// Uploads up to `MAX_BATCHES_PER_CYCLE` pending batches, oldest first. Returns false if the cycle
    /// ended on a failure, which is the caller's signal to back off to `IDLE_WAIT_MS`.
    ///
    /// Sending stops at the first batch that doesn't get through, so batches are delivered in order
    /// and none is skipped. The failing batch therefore stays at the head of the queue, which is why
    /// `headBatchAttempts` can be a single counter. Only a *refusal* is counted — an unreachable
    /// server means we never got a verdict, and counting those would turn any offline stretch into
    /// data loss.
    private func sendPendingBatches() -> Bool {
        // Nothing may leave the device until the app records a decision. Events keep collecting and
        // being persisted meanwhile; this only holds back the upload.
        switch userConsentState {
        case .pending:
            return true
        case .denied:
            queueLock.lock(); purgePendingBatches(); queueLock.unlock()
            return true
        default:
            break
        }

        // Snapshot the head of the queue, then do the HTTP with no lock held.
        queueLock.lock()
        if pendingBatches.isEmpty { queueLock.unlock(); return true }
        let n = min(Self.MAX_BATCHES_PER_CYCLE, pendingBatches.count)
        let cycle = Array(pendingBatches.items[0..<n])
        queueLock.unlock()

        // `sendTestUserName` is written by `swapBatches()` under `swapLock`, and since `persistNow()`
        // that can run on the app's thread as well as this one. Read it once here under that lock and
        // pass the snapshot down: that write *releases* the previous String, so an unsynchronised read
        // could retain an object being deallocated. (`sendingBatch` needs no such care — the two batch
        // objects are only ever exchanged, so neither is released, and both carry the same installId.)
        swapLock.lock(); let testUser = sendTestUserName; swapLock.unlock()

        let b = KBatch(installId: sendingBatch.installId, userId: KGuid.empty, dataSessionId: KGuid.empty)
        var numSettled = 0
        var failed = false

        for info in cycle {
            let filename = batchFilename(info.batchEndTime, info.batchNum)

            if KSerializer.loadFromFile(filename, b) < 0 {
                // Unparseable or already gone: nothing to retry.
                deleteFile(filename)
                numSettled += 1
                // Check mid cycle since iOS does not give much grace when pausing the app.
                if cancelled.load(ordering: .acquiring) { break }
                continue
            }

            let result = sendBatch(b, testUser: testUser)
            if result == .accepted {
                deleteFile(filename)
                numSettled += 1
                if cancelled.load(ordering: .acquiring) { break }
                continue
            }

            failed = true
            if result == .rejected {
                // Anything settled earlier in this cycle means the head moved, so this batch's count
                // starts fresh rather than inheriting the previous head's.
                if numSettled > 0 { headBatchAttempts = 0 }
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
                    // TODO: replace with a dedicated SEND_FAILED reason once the backend knows that
                    // value. TOO_MANY_UNSENT_EVENTS is inaccurate (this batch was refused, it did not
                    // overflow the disk cap), but it is a value the backend already understands, so the
                    // gap is at least visible rather than reported as something unrecognized.
                    _ = replaceWithDropMarker(info, KBatchDropReason.TOO_MANY_UNSENT_EVENTS)
                    headBatchAttempts = 0
                }
            }
            break
        }

        if numSettled > 0 {
            queueLock.lock()
            // `min` guards the one case where the list can shrink underneath us: a consent withdrawal
            // on another thread purges the whole queue mid-cycle.
            let removeCount = min(numSettled, pendingBatches.count)
            for _ in 0..<removeCount { pendingBatches.removeFirst() }
            queueLock.unlock()
            // The batch the counter was tracking is gone.
            if !failed { headBatchAttempts = 0 }
        }
        return !failed
    }

    /// Consent-gated upload of one batch. Consent states are filtered by the caller.
    private func sendBatch(_ b: KBatch, testUser: String?) -> SendResult {
        // Make sure the backend knows this batch's custom-event mapping before uploading it; if we
        // can't (re)register right now, leave the batch on disk and retry later.
        if !ensureCustomEventsRegistered(b.customEventsVersion) { return .unreachable }
        return network.sendBatch(b, testUser: testUser)
    }

    /// Ensures the backend has the custom-event mapping this batch was built against. Skips work when
    /// the version is 0 or already confirmed this run; otherwise asks the backend whether it has the
    /// mapping and, if not, loads the persisted set from disk and registers it. Returns false (so the
    /// caller retries later) if the mapping can't be confirmed.
    private func ensureCustomEventsRegistered(_ ceVersion: UInt32) -> Bool {
        if ceVersion == 0 || ceVersion == ceMapVersion { return true }

        let lookup = network.getCustomEventIds(ceVersion)
        var hasMapping = lookup.hasMapping
        if lookup.needToRegister {
            guard let ceSet = KStorage.loadCustomEventSetFromFile(customEventSetFilename(ceVersion)) else {
                return false
            }
            hasMapping = network.registerCustomEvents(
                version: ceSet.version, eventCount: Int(ceSet.eventCount), gzipData: ceSet.gzipData)
        }
        if !hasMapping { return false }

        ceMapVersion = ceVersion
        return true
    }

    /// Collapses oldest batches into BATCH_DROPPED markers until under the cap. Caller holds
    /// `queueLock`.
    @discardableResult
    private func reduceStorageSize(_ list: PendingList, _ topLimit: Int) -> Int {
        var total = 0
        for info in list.items { total += info.size }
        if total <= topLimit { return total }

        var i = 0
        while total > topLimit && i < list.count {
            let info = list[i]
            if info.size > Self.BATCH_DROP_THRESHOLD {
                let before = info.size
                let newSize = replaceWithDropMarker(info, KBatchDropReason.TOO_MANY_UNSENT_EVENTS)
                if newSize >= 0 { total += newSize - before }
            }
            i += 1
        }
        return total
    }

    /// Rewrites `info`'s batch file in place as a single BATCH_DROPPED marker, keeping its slot in the
    /// queue — so the gap is reported to the backend rather than the batches just stopping. The
    /// batch's identity (ids, batch number, time span) is preserved; only the events are replaced.
    /// Returns the marker's size on disk, or -1 if the file could not be read.
    @discardableResult
    private func replaceWithDropMarker(_ info: PendingBatchInfo, _ reason: Int64) -> Int {
        let filename = batchFilename(info.batchEndTime, info.batchNum)
        let marker = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        if KSerializer.loadFromFile(filename, marker) < 0 { return -1 }

        marker.data.setLength(0)
        writeEventId(marker.data, Int64(marker.batchStartTime), KEvents.BATCH_DROPPED)
        marker.data.writeUInt32(UInt32(truncatingIfNeeded: reason))

        let newSize = KSerializer.saveToFile(marker, filename)
        info.size = newSize
        return newSize
    }

    // MARK: - Event writers (called from the app thread)

    private func markBatchStartIfNeeded() {
        setFrameTimestamp()
        if inBatch.data.length == 0 { inBatch.batchStartTime = UInt32(truncatingIfNeeded: _frameTimestamp) }
    }

    private func writeEventId(_ buf: KBuffer, _ timestamp: Int64, _ eventId: UInt16) {
        buf.writeUInt32(UInt32(truncatingIfNeeded: timestamp))
        buf.writeUInt16(eventId)
    }

    private func sendIfNeeded() {
        let size = inBatch.data.length
        if size < Self.SEND_THRESHOLD { return }

        let cuts = inBatch.cutPositions
        let lastCutPos = cuts.isEmpty ? 0 : cuts[cuts.count - 1].pos
        if size - lastCutPos >= Self.BATCH_CUTTING_THRESHOLD {
            inBatch.cutPositions.append(CutPoint(pos: size, lastEventTime: _frameTimestamp))
        }
        readyToSend.set()
    }

    /// Last-mile wire-safety cap on string payloads. The public API validates its arguments and says
    /// which parameter was wrong; this is the backstop for the SDK's own internal callers — crash
    /// stack traces and deep-link URLs are both unbounded in principle, and one event larger than
    /// `BATCH_CUTTING_THRESHOLD` cannot be split, because cut points only fall between events.
    private func capped(_ str: String) -> String {
        if str.count <= Self.MAX_EVENT_STRING_CHARS { return str }
        KLog.warn("Event string of \(str.count) chars truncated to \(Self.MAX_EVENT_STRING_CHARS).")
        return String(str.prefix(Self.MAX_EVENT_STRING_CHARS))
    }

    func addEvent(_ eventType: UInt16) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, eventType)
        sendIfNeeded()
    }

    func addEvent(_ eventType: UInt16, _ str: String) {
        swapLock.lock(); defer { swapLock.unlock() }
        addEventLocked(eventType, str)
    }

    /// Body of `addEvent(_:_:)`; call only while already holding `swapLock`.
    private func addEventLocked(_ eventType: UInt16, _ str: String) {
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, eventType)
        inBatch.data.writeString(capped(str))
        sendIfNeeded()
    }

    func addEventUInt(_ eventType: UInt16, _ value: Int64) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, eventType)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: value))
        sendIfNeeded()
    }

    func addEventInt(_ eventType: UInt16, _ value: Int32) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, eventType)
        inBatch.data.writeInt32(value)
        sendIfNeeded()
    }

    func addEventFloat(_ eventType: UInt16, _ value: Float) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, eventType)
        inBatch.data.writeFloat(value)
        sendIfNeeded()
    }

    func addEventUShortPair(_ eventType: UInt16, _ x: UInt16, _ y: UInt16) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, eventType)
        inBatch.data.writeUInt16(x)
        inBatch.data.writeUInt16(y)
        sendIfNeeded()
    }

    func addEventBool(_ eventType: UInt16, _ flag: Bool) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, eventType)
        inBatch.data.writeRawByte(flag ? 2 : 1)
        sendIfNeeded()
    }

    private func addEventTimestampSeconds(_ eventType: UInt16, _ seconds: Int64) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, eventType)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: seconds))
        sendIfNeeded()
    }

    // MARK: - Public report API (invoked by the facade / platform layer)

    func setUserId(_ uid: KGuid) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        userId = uid
        inBatch.userId = uid
        writeEventId(inBatch.data, _frameTimestamp, KEvents.USER_ID_ASSIGNED)
        sendIfNeeded()
    }

    /// The group is written as **one raw byte**, not the character's UTF-8 encoding: the backend reads
    /// exactly one byte here, so a two- or three-byte encoding would not merely mis-record the group —
    /// it would shift the read position and garble every event after it in the batch.
    ///
    /// `KeewanoSDK.validSingleByteGroup` has already checked that the character fits. The guard below
    /// is a backstop for that invariant, not a second validation, and it is written with
    /// `UInt8(exactly:)` rather than a truncating conversion on purpose: were the invariant ever
    /// bypassed, truncating would put a *different* group on the wire (`👍` becomes `M`) and still
    /// shift nothing, which is indistinguishable from a real assignment. Dropping the event is the
    /// only failure here that stays visibly wrong instead of quietly wrong.
    func assignToABTestGroup(_ testName: String, _ group: Character) {
        guard group.unicodeScalars.count == 1, let scalar = group.unicodeScalars.first,
            let groupByte = UInt8(exactly: scalar.value)
        else {
            KLog.error("assignToABTestGroup: 'group' does not fit in a single byte; event dropped.")
            return
        }

        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AB_TEST_ASSIGNMENT)
        inBatch.data.writeString(testName)
        inBatch.data.writeRawByte(groupByte)
        sendIfNeeded()
    }

    func reportInAppPurchase(_ productName: String, priceUsdCents: Int64) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.PURCHASE_TIMESTAMP)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: _frameTimestamp))
        writeEventId(inBatch.data, _frameTimestamp, KEvents.PURCHASE_PRODUCT_ID)
        inBatch.data.writeString(productName)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.PURCHASE_PRODUCT_PRICE_USD_CENTS)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: priceUsdCents))
        sendIfNeeded()
    }

    func reportInAppPurchase(_ productName: String, localizedPrice: Float, currencyCode: String) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.PURCHASE_TIMESTAMP)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: _frameTimestamp))
        writeEventId(inBatch.data, _frameTimestamp, KEvents.PURCHASE_PRODUCT_ID)
        inBatch.data.writeString(productName)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.PURCHASE_LOCAL_CURRENCY_NAME)
        inBatch.data.writeString(currencyCode)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.PURCHASE_LOCAL_CURRENCY_AMOUNT)
        inBatch.data.writeFloat(localizedPrice)
        sendIfNeeded()
    }

    func reportAdOffered(_ placement: String, adType: Int) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_OFFERED_PLACEMENT)
        inBatch.data.writeString(placement)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_OFFERED_TYPE)
        inBatch.data.writeRawByte(UInt8(truncatingIfNeeded: adType))
        sendIfNeeded()
    }

    func reportAdRevenue(_ placement: String, revenueUsdCents: Int64) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_REVENUE_TIMESTAMP)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: _frameTimestamp))
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_REVENUE_PLACEMENT)
        inBatch.data.writeString(placement)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_REVENUE_USD_CENTS)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: revenueUsdCents))
        sendIfNeeded()
    }

    func reportAdRevenue(_ placement: String, localizedRevenue: Float, currencyCode: String) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_REVENUE_TIMESTAMP)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: _frameTimestamp))
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_REVENUE_PLACEMENT)
        inBatch.data.writeString(placement)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_REVENUE_LOCAL_CURRENCY_NAME)
        inBatch.data.writeString(currencyCode)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.AD_REVENUE_LOCAL_CURRENCY_AMOUNT)
        inBatch.data.writeFloat(localizedRevenue)
        sendIfNeeded()
    }

    func reportSubscriptionRevenue(_ packageName: String, revenueUsdCents: Int64) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.SUBSCRIPTION_REVENUE_TIMESTAMP)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: _frameTimestamp))
        writeEventId(inBatch.data, _frameTimestamp, KEvents.SUBSCRIPTION_REVENUE_PACKAGE)
        inBatch.data.writeString(packageName)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.SUBSCRIPTION_REVENUE_USD_CENTS)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: revenueUsdCents))
        sendIfNeeded()
    }

    func reportSubscriptionRevenue(_ packageName: String, localizedRevenue: Float, currencyCode: String) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.SUBSCRIPTION_REVENUE_TIMESTAMP)
        inBatch.data.writeUInt32(UInt32(truncatingIfNeeded: _frameTimestamp))
        writeEventId(inBatch.data, _frameTimestamp, KEvents.SUBSCRIPTION_REVENUE_PACKAGE)
        inBatch.data.writeString(packageName)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.SUBSCRIPTION_LOCAL_CURRENCY_NAME)
        inBatch.data.writeString(currencyCode)
        writeEventId(inBatch.data, _frameTimestamp, KEvents.SUBSCRIPTION_LOCAL_CURRENCY_AMOUNT)
        inBatch.data.writeFloat(localizedRevenue)
        sendIfNeeded()
    }

    func reportItemExchange(_ exchangePoint: String, from: [Item], to: [Item]) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.ITEMS_EXCHANGE)
        inBatch.data.writeString(exchangePoint)
        writeItems(inBatch.data, from)
        writeItems(inBatch.data, to)
        sendIfNeeded()
    }

    func reportItemsReset(_ location: String, items: [Item]) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.ITEMS_RESET)
        inBatch.data.writeString(location)
        writeItems(inBatch.data, items)
        sendIfNeeded()
    }

    func reportInAppPurchaseItemsGranted(_ productId: String, items: [Item]) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.ITEMS_PURCHASED_GRANT)
        inBatch.data.writeString(productId)
        writeItems(inBatch.data, items)
        sendIfNeeded()
    }

    func reportAdItemsGranted(_ placement: String, items: [Item]) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.ITEMS_AD_GRANTED)
        inBatch.data.writeString(placement)
        writeItems(inBatch.data, items)
        sendIfNeeded()
    }

    func reportSubscriptionItemsGranted(_ packageName: String, items: [Item]) {
        swapLock.lock(); defer { swapLock.unlock() }
        markBatchStartIfNeeded()
        writeEventId(inBatch.data, _frameTimestamp, KEvents.ITEMS_SUBSCRIPTION_GRANTED)
        inBatch.data.writeString(packageName)
        writeItems(inBatch.data, items)
        sendIfNeeded()
    }

    func reportPreSdkRegistrationDate(_ seconds: Int64) {
        addEventTimestampSeconds(KEvents.PRE_SDK_REGISTRATION_DATE, seconds)
    }

    func reportInstallCampaign(_ campaignName: String) { addEvent(KEvents.INSTALL_CAMPAIGN, campaignName) }
    func reportWindowOpen(_ name: String) { addEvent(KEvents.WINDOW_OPEN, name) }
    func reportWindowClose(_ name: String) { addEvent(KEvents.WINDOW_CLOSE, name) }
    /// Intentionally has no caller. `COUNTRY` (event 26) has no agreed source or payload format yet,
    /// so nothing emits it; don't wire this up before that contract is settled.
    func reportUserCountry(_ name: String) { addEvent(KEvents.COUNTRY, name) }
    func reportButtonClick(_ name: String) { addEvent(KEvents.BUTTON_CLICK, name) }
    func reportGameLanguage(_ language: String) { addEvent(KEvents.GAME_LANG, language) }
    func reportInternetConnected() { addEvent(KEvents.INTERNET_CONNECTED) }
    func reportInternetDisconnected() { addEvent(KEvents.INTERNET_DISCONNECTED) }
    func reportLowMemory() { addEvent(KEvents.LOW_MEM_WARNING) }
    func reportSceneLoaded(_ name: String) { addEvent(KEvents.SCENE_LOADED, name) }
    func reportSceneUnloaded(_ name: String) { addEvent(KEvents.SCENE_UNLOADED, name) }
    func reportDeepLink(_ link: String) { addEvent(KEvents.DEEP_LINK_ACTIVATED, link) }
    func reportAppPause() { addEventTimestampSeconds(KEvents.APP_PAUSE, now()) }
    func reportAppResume() { addEventTimestampSeconds(KEvents.APP_RESUME, now()) }
    func logError(_ msg: String) { addEvent(KEvents.ERROR_MSG, msg) }

    /// Reports an onboarding milestone, numbering repeats as `"x"`, `"x (#2)"`, `"x (#3)"` across
    /// launches.
    ///
    /// Held under `swapLock` (protecting the counter map so two app threads can update it safely) and
    /// calls `addEventLocked` because that lock is not reentrant. The disk write is **deferred** to the
    /// send thread (`flushDeferredWrites`) rather than done inline: this sits in the FTUE funnel — the
    /// busiest stretch of a new user's session — and every other path in this SDK keeps I/O off the
    /// caller's thread. The send loop picks up the dirty counters within the flush interval.
    func reportOnboardingMilestone(_ milestone: String) {
        swapLock.lock(); defer { swapLock.unlock() }
        var counters = onboardingMilestones ?? KStorage.loadOnboardingCounters(onboardingCountersFileName())

        let occurrences = (counters[milestone] ?? 0) + 1
        counters[milestone] = occurrences
        onboardingMilestones = counters
        onboardingDirty = true

        let name = occurrences > 1 ? "\(milestone) (#\(occurrences))" : milestone
        addEventLocked(KEvents.ONBOARDING_MILESTONE, name)
    }

    /// Marks this device as a test user. The assignment happens under `swapLock` because `swapBatches`
    /// reads `testUserName` while holding it; the file write is deferred to the send thread.
    func setTestUserName(_ testerName: String) {
        swapLock.lock()
        testUserName = testerName
        testUserNameToPersist = testerName
        readyToSend.set()
        swapLock.unlock()
    }

    /// Performs the disk writes deferred by the report methods. Runs on the send thread, so the
    /// FTUE-hot onboarding path and `markAsTestUser` never touch the disk on the caller's thread.
    private func flushDeferredWrites() {
        var counters: [String: Int64]?
        var tester: String?
        swapLock.lock()
        if onboardingDirty {
            counters = onboardingMilestones  // value-type snapshot (copy-on-write)
            onboardingDirty = false
        }
        tester = testUserNameToPersist
        testUserNameToPersist = nil
        swapLock.unlock()

        if let counters = counters { KStorage.saveOnboardingCounters(onboardingCountersFileName(), counters) }
        if let tester = tester {
            KStorage.saveTestUserName(testUserFileName(), tester)
        }
    }

    /// Testing hook: a snapshot of the currently-collecting batch's event bytes and its start time.
    /// Not part of the public API; used by unit tests to assert event encoding deterministically.
    func _testSnapshotInBatch() -> (bytes: [UInt8], startTime: UInt32) {
        swapLock.lock(); defer { swapLock.unlock() }
        return (inBatch.data.toByteArray(), inBatch.batchStartTime)
    }

    /// Testing hook: how many `.kwub` batches are currently queued on disk.
    func _testPendingCount() -> Int {
        loadPendingBatches()
        queueLock.lock(); defer { queueLock.unlock() }
        return pendingBatches.count
    }

    /// Testing hook: loads the queue (once) and runs exactly one upload cycle on the calling thread.
    /// Returns the same "did the cycle make progress" flag the send loop uses. Intended for use with
    /// `startSendThread: false`, so the cycle isn't racing a background thread.
    @discardableResult
    func _testLoadAndSendOnce() -> Bool {
        loadPendingBatches()
        return sendPendingBatches()
    }

    /// Writes an item list, capped at `MAX_ITEMS_PER_EVENT`. Uncapped, a large list produces a single
    /// event bigger than `BATCH_CUTTING_THRESHOLD`, which the slicing logic cannot split — cut points
    /// only fall between events.
    private func writeItems(_ buf: KBuffer, _ items: [Item]) {
        let count = min(items.count, Self.MAX_ITEMS_PER_EVENT)
        if count < items.count {
            KLog.error("Item list truncated from \(items.count) to \(count) entries; see Item docs.")
        }
        buf.writeInt32(Int32(count))
        for i in 0..<count {
            buf.writeString(items[i].uniqItemName)
            buf.writeUInt32(UInt32(truncatingIfNeeded: items[i].count))
        }
    }

    // MARK: - Helpers

    private func setFrameTimestamp() {
        _frameTimestamp = now()
    }

    private func batchFilename(_ batch: KBatch) -> String { batchFilename(batch.batchEndTime, batch.batchNum) }
    private func batchFilename(_ batchEndTime: UInt32, _ batchNum: Int32) -> String {
        "\(workFolder)/\(batchEndTime)_\(batchNum).kwub"
    }
    private func testUserFileName() -> String { "\(workFolder)/test_user.info" }
    private func onboardingCountersFileName() -> String { "\(workFolder)/onboarding.counters" }
    private func customEventSetFilename(_ version: UInt32) -> String { "\(workFolder)/\(version).map.gz" }

    private func deleteFile(_ filename: String) {
        try? FileManager.default.removeItem(atPath: filename)
    }

    private func loadUnsentBatchesList(_ folder: String) -> PendingList {
        let list = PendingList()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return list }
        for name in names where name.hasSuffix(".kwub") {
            let nameNoExt = String(name.dropLast(".kwub".count))
            let parts = nameNoExt.split(separator: "_")
            guard parts.count == 2,
                let timestamp = UInt32(parts[0]),
                let num = Int32(parts[1])
            else { continue }
            var size = 0
            if let attrs = try? FileManager.default.attributesOfItem(atPath: "\(folder)/\(name)"),
                let n = attrs[.size] as? Int
            {
                size = n
            }
            list.add(PendingBatchInfo(batchEndTime: timestamp, batchNum: num, size: size))
        }
        list.sort()
        return list
    }
}

/// Metadata for one persisted `.kwub` batch on disk.
final class PendingBatchInfo {
    let batchEndTime: UInt32
    let batchNum: Int32
    var size: Int
    init(batchEndTime: UInt32, batchNum: Int32, size: Int) {
        self.batchEndTime = batchEndTime
        self.batchNum = batchNum
        self.size = size
    }
}

/// A small mutable ordered list of pending batches, keeping the dispatcher's call sites terse.
final class PendingList {
    private(set) var items = [PendingBatchInfo]()
    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }
    func add(_ info: PendingBatchInfo) { items.append(info) }
    func removeFirst() { items.removeFirst() }
    func removeAll() { items.removeAll() }
    func sort() {
        items.sort {
            $0.batchEndTime != $1.batchEndTime ? $0.batchEndTime < $1.batchEndTime : $0.batchNum < $1.batchNum
        }
    }
    subscript(_ i: Int) -> PendingBatchInfo {
        get { items[i] }
        set { items[i] = newValue }
    }
}
