import Foundation

/// Public entry point for the Keewano native iOS SDK.
///
/// Initialize it once at launch — either with an explicit config, or from `Info.plist`:
///
/// ```swift
/// func application(_ application: UIApplication,
///                  didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
///     KeewanoSDK.initialize()          // reads KeewanoAPIKey from Info.plist
///     return true
/// }
/// ```
///
/// Every reporting method is safe to call before initialization completes and from any thread — calls
/// made too early are dropped with a warning rather than crashing the host app.
///
/// ``initialize(config:customEvents:)`` may itself be called from any thread. `APP_LAUNCH` is always
/// reported synchronously, on the calling thread. Called from the app delegate (the documented path)
/// so is everything else; called from anywhere else, the remaining launch facts — read via `UIScreen`
/// and `UIDevice`, which require the main thread — are gathered there and reported a moment later.
/// The call never blocks waiting for the main thread.
///
/// iOS provides no supported hook that runs library code before the app delegate, so initialization
/// is explicit — see ``initialize()`` for the one-line form.
public final class KeewanoSDK {

    private init() {}

    /// Serializes ``initialize(config:)`` so concurrent calls can't build two engines, and `resetState`
    /// against the calls that must not be lost while it runs (user id, consent): those wait for it.
    private static let initLock = NSLock()
    /// Guards the two references below. Held only for the assignment/read, never across a call out.
    private static let stateLock = NSLock()

    // `nonisolated(unsafe)` on the three below states what `stateLock` already enforces: every read
    // and write goes through it (see `currentDispatcher()` and the other accessors under
    // `MARK: - Dispatcher access`). Swift 6 cannot see an `NSLock`, so the assertion has to be written down. It asserts
    // safety rather than providing it — if an access is ever added that skips `stateLock`, nothing
    // here will complain.
    nonisolated(unsafe) private static var dispatcher: KEventDispatcher?
    nonisolated(unsafe) private static var storage: KStorage?
    /// The install/user identity established at init (and replaced by `resetState`). Read by
    /// `installId()`/`setUserId` instead of re-reading from disk — which would be slower, could return
    /// nil on a transient read error, and (worse) could mint a *different* install id than the one the
    /// dispatcher is already stamping into batches if the ids file were deleted mid-session.
    nonisolated(unsafe) private static var userIdentifiers: UserIdentifiers?
    /// True while `resetState` runs, when `dispatcher` is nil; only changes the warning a dropped call
    /// logs.
    nonisolated(unsafe) private static var resetting = false

    // MARK: - Initialization

    /// Initializes the SDK from the app's `Info.plist` (see ``KeewanoConfig``).
    ///
    /// iOS has no supported hook that runs library code before the app delegate in a pure-Swift
    /// package, so the app makes this one call from
    /// `application(_:didFinishLaunchingWithOptions:)`.
    ///
    /// - Parameter customEvents: The set emitted by the Keewano custom-events codegen into your own
    ///   repository, e.g. `KeewanoSDK.initialize(customEvents: KeewanoCustomEvents.set)`. Omit it if
    ///   the app has no custom events. It cannot come from `Info.plist` — it carries a binary blob.
    /// - Returns: true if a `KeewanoAPIKey` was found and initialization was attempted.
    @discardableResult
    public static func initialize(bundle: Bundle = .main, customEvents: KeewanoCustomEventSet? = nil) -> Bool {
        guard let config = KeewanoConfig.fromInfoPlist(bundle) else {
            KLog.info(
                """
                No '\(KeewanoConfig.plistKeyAPIKey)' entry found in Info.plist; skipping initialization. \
                Call KeewanoSDK.initialize(config:) manually to start the SDK.
                """)
            return false
        }
        initialize(config: config, customEvents: customEvents)
        return true
    }

