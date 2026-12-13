import Foundation

// The event writers and the report API (invoked by the facade / platform layer). Each goes through
// `record`, which holds the event buffer's lock while it writes into the collecting batch, so nothing
// here touches the batches or locks directly.
extension KEventDispatcher {

    func addEvent(_ eventType: UInt16) {
        record { buf, ts in buf.writeEventId(ts, eventType) }
    }

    func addEvent(_ eventType: UInt16, _ str: String) {
        record { buf, ts in
            buf.writeEventId(ts, eventType)
            buf.writeString(Self.capped(str))
        }
    }

    func addEventUInt(_ eventType: UInt16, _ value: Int64) {
        record { buf, ts in
            buf.writeEventId(ts, eventType)
            buf.writeUInt32(UInt32(truncatingIfNeeded: value))
        }
    }

    func addEventInt(_ eventType: UInt16, _ value: Int32) {
        record { buf, ts in
            buf.writeEventId(ts, eventType)
            buf.writeInt32(value)
        }
    }

    func addEventFloat(_ eventType: UInt16, _ value: Float) {
        record { buf, ts in
            buf.writeEventId(ts, eventType)
            buf.writeFloat(value)
        }
    }

    func addEventUShortPair(_ eventType: UInt16, _ x: UInt16, _ y: UInt16) {
        record { buf, ts in
            buf.writeEventId(ts, eventType)
            buf.writeUInt16(x)
            buf.writeUInt16(y)
        }
    }

    func addEventBool(_ eventType: UInt16, _ flag: Bool) {
        record { buf, ts in
            buf.writeEventId(ts, eventType)
            buf.writeRawByte(flag ? 2 : 1)
        }
    }

    private func addEventTimestampSeconds(_ eventType: UInt16, _ seconds: Int64) {
        record { buf, ts in
            buf.writeEventId(ts, eventType)
            buf.writeUInt32(UInt32(truncatingIfNeeded: seconds))
        }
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

        record { buf, ts in
            buf.writeEventId(ts, KEvents.AB_TEST_ASSIGNMENT)
            buf.writeString(testName)
            buf.writeRawByte(groupByte)
        }
    }

