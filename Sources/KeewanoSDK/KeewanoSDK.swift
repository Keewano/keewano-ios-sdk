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

    /// Serializes ``initialize(config:)`` so concurrent calls can't build two engines.
    private static let initLock = NSLock()
    /// Guards the two references below. Held only for the assignment/read, never across a call out.
    private static let stateLock = NSLock()

    // `nonisolated(unsafe)` on the three below states what `stateLock` already enforces: every read
    // and write goes through it (see `currentDispatcher()` and the accessors near the bottom of this
    // file). Swift 6 cannot see an `NSLock`, so the assertion has to be written down. It asserts
    // safety rather than providing it — if an access is ever added that skips `stateLock`, nothing
    // here will complain.
    nonisolated(unsafe) private static var dispatcher: KEventDispatcher?
    nonisolated(unsafe) private static var storage: KStorage?
    /// The install/user identity established at init, cached for the process lifetime. Read by
    /// `installId()`/`setUserId` instead of re-reading from disk — which would be slower, could return
    /// nil on a transient read error, and (worse) could mint a *different* install id than the one the
    /// dispatcher is already stamping into batches if the ids file were deleted mid-session.
    nonisolated(unsafe) private static var userIdentifiers: UserIdentifiers?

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

        let workDir = (baseDir as NSString).appendingPathComponent("batches")
        let d = KEventDispatcher(
            workingDirectory: workDir,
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

    private static func currentDispatcher() -> KEventDispatcher? {
        stateLock.lock(); defer { stateLock.unlock() }
        return dispatcher
    }

    private static func currentStorage() -> KStorage? {
        stateLock.lock(); defer { stateLock.unlock() }
        return storage
    }

    private static func currentIdentifiers() -> UserIdentifiers? {
        stateLock.lock(); defer { stateLock.unlock() }
        return userIdentifiers
    }

    private static func withDispatcher(_ body: (KEventDispatcher) -> Void) {
        guard let d = currentDispatcher() else {
            KLog.warn(
                "SDK not initialized; event dropped. Call KeewanoSDK.initialize() or add a "
                    + "\(KeewanoConfig.plistKeyAPIKey) entry to Info.plist."
            )
            return
        }
        body(d)
    }

    // MARK: - Privacy & consent

    /// Sets the player's consent for data collection (GDPR/CCPA). If "require consent" is enabled,
    /// data is buffered until this is called with `true`; calling with `false` discards buffered data
    /// and stops collection.
    public static func setUserConsent(_ consentGiven: Bool) {
        withDispatcher { d in
            let state = d.setUserConsent(consentGiven)
            currentStorage()?.saveUserConsentState(state)
        }
    }

    /// Reports the original registration date for users who existed before SDK integration, so
    /// veteran players are not counted as new. Only effective once per installation.
    public static func reportUserRegisteredBeforeSDKIntegration(_ originalRegistrationTime: Date) {
        withDispatcher { d in
            guard let store = currentStorage() else { return }
            if store.hasPreSdkRegistrationBeenReported() { return }

            let seconds = Int64(originalRegistrationTime.timeIntervalSince1970)
            if seconds >= Int64(Date().timeIntervalSince1970) {
                KLog.warn("reportUserRegisteredBeforeSDKIntegration: date must be in the past. Call ignored.")
                return
            }
            // Report first, then latch. The marker is fsynced immediately while the event only lands in
            // memory, so latching first meant a process death in between lost the event permanently --
            // and the guard then refused to ever send it again. This ordering can at worst repeat the
            // event after an unlucky crash, which is harmless by comparison.
            d.reportPreSdkRegistrationDate(seconds)
            d.persistNow()
            guard store.markPreSdkRegistrationAsReported() else {
                KLog.warn("Could not persist the pre-SDK registration marker; not reporting to avoid duplicates.")
                return
            }
        }
    }

    // MARK: - Identity

    /// The unique, anonymous installation ID, or nil if the SDK is not initialized (or the id could
    /// not be read this launch).
    public static func installId() -> String? {
        currentIdentifiers()?.installId.description
    }

    /// Associates a numeric user id with this installation. Assign only once.
    public static func setUserId(_ uid: UInt64) {
        withDispatcher { persistAndSetUserId(KGuid.fromUInt64(uid), $0) }
    }

    /// Associates a UUID/GUID string user id with this installation. Assign only once.
    public static func setUserId(_ uid: String) {
        withDispatcher { d in
            guard let guid = kguidFromStringOrNil(uid) else {
                KLog.error_private("setUserId: '\(uid)' is not a valid GUID string.")
                KLog.error("setUserId: not a valid GUID string.")
                return
            }
            persistAndSetUserId(guid, d)
        }
    }

    private static func persistAndSetUserId(_ guid: KGuid, _ d: KEventDispatcher) {
        // Mutate the cached identity in place and persist it — no disk re-read, and the cached install
        // id stays the one the dispatcher is stamping into batches. If the cache is nil, init didn't
        // complete (it can't be nil once a dispatcher exists, which is the only way we reach here), so
        // give up rather than assign a user id to a half-built SDK.
        guard let ids = currentIdentifiers() else { return }
        ids.userId = guid
        currentStorage()?.saveIdentifiers(ids)
        d.setUserId(guid)
    }

    // MARK: - Argument validation
    //
    // Checked once here, at the boundary — never in KBuffer. The primitives are on the hot path of
    // every event and run inside locks on the app's own threads, so a `precondition` down there would
    // surface as a crash thrown out of a public report* call. Here there is still a caller to blame
    // and a sane fallback: log which argument was wrong and drop the event.
    //
    // Two failure shapes: numbers (the API takes `Int64`, the wire carries `uint32`, and the gap used
    // to resolve as a silent mask — a refund modelled as -100 arrived as ~4.29e9), and strings (an
    // empty/whitespace value is structurally valid, so it uploaded cleanly and became an
    // unattributable bucket in the exact dimension the event exists to segment by).

    /// Longest dimension value we put on the wire; longer values are truncated, not dropped, so a
    /// chatty caller loses precision instead of the whole event.
    private static let MAX_STRING_LENGTH = 256

    /// Error messages carry stack traces, so they get a far larger budget — and are truncated, never
    /// dropped for length: a clipped trace is worth far more than no error at all.
    private static let MAX_ERROR_LENGTH = 8 * 1024

    /// Validates a dimension value: blank is rejected (nothing useful to record → drop the event),
    /// over-long is truncated to `maxLength`. Returns nil if the event should be dropped.
    private static func nonBlank(_ value: String, _ param: String, maxLength: Int = MAX_STRING_LENGTH) -> String? {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KLog.error_private("\(param) must not be empty; event dropped.")
            KLog.error("Parameter must not be empty; event dropped.")
            return nil
        }
        if value.count > maxLength {
            KLog.warn_private("\(param) is \(value.count) chars; truncated to \(maxLength).")
            KLog.warn("Parameter value length \(value.count) chars; truncated to \(maxLength).")
            return String(value.prefix(maxLength))
        }
        return value
    }

    private static func validUInt32(_ value: Int64, _ param: String) -> Bool {
        if value < 0 || value > Int64(UInt32.max) {
            KLog.error_private("\(param) (\(value)) is out of range 0...\(UInt32.max); event dropped.")
            KLog.error("Parameter value (\(value)) is out of range 0...\(UInt32.max); event dropped.")
            return false
        }
        return true
    }

    private static func validUInt16(_ value: Int, _ param: String) -> Bool {
        if value < 0 || value > Int(UInt16.max) {
            KLog.error_private("\(param) (\(value)) is out of range 0...\(UInt16.max); event dropped.")
            KLog.error("Parameter value (\(value)) is out of range 0...\(UInt16.max); event dropped.")
            return false
        }
        return true
    }

    /// Finiteness only — no sign check. A revenue amount must be non-negative (`validAmount`), but a
    /// custom-event float is an arbitrary measurement and may legitimately be negative. NaN/Infinity
    /// serialize to garbage either way.
    private static func validFinite(_ value: Float, _ param: String) -> Bool {
        if !value.isFinite {
            KLog.error_private("\(param) (\(value)) must be a finite number; event dropped.")
            KLog.error("Parameter value (\(value)) must be a finite number; event dropped.")
            return false
        }
        return true
    }

    private static func validAmount(_ value: Float, _ param: String) -> Bool {
        if !value.isFinite || value < 0 {
            KLog.error_private("\(param) (\(value)) must be a finite, non-negative number; event dropped.")
            KLog.error("Parameter value (\(value)) must be a finite, non-negative number; event dropped.")
            return false
        }
        return true
    }

    /// Validates an item list against the wire limits. Returns false — meaning drop the whole event —
    /// on the first bad entry, so a malformed economy event never lands half-written.
    ///
    /// Three ways a list is rejected, and each is a deliberate choice of *drop* over *repair*:
    ///
    ///  - **Too many entries.** The dispatcher can only write `MAX_ITEMS_PER_EVENT` of them, so a
    ///    longer list would arrive silently shortened. A partial economy event is not a smaller
    ///    event, it is a wrong one — balances that don't add up are worse than a gap.
    ///  - **A blank or over-long name.** Unlike a plain dimension value, which `nonBlank` truncates,
    ///    an item name is an *identifier* — it keys the item in the economy — so a clipped one is a
    ///    corrupted key. This also stops one giant name from pushing a single event past the batch
    ///    slicing threshold, which cannot split an event.
    ///  - **A count outside `uint32`**, which is what the wire format carries.
    ///
    /// `caller` names the reporting method in the log, because `param` alone ("items") does not say
    /// which of the six item-reporting entry points rejected the call.
    private static func validItems(_ items: [Item], _ param: String, _ caller: String) -> Bool {
        if items.count > KEventDispatcher.MAX_ITEMS_PER_EVENT {
            KLog.error(
                "\(caller): '\(param)' has \(items.count) entries, over the "
                    + "\(KEventDispatcher.MAX_ITEMS_PER_EVENT) limit; event dropped.")
            return false
        }
        for item in items {
            let name = item.uniqItemName
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > MAX_STRING_LENGTH {
                // Split as everywhere else in this file: the app's own strings go to the private log,
                // and the public one says what happened without quoting them.
                KLog.error_private(
                    "\(caller): '\(param)[\(name)]' is blank or over \(MAX_STRING_LENGTH) chars; event dropped.")
                KLog.error(
                    "\(caller): '\(param)' contains an item with a blank or over-\(MAX_STRING_LENGTH)-char "
                        + "name; event dropped.")
                return false
            }
            // Reuses the shared uint32 rule, which already logs with the same public/private split.
            guard validUInt32(item.count, "\(caller): '\(param)[\(name)].count'") else { return false }
        }
        return true
    }

    // Testing hooks for the boundary string limits (dimension vs error budgets). Not public API.
    /// Testing hook: the live dispatcher, so a test can assert on what the SDK actually buffered
    /// after driving the real `initialize` → auto-tracker → facade path.
    static func _testDispatcher() -> KEventDispatcher? { currentDispatcher() }

    static var _testMaxStringLength: Int { MAX_STRING_LENGTH }
    static var _testMaxErrorLength: Int { MAX_ERROR_LENGTH }
    static func _testCapDimension(_ value: String) -> String? { nonBlank(value, "test") }
    static func _testCapError(_ value: String) -> String? { nonBlank(value, "test", maxLength: MAX_ERROR_LENGTH) }
    static func _testValidUInt16(_ value: Int) -> Bool { validUInt16(value, "test") }
    static func _testValidUInt32(_ value: Int64) -> Bool { validUInt32(value, "test") }
    static func _testValidFinite(_ value: Float) -> Bool { validFinite(value, "test") }
    static func _testAcceptsItems(_ items: [Item]) -> Bool { validItems(items, "test", "test") }
    static func _testValidSingleByteGroup(_ group: Character) -> Bool { validSingleByteGroup(group, "test") }
    static var _testMaxItemsPerEvent: Int { KEventDispatcher.MAX_ITEMS_PER_EVENT }

    // MARK: - UI events

    /// Manually reports a button/interactive-element click.
    public static func reportButtonClick(_ buttonName: String) {
        guard let name = nonBlank(buttonName, "buttonName") else { return }
        withDispatcher { $0.reportButtonClick(name) }
    }

    /// Reports a window/popup open event.
    public static func reportWindowOpen(_ windowName: String) {
        guard let name = nonBlank(windowName, "windowName") else { return }
        withDispatcher { $0.reportWindowOpen(name) }
    }

    /// Reports a window/popup close event.
    public static func reportWindowClose(_ windowName: String) {
        guard let name = nonBlank(windowName, "windowName") else { return }
        withDispatcher { $0.reportWindowClose(name) }
    }

    /// Reports a deep link that opened the app.
    ///
    /// Deep links arrive through the app's own `UIApplicationDelegate` / `UISceneDelegate`
    /// callbacks, which the SDK cannot observe without swizzling the host app's delegate. Call this
    /// from `application(_:open:options:)` (or the scene equivalent) so the event is still reported.
    public static func reportDeepLink(_ url: String) {
        // A deep-link URL is not a short dimension label; give it the full wire budget rather than the
        // 256-char dimension cap (matching Android, whose internally-captured deep links are bounded
        // only by the dispatcher's wire backstop).
        guard let url = nonBlank(url, "url", maxLength: KEventDispatcher.MAX_EVENT_STRING_CHARS) else { return }
        withDispatcher { $0.reportDeepLink(url) }
    }

    // MARK: - Monetization: in-app purchases

    /// Reports a validated in-app purchase priced in US cents. Call ONLY after server validation.
    public static func reportInAppPurchase(_ productName: String, priceUsdCents: Int64) {
        guard let name = nonBlank(productName, "productName"),
            validUInt32(priceUsdCents, "priceUsdCents")
        else { return }
        withDispatcher { $0.reportInAppPurchase(name, priceUsdCents: priceUsdCents) }
    }

    /// Reports a validated in-app purchase in local currency (ISO 4217 code).
    public static func reportInAppPurchase(_ productName: String, localizedPrice: Float, currencyCode: String) {
        guard let name = nonBlank(productName, "productName"),
            let code = nonBlank(currencyCode, "currencyCode"),
            validAmount(localizedPrice, "localizedPrice")
        else { return }
        withDispatcher { $0.reportInAppPurchase(name, localizedPrice: localizedPrice, currencyCode: code) }
    }

    /// Reports virtual items granted from a validated in-app purchase.
    public static func reportInAppPurchaseItemsGranted(_ productName: String, items: [Item] = []) {
        guard let name = nonBlank(productName, "productName"),
            validItems(items, "items", "reportInAppPurchaseItemsGranted")
        else { return }
        withDispatcher { $0.reportInAppPurchaseItemsGranted(name, items: items) }
    }

    // MARK: - Monetization: ads

    /// Reports that an ad opportunity was offered to the user.
    public static func reportAdOffered(_ placement: String, adType: AdType) {
        guard let placement = nonBlank(placement, "placement") else { return }
        withDispatcher { $0.reportAdOffered(placement, adType: adType.value) }
    }

    /// Reports ad revenue in US cents.
    public static func reportAdRevenue(_ placement: String, revenueUsdCents: Int64) {
        guard let placement = nonBlank(placement, "placement"),
            validUInt32(revenueUsdCents, "revenueUsdCents")
        else { return }
        withDispatcher { $0.reportAdRevenue(placement, revenueUsdCents: revenueUsdCents) }
    }

    /// Reports ad revenue in local currency (ISO 4217 code).
    public static func reportAdRevenue(_ placement: String, localizedRevenue: Float, currencyCode: String) {
        guard let placement = nonBlank(placement, "placement"),
            let code = nonBlank(currencyCode, "currencyCode"),
            validAmount(localizedRevenue, "localizedRevenue")
        else { return }
        withDispatcher { $0.reportAdRevenue(placement, localizedRevenue: localizedRevenue, currencyCode: code) }
    }

    /// Reports virtual items granted from watching an ad (e.g. rewarded video).
    public static func reportAdItemsGranted(_ placement: String, items: [Item] = []) {
        guard let placement = nonBlank(placement, "placement"),
            validItems(items, "items", "reportAdItemsGranted")
        else { return }
        withDispatcher { $0.reportAdItemsGranted(placement, items: items) }
    }

    // MARK: - Monetization: subscriptions

    /// Reports subscription billing revenue in US cents (initial, conversion, or renewal).
    public static func reportSubscriptionRevenue(_ packageName: String, revenueUsdCents: Int64) {
        guard let pkg = nonBlank(packageName, "packageName"),
            validUInt32(revenueUsdCents, "revenueUsdCents")
        else { return }
        withDispatcher { $0.reportSubscriptionRevenue(pkg, revenueUsdCents: revenueUsdCents) }
    }

    /// Reports subscription billing revenue in local currency (ISO 4217 code).
    public static func reportSubscriptionRevenue(_ packageName: String, localizedRevenue: Float, currencyCode: String) {
        guard let pkg = nonBlank(packageName, "packageName"),
            let code = nonBlank(currencyCode, "currencyCode"),
            validAmount(localizedRevenue, "localizedRevenue")
        else { return }
        withDispatcher { $0.reportSubscriptionRevenue(pkg, localizedRevenue: localizedRevenue, currencyCode: code) }
    }

    /// Reports virtual items granted from an active subscription.
    public static func reportSubscriptionItemsGranted(_ packageName: String, items: [Item] = []) {
        guard let pkg = nonBlank(packageName, "packageName"),
            validItems(items, "items", "reportSubscriptionItemsGranted")
        else { return }
        withDispatcher { $0.reportSubscriptionItemsGranted(pkg, items: items) }
    }

    // MARK: - Economy

    /// Reports an item exchange at a location: `from` items are deducted, `to` items are added.
    /// Pass an empty array for one-sided transactions.
    public static func reportItemsExchange(_ exchangeLocation: String, from: [Item] = [], to: [Item] = []) {
        guard let loc = nonBlank(exchangeLocation, "exchangeLocation"),
            validItems(from, "from", "reportItemsExchange"),
            validItems(to, "to", "reportItemsExchange")
        else { return }
        withDispatcher { $0.reportItemExchange(loc, from: from, to: to) }
    }

    /// Resets/initializes the user's item balances at a location.
    public static func reportItemsReset(_ location: String, items: [Item] = []) {
        guard let loc = nonBlank(location, "location"),
            validItems(items, "items", "reportItemsReset")
        else { return }
        withDispatcher { $0.reportItemsReset(loc, items: items) }
    }

    // MARK: - Acquisition, progression & experimentation

    /// Reports the marketing campaign that acquired this user.
    public static func reportInstallCampaign(_ campaignName: String) {
        guard let name = nonBlank(campaignName, "campaignName") else { return }
        withDispatcher { $0.reportInstallCampaign(name) }
    }

    /// Reports the in-game language (useful when it differs from the system language).
    public static func reportGameLanguage(_ language: String) {
        guard let language = nonBlank(language, "language") else { return }
        withDispatcher { $0.reportGameLanguage(language) }
    }

    /// Reports a milestone reached during onboarding/tutorial (used to build the FTUE funnel).
    public static func reportOnboardingMilestone(_ milestoneName: String) {
        guard let name = nonBlank(milestoneName, "milestoneName") else { return }
        withDispatcher { $0.reportOnboardingMilestone(name) }
    }

    /// Assigns the user to an A/B test group.
    ///
    /// `group` must fit in a single byte — an ASCII letter or digit is the usual choice. The backend
    /// reads exactly one byte for this field, so anything wider is refused here rather than written:
    /// a multi-byte group would shift every event after it in the batch, corrupting the whole upload
    /// instead of just this one event.
    public static func reportABTestGroupAssignment(_ testName: String, group: Character) {
        guard let name = nonBlank(testName, "testName"),
            validSingleByteGroup(group, "reportABTestGroupAssignment")
        else { return }
        withDispatcher { $0.assignToABTestGroup(name, group) }
    }

    /// True if `group` can be written as the single byte the wire carries.
    ///
    /// Two ways to fail, both dropping the event. A grapheme cluster built from several scalars —
    /// `"e"` plus a combining accent, a flag, an emoji with a skin-tone modifier — is more than one
    /// character's worth of data however it is encoded. And a single scalar above 255 has no
    /// one-byte representation.
    ///
    /// Swift's `Character` already rules out the empty and multi-character cases that the other SDKs
    /// have to check for at runtime, so only the width is left to verify.
    private static func validSingleByteGroup(_ group: Character, _ caller: String) -> Bool {
        if group.unicodeScalars.count == 1, let scalar = group.unicodeScalars.first,
            scalar.value <= UInt32(UInt8.max)
        {
            return true
        }
        KLog.error_private("\(caller): group '\(group)' does not fit in a single byte; event dropped.")
        KLog.error(
            "\(caller): 'group' must be a character that fits in one byte (code point 0...255); "
                + "event dropped.")
        return false
    }

    // MARK: - Diagnostics & testing

    /// Manually logs a technical error. Uncaught exceptions are captured automatically.
    public static func logError(_ message: String) {
        // Error messages carry stack traces, so they get the far larger `MAX_ERROR_LENGTH` budget.
        guard let message = nonBlank(message, "message", maxLength: MAX_ERROR_LENGTH) else { return }
        withDispatcher { $0.logError(message) }
    }

    /// Marks this device as a test user so Keewano AI excludes it from production analytics.
    public static func markAsTestUser(_ testerName: String) {
        guard let name = nonBlank(testerName, "testerName") else { return }
        withDispatcher { $0.setTestUserName(name) }
    }

    // MARK: - Custom events (bridge for codegen-generated reporters)
    //
    // Codegen emits its file into the **app's** repository, not into the SDK, so the SDK can ship
    // through SPM/CocoaPods unmodified. That generated file cannot reach these `internal`
    // bridges across the module boundary, so it goes through the public ``KeewanoCodegen`` namespace,
    // which forwards here. The typed wrappers it emits are extensions on this class, so app code still
    // calls `KeewanoSDK.reportEnemyKilled("orc")`.
    //
    // See `docs-internal/custom-events.md` for the generated-file contract.
    //
    // Custom event ids are >= KEvents.CUSTOM_EVENT_ID_MIN; anything below is a codegen bug and is
    // dropped rather than corrupting the event stream.
    //
    // Payloads are validated to the same standard as the predefined API: a custom event should not be
    // able to put a negative "unsigned" value, a NaN, or a blank dimension on the wire when the same
    // value on a built-in event would be refused. These guards have to live in this hand-written
    // bridge rather than in the generated wrappers — the generated file is rewritten in full on every
    // regeneration, so anything added there is wiped, while every custom event passes through here.

    private static func isCustomId(_ eventId: Int) -> Bool {
        if eventId < Int(KEvents.CUSTOM_EVENT_ID_MIN) || eventId > Int(UInt16.max) {
            KLog.error(
                "reportCustomEvent: id \(eventId) is outside the custom-event range "
                    + "(\(KEvents.CUSTOM_EVENT_ID_MIN)...\(UInt16.max)); ignored."
            )
            return false
        }
        return true
    }

    static func reportCustomEvent(_ eventId: Int) {
        guard isCustomId(eventId) else { return }
        withDispatcher { $0.addEvent(UInt16(eventId)) }
    }

    /// No value check, and none is possible: an `Int32` maps one-to-one onto the `int32` the wire
    /// carries, so every value the parameter can hold is already exactly representable. The same goes
    /// for the `Bool` overload below. Contrast the ones that do validate — `Int64` is wider than its
    /// `uint32` field, `Float` admits NaN and infinities, `String` is unbounded and can be blank, and
    /// the pair is deliberately widened to `Int` to keep a trapping conversion out of the caller.
    static func reportCustomEvent(_ eventId: Int, _ value: Int32) {
        guard isCustomId(eventId) else { return }
        withDispatcher { $0.addEventInt(UInt16(eventId), value) }
    }

    static func reportCustomEvent(_ eventId: Int, _ value: Int64) {
        guard isCustomId(eventId) else { return }
        guard validUInt32(value, "reportCustomEvent(\(eventId)) value") else { return }
        withDispatcher { $0.addEventUInt(UInt16(eventId), value) }
    }

    static func reportCustomEvent(_ eventId: Int, _ value: Bool) {
        guard isCustomId(eventId) else { return }
        withDispatcher { $0.addEventBool(UInt16(eventId), value) }
    }

    static func reportCustomEvent(_ eventId: Int, _ value: Float) {
        guard isCustomId(eventId) else { return }
        guard validFinite(value, "reportCustomEvent(\(eventId)) value") else { return }
        withDispatcher { $0.addEventFloat(UInt16(eventId), value) }
    }

    static func reportCustomEvent(_ eventId: Int, _ value: String) {
        guard isCustomId(eventId) else { return }
        guard let value = nonBlank(value, "reportCustomEvent(\(eventId)) value") else { return }
        withDispatcher { $0.addEvent(UInt16(eventId), value) }
    }

    /// An x,y pair of unsigned 16-bit values — the shape `SCREEN_RESOLUTION` uses.
    ///
    /// Takes `Int` rather than `UInt16` on purpose. A generated wrapper handed an out-of-range value
    /// would otherwise have to convert with `UInt16(...)`, which **traps** — and an analytics SDK must
    /// never take its host down. Widening here and validating means a bad coordinate drops the event
    /// with a log, matching the rest of the public API.
    static func reportCustomEventUShortPair(_ eventId: Int, _ x: Int, _ y: Int) {
        guard isCustomId(eventId) else { return }
        guard validUInt16(x, "reportCustomEventUShortPair(\(eventId)) x") else { return }
        guard validUInt16(y, "reportCustomEventUShortPair(\(eventId)) y") else { return }
        withDispatcher { $0.addEventUShortPair(UInt16(eventId), UInt16(x), UInt16(y)) }
    }
}