    /// Initializes the SDK with an explicit configuration. Idempotent — subsequent calls are ignored.
    ///
    /// - Parameter customEvents: see ``initialize(bundle:customEvents:)``.
    public static func initialize(config: KeewanoConfig, customEvents: KeewanoCustomEventSet? = nil) {
        initLock.lock()
        defer { initLock.unlock() }

        if currentDispatcher() != nil { return }

        // An analytics SDK must never take its host down. Swift has no catchable equivalent of a
        // blanket try/catch — the failures that matter here are traps (force-unwraps), which are
        // removed at the source (see KNetwork). What remains is to fail *gracefully*: on any bad
        // input or unreadable state, log and decline to start rather than proceeding into a bad state.

        // Starting up with no key would collect and persist events and upload them with an empty
        // K-Token forever (the ingress keeps auth failures retryable), growing to the 50 MB cap and
        // burning disk/battery/bandwidth to deliver nothing. A no-op SDK is the right answer.
        if config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KLog.error("No API key was provided; the SDK will not start.")
            return
        }
        // Validate + canonicalize (https-only; the K-Token rides in a header). A bad value falls back
        // to the production default rather than refusing to start.
        let endpoint = KeewanoConfig.normalizeEndpoint(config.endpoint)

        let baseDir = supportDirectory()
        let store = KStorage(baseDir: baseDir)

        guard let ids = store.loadOrInitIdentifiers() else {
            // The identifiers file exists but could not be read. Minting a replacement would
            // permanently destroy this install's identity, so sit this launch out instead.
            KLog.error("Could not load the install identifiers; the SDK will not start.")
            return
        }

        let consent = resolveConsent(store, config)

        let d = KEventDispatcher(
            workingDirectory: (baseDir as NSString).appendingPathComponent("batches"),
            endpoint: endpoint,
            appSecret: config.apiKey,
            initialConsent: consent,
            installId: ids.installId,
            initialUserId: ids.userId,
            dataSessionId: KGuid.newGuid(),
            proxyAuthBearer: config.proxyAuthBearer,
            customEventSet: customEvents?.wireSet
        )

        // APP_LAUNCH first and always synchronously: the backend depends on it leading the session,
        // and its payload (the bundle's short version string) needs no UIKit, so it does not have to
        // wait for the hop below however `initialize` was called. Add this event before setting the
        // dispatcher so that another thread cannot push an event before APP_LAUNCH.
        reportAppLaunch(d)

        stateLock.lock()
        dispatcher = d
        storage = store
        userIdentifiers = ids
        stateLock.unlock()

        // The remaining launch facts come from `UIScreen`/`UIDevice`, which are main-actor isolated.
        // Called off the main thread, they are gathered and reported a moment later — see
        // `KPlatformHooks.onUIThread`.
        KPlatformHooks.onUIThread { reportDeviceLaunchEvents(d) }

        // Report abnormal terminations of PREVIOUS processes (crash / hang / resource kill) that the
        // in-process exception handler couldn't see. MetricKit delivers these asynchronously, so there
        // is nothing to keep off the launch path.
        KPlatformHooks.startProcessExitReporting(storage: store) { d.logError($0) }