    func reportInAppPurchase(_ productName: String, priceUsdCents: Int64) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.PURCHASE_TIMESTAMP)
            buf.writeUInt32(UInt32(truncatingIfNeeded: ts))
            buf.writeEventId(ts, KEvents.PURCHASE_PRODUCT_ID)
            buf.writeString(productName)
            buf.writeEventId(ts, KEvents.PURCHASE_PRODUCT_PRICE_USD_CENTS)
            buf.writeUInt32(UInt32(truncatingIfNeeded: priceUsdCents))
        }
    }

    func reportInAppPurchase(_ productName: String, localizedPrice: Float, currencyCode: String) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.PURCHASE_TIMESTAMP)
            buf.writeUInt32(UInt32(truncatingIfNeeded: ts))
            buf.writeEventId(ts, KEvents.PURCHASE_PRODUCT_ID)
            buf.writeString(productName)
            buf.writeEventId(ts, KEvents.PURCHASE_LOCAL_CURRENCY_NAME)
            buf.writeString(currencyCode)
            buf.writeEventId(ts, KEvents.PURCHASE_LOCAL_CURRENCY_AMOUNT)
            buf.writeFloat(localizedPrice)
        }
    }

    func reportAdOffered(_ placement: String, adType: Int) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.AD_OFFERED_PLACEMENT)
            buf.writeString(placement)
            buf.writeEventId(ts, KEvents.AD_OFFERED_TYPE)
            buf.writeRawByte(UInt8(truncatingIfNeeded: adType))
        }
    }

    func reportAdRevenue(_ placement: String, revenueUsdCents: Int64) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.AD_REVENUE_TIMESTAMP)
            buf.writeUInt32(UInt32(truncatingIfNeeded: ts))
            buf.writeEventId(ts, KEvents.AD_REVENUE_PLACEMENT)
            buf.writeString(placement)
            buf.writeEventId(ts, KEvents.AD_REVENUE_USD_CENTS)
            buf.writeUInt32(UInt32(truncatingIfNeeded: revenueUsdCents))
        }
    }

    func reportAdRevenue(_ placement: String, localizedRevenue: Float, currencyCode: String) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.AD_REVENUE_TIMESTAMP)
            buf.writeUInt32(UInt32(truncatingIfNeeded: ts))
            buf.writeEventId(ts, KEvents.AD_REVENUE_PLACEMENT)
            buf.writeString(placement)
            buf.writeEventId(ts, KEvents.AD_REVENUE_LOCAL_CURRENCY_NAME)
            buf.writeString(currencyCode)
            buf.writeEventId(ts, KEvents.AD_REVENUE_LOCAL_CURRENCY_AMOUNT)
            buf.writeFloat(localizedRevenue)
        }
    }

    func reportSubscriptionRevenue(_ packageName: String, revenueUsdCents: Int64) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.SUBSCRIPTION_REVENUE_TIMESTAMP)
            buf.writeUInt32(UInt32(truncatingIfNeeded: ts))
            buf.writeEventId(ts, KEvents.SUBSCRIPTION_REVENUE_PACKAGE)
            buf.writeString(packageName)
            buf.writeEventId(ts, KEvents.SUBSCRIPTION_REVENUE_USD_CENTS)
            buf.writeUInt32(UInt32(truncatingIfNeeded: revenueUsdCents))
        }
    }

    func reportSubscriptionRevenue(_ packageName: String, localizedRevenue: Float, currencyCode: String) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.SUBSCRIPTION_REVENUE_TIMESTAMP)
            buf.writeUInt32(UInt32(truncatingIfNeeded: ts))
            buf.writeEventId(ts, KEvents.SUBSCRIPTION_REVENUE_PACKAGE)
            buf.writeString(packageName)
            buf.writeEventId(ts, KEvents.SUBSCRIPTION_LOCAL_CURRENCY_NAME)
            buf.writeString(currencyCode)
            buf.writeEventId(ts, KEvents.SUBSCRIPTION_LOCAL_CURRENCY_AMOUNT)
            buf.writeFloat(localizedRevenue)
        }
    }

    func reportItemExchange(_ exchangePoint: String, from: [Item], to: [Item]) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.ITEMS_EXCHANGE)
            buf.writeString(exchangePoint)
            Self.writeItems(buf, from)
            Self.writeItems(buf, to)
        }
    }

    func reportItemsReset(_ location: String, items: [Item]) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.ITEMS_RESET)
            buf.writeString(location)
            Self.writeItems(buf, items)
        }
    }

    func reportInAppPurchaseItemsGranted(_ productId: String, items: [Item]) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.ITEMS_PURCHASED_GRANT)
            buf.writeString(productId)
            Self.writeItems(buf, items)
        }
    }

    func reportAdItemsGranted(_ placement: String, items: [Item]) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.ITEMS_AD_GRANTED)
            buf.writeString(placement)
            Self.writeItems(buf, items)
        }
    }

    func reportSubscriptionItemsGranted(_ packageName: String, items: [Item]) {
        record { buf, ts in
            buf.writeEventId(ts, KEvents.ITEMS_SUBSCRIPTION_GRANTED)
            buf.writeString(packageName)
            Self.writeItems(buf, items)
        }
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
    func reportOnboardingMilestone(_ milestone: String) { addEvent(KEvents.ONBOARDING_MILESTONE, milestone) }

    /// Last-mile wire-safety cap on string payloads. The public API validates its arguments and says
    /// which parameter was wrong; this is the backstop for the SDK's own internal callers — crash
    /// stack traces and deep-link URLs are both unbounded in principle, and one event larger than
    /// `BATCH_CUTTING_THRESHOLD` cannot be split, because cut points only fall between events.
    private static func capped(_ str: String) -> String {
        if str.count <= MAX_EVENT_STRING_CHARS { return str }
        KLog.warn("Event string of \(str.count) chars truncated to \(MAX_EVENT_STRING_CHARS).")
        return String(str.prefix(MAX_EVENT_STRING_CHARS))
    }

    /// Writes an item list, capped at `MAX_ITEMS_PER_EVENT`. Uncapped, a large list produces a single
    /// event bigger than `BATCH_CUTTING_THRESHOLD`, which the slicing logic cannot split — cut points
    /// only fall between events.
    private static func writeItems(_ buf: KBuffer, _ items: [Item]) {
        let count = min(items.count, MAX_ITEMS_PER_EVENT)
        if count < items.count {
            KLog.error("Item list truncated from \(items.count) to \(count) entries; see Item docs.")
        }
        buf.writeInt32(Int32(count))
        for i in 0..<count {
            buf.writeString(items[i].uniqItemName)
            buf.writeUInt32(UInt32(truncatingIfNeeded: items[i].count))
        }
    }
}

extension KBuffer {
    /// Starts an event: its timestamp (seconds, truncated to 32 bits) and its id.
    func writeEventId(_ timestamp: Int64, _ eventId: UInt16) {
        writeUInt32(UInt32(truncatingIfNeeded: timestamp))
        writeUInt16(eventId)
    }
}
