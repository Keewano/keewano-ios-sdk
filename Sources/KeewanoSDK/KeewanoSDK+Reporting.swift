import Foundation

// The public report API. Each method checks its arguments (mostly with KeewanoSDK+Validation.swift),
// then hands the event to the dispatcher, dropping it with a warning before initialization.
extension KeewanoSDK {

    // MARK: - Pre-SDK users

    /// Reports the original registration date for users who existed before SDK integration, so
    /// veteran players are not counted as new. Only effective once per installation.
    public static func reportUserRegisteredBeforeSDKIntegration(_ originalRegistrationTime: Date) {
        withDispatcher { d in
            guard let store = currentStorage() else { return }
            if store.hasPreSdkRegistrationBeenReported() { return }

            guard let seconds = pastEpochSeconds(originalRegistrationTime) else { return }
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
}