        KPlatformHooks.installAutoTracker(dispatcher: d, config: config)
    }

    /// Reconciles the persisted consent decision with what the app declares in its config.
    ///
    /// The persisted value wins for anything the *user* decided, but it must not outrank a change of
    /// the app's own intent. An app that shipped with `requireUserConsent = false` (persisting
    /// `.notRequired`) and later turned consent on must resolve to `.pending`, so the user can still
    /// decline; and the reverse relaxes an un-asked `.pending` back to `.notRequired`.
    /// `internal` rather than `private` so the resolution matrix below can be unit-tested directly;
    /// it is not part of the public API.
    static func resolveConsent(_ store: KStorage, _ config: KeewanoConfig) -> UserConsentState {
        let persisted = store.loadUserConsentState()
        let resolved: UserConsentState
        switch persisted {
        case nil:
            resolved = config.requireUserConsent ? .pending : .notRequired
        case .notRequired? where config.requireUserConsent:
            resolved = .pending
        case .pending? where !config.requireUserConsent:
            resolved = .notRequired
        case .some(let p):
            resolved = p
        }
        if resolved != persisted { store.saveUserConsentState(resolved) }
        return resolved
    }

    /// `Application Support/keewano`, created on demand.
    ///
    /// Application Support (not Caches) because pending batches must survive until they are uploaded,
    /// and the system may purge Caches under disk pressure. It is excluded from iCloud/iTunes backup:
    /// analytics batches are transient, device-local data, and backing them up would restore another
    /// device's unsent events.
    private static func supportDirectory() -> String {
        let fm = FileManager.default
        let base =
            fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        var dir = base.appendingPathComponent("keewano", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        try? dir.setResourceValues(excluded)

        return dir.path
    }

    /// Reported inline from whichever thread called `initialize`. See the call site for why this one
    /// event is not allowed to ride along with the rest.
    private static func reportAppLaunch(_ d: KEventDispatcher) {
        let appVersion = KDeviceInfo.appVersion()
        if !appVersion.isEmpty {
            d.addEvent(KEvents.APP_LAUNCH, appVersion)
        } else {
            KLog.warn("App version unavailable; APP_LAUNCH reported with \"undefined\" version.")
            d.addEvent(KEvents.APP_LAUNCH, "undefined")
        }
    }

    /// `@MainActor` because the device facts come from `UIScreen`/`UIDevice`. Reached only through
    /// `KPlatformHooks.onUIThread`, which is what puts us there.
    @MainActor private static func reportDeviceLaunchEvents(_ d: KEventDispatcher) {
        // Report a field only when it is actually known. An empty string / zero is structurally valid
        // and uploads cleanly, so it does not read as "unknown" downstream — it reads as a real value
        // (a version cohort, a 0 MB device), quietly polluting a primary segmentation dimension.
        let info = KDeviceInfo.current()
        d.addEvent(KEvents.PLATFORM, info.platform)
        if !info.deviceType.isEmpty { d.addEvent(KEvents.DEVICE_TYPE, info.deviceType) }
        if !info.os.isEmpty { d.addEvent(KEvents.OS, info.os) }
        if info.ramMB > 0 { d.addEventInt(KEvents.RAM_SIZE, info.ramMB) }
        if info.screenWidth > 0 && info.screenHeight > 0 {
            d.addEventUShortPair(KEvents.SCREEN_RESOLUTION, info.screenWidth, info.screenHeight)
        }
        if !info.systemLanguage.isEmpty { d.addEvent(KEvents.SYSTEM_LANG, info.systemLanguage) }
        // COUNTRY (event 26) is deliberately NOT reported here: its payload format has never been
        // agreed with the backend, and the only value iOS could supply is the device's region
        // *setting*, which is not the user's location. Settle the format before emitting it.
    }

    // MARK: - Dispatcher access

    static func currentDispatcher() -> KEventDispatcher? {
        stateLock.lock(); defer { stateLock.unlock() }
        return dispatcher
    }

    static func currentStorage() -> KStorage? {
        stateLock.lock(); defer { stateLock.unlock() }
        return storage
    }

    private static func currentIdentifiers() -> UserIdentifiers? {
        stateLock.lock(); defer { stateLock.unlock() }
        return userIdentifiers
    }

    static func withDispatcher(_ body: (KEventDispatcher) -> Void) {
        guard let d = currentDispatcher() else {
            warnDropped()
            return
        }
        body(d)
    }

    private static func warnDropped() {
        stateLock.lock(); let isResetting = resetting; stateLock.unlock()
        if isResetting {
            KLog.warn("resetState in progress; event dropped.")
            return
        }
        KLog.warn(
            "SDK not initialized; event dropped. Call KeewanoSDK.initialize() or add a "
                + "\(KeewanoConfig.plistKeyAPIKey) entry to Info.plist."
        )
    }

    // MARK: - Privacy & consent

    /// Sets the player's consent for data collection (GDPR/CCPA). If "require consent" is enabled,
    /// data is buffered until this is called with `true`; calling with `false` discards buffered data
    /// and stops collection.
    public static func setUserConsent(_ consentGiven: Bool) {
        // Under `initLock`, with the dispatcher looked up under it: a call made while `resetState` runs
        // waits for it instead of finding no dispatcher, so the user's decision is never dropped.
        initLock.lock(); defer { initLock.unlock() }
        guard let d = currentDispatcher() else {
            warnDropped()
            return
        }
        let state = d.setUserConsent(consentGiven)
        currentStorage()?.saveUserConsentState(state)
    }

    // MARK: - Identity

    /// The unique, anonymous installation ID, or nil if the SDK is not initialized (or the id could
    /// not be read this launch).
    public static func installId() -> String? {
        currentIdentifiers()?.installId.description
    }

    /// Associates a numeric user id with this installation. Assign only once.
    public static func setUserId(_ uid: UInt64) {
        persistAndSetUserId(KGuid.fromUInt64(uid))
    }

    /// Associates a UUID/GUID string user id with this installation. Assign only once.
    public static func setUserId(_ uid: String) {
        guard let guid = kguidFromStringOrNil(uid) else {
            KLog.error_private("setUserId: '\(uid)' is not a valid GUID string.")
            KLog.error("setUserId: not a valid GUID string.")
            return
        }
        persistAndSetUserId(guid)
    }

    private static func persistAndSetUserId(_ guid: KGuid) {
        // Under `initLock`, which every identity change takes: without it a `resetState` landing
        // between the read and the save below would have this save write the *old* install id back
        // to disk, resurrecting the identity the reset just retired on the next launch. A call made
        // while a reset runs waits for it, rather than finding no dispatcher, and the id then belongs
        // to the new identity.
        initLock.lock(); defer { initLock.unlock() }
        // Mutate the cached identity in place and persist it — no disk re-read, and the cached install
        // id stays the one the dispatcher is stamping into batches. If the cache is nil, init didn't
        // complete, so give up rather than assign a user id to a half-built SDK.
        guard let ids = currentIdentifiers(), let d = currentDispatcher() else {
            warnDropped()
            return
        }
        ids.userId = guid
        currentStorage()?.saveIdentifiers(ids)
        d.setUserId(guid)
    }

    /// Forgets who this user is: clears the user id and starts a new installation id and data session,
    /// as if the app had been freshly installed. Consent, the test-user marker and the custom-event
    /// definitions are kept.
    ///
    /// Events reported before the call — including batches still waiting on disk — are uploaded under
    /// the old identity; only events reported after it carry the new one. Events reported from other
    /// threads *while* it runs are dropped; `setUserConsent` and `setUserId` wait for it instead.
    /// Automatic tracking is not paused: an automatic event that happens meanwhile goes to the old or
    /// the new identity, or is dropped.
    ///
    /// Synchronous. It writes to disk, so prefer calling it off the main thread.
    public static func resetState() {
        initLock.lock(); defer { initLock.unlock() }
        guard let d = currentDispatcher(), let store = currentStorage() else {
            warnDropped()
            return
        }
        // No public call gets the dispatcher while it is reset; the same instance comes back afterwards.
        // The platform layer holds it directly, so automatic tracking keeps running.
        stateLock.lock(); dispatcher = nil; resetting = true; stateLock.unlock()
        let newIds = resetIdentity(d, store)
        stateLock.lock()
        dispatcher = d
        resetting = false
        if let newIds = newIds { userIdentifiers = newIds }
        stateLock.unlock()
        // The old identity's launch metadata stays with it; the new one needs its own. APP_LAUNCH went
        // in before the pointer came back, like in `initialize`.
        if newIds != nil { KPlatformHooks.onUIThread { reportDeviceLaunchEvents(d) } }
    }

    /// The body of `resetState`, apart from the facade's statics so tests can run it on a folder of
    /// their own: saves the new identifiers and switches `d` to them. Returns the new identifiers, or
    /// nil if they could not be saved and the identity is unchanged.
    ///
    /// Every batch file is named with the install id it uploads under, so nothing on disk is renamed.
    static func resetIdentity(_ d: KEventDispatcher, _ store: KStorage) -> UserIdentifiers? {
        // What was collected goes to disk under the old identity before the switch.
        d.persistNow()
        let newIds = UserIdentifiers(installId: KGuid.newGuid(), userId: KGuid.empty)
        guard store.saveIdentifiers(newIds) else {
            KLog.error("resetState: could not persist the new identifiers. Call ignored.")
            return nil
        }
        d.switchIdentity(installId: newIds.installId, dataSessionId: KGuid.newGuid())
        reportAppLaunch(d)
        return newIds
    }
}
