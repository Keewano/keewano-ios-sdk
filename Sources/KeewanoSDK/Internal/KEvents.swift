import Foundation

/// Predefined event IDs. These are **permanent** and must match the Keewano backend
/// (`predefined_events.h`). Once assigned, a number never changes.
///
/// The id space is partitioned: predefined events occupy `0..<CUSTOM_EVENT_ID_MIN`; custom events
/// (codegen-generated) occupy `CUSTOM_EVENT_ID_MIN` and above.
enum KEvents {
    /// First id in the custom-event range; ids below this are reserved for predefined events.
    static let CUSTOM_EVENT_ID_MIN: UInt16 = 2500

    static let APP_LAUNCH: UInt16 = 2
    static let SESSION_START: UInt16 = 3
    static let SESSION_END: UInt16 = 4
    static let GENUINITY_CHECK: UInt16 = 5
    static let DEVICE_TYPE: UInt16 = 6
    static let GPU_TYPE: UInt16 = 7
    static let OS: UInt16 = 8
    static let RAM_SIZE: UInt16 = 9
    static let VRAM_SIZE: UInt16 = 10
    static let SCREEN_RESOLUTION: UInt16 = 11
    static let SYSTEM_LANG: UInt16 = 12
    static let ERROR_MSG: UInt16 = 13
    static let LOW_MEM_WARNING: UInt16 = 14
    static let INSTALL_CAMPAIGN: UInt16 = 15
    static let SCENE_LOADED: UInt16 = 16
    static let SCENE_UNLOADED: UInt16 = 17
    static let DEEP_LINK_ACTIVATED: UInt16 = 18
    static let INTERNET_DISCONNECTED: UInt16 = 19
    static let BUTTON_CLICK: UInt16 = 20
    static let EMPTY_SPACE_CLICK: UInt16 = 21
    static let WINDOW_OPEN: UInt16 = 22
    static let WINDOW_CLOSE: UInt16 = 23
    static let ITEMS_EXCHANGE: UInt16 = 24
    static let DAY_IN_GAME_STARTED: UInt16 = 25
    static let COUNTRY: UInt16 = 26

    static let APP_PAUSE: UInt16 = 28
    static let APP_RESUME: UInt16 = 29
    static let INTERNET_CONNECTED: UInt16 = 30

    static let PURCHASE_PRODUCT_ID: UInt16 = 32
    static let PURCHASE_PRODUCT_PRICE_USD_CENTS: UInt16 = 33
    static let PLATFORM: UInt16 = 34

    static let PURCHASE_TIMESTAMP: UInt16 = 35
    static let AB_TEST_ASSIGNMENT: UInt16 = 36

    static let ITEMS_RESET: UInt16 = 37
    static let USER_ID_ASSIGNED: UInt16 = 38

    static let POINTER1_DOWN: UInt16 = 39
    static let POINTER1_UP: UInt16 = 40

    static let BATCH_DROPPED: UInt16 = 42

    static let GAME_LANG: UInt16 = 43
    static let ONBOARDING_MILESTONE: UInt16 = 50
    static let ITEMS_PURCHASED_GRANT: UInt16 = 54

    static let AD_REVENUE_TIMESTAMP: UInt16 = 57
    static let AD_REVENUE_PLACEMENT: UInt16 = 58
    static let AD_REVENUE_USD_CENTS: UInt16 = 59

    static let ITEMS_AD_GRANTED: UInt16 = 60

    static let SUBSCRIPTION_REVENUE_TIMESTAMP: UInt16 = 64
    static let SUBSCRIPTION_REVENUE_PACKAGE: UInt16 = 65
    static let SUBSCRIPTION_REVENUE_USD_CENTS: UInt16 = 66

    static let ITEMS_SUBSCRIPTION_GRANTED: UInt16 = 67

    static let PURCHASE_LOCAL_CURRENCY_NAME: UInt16 = 71
    static let PURCHASE_LOCAL_CURRENCY_AMOUNT: UInt16 = 72
    static let AD_REVENUE_LOCAL_CURRENCY_NAME: UInt16 = 73
    static let AD_REVENUE_LOCAL_CURRENCY_AMOUNT: UInt16 = 74
    static let SUBSCRIPTION_LOCAL_CURRENCY_NAME: UInt16 = 75
    static let SUBSCRIPTION_LOCAL_CURRENCY_AMOUNT: UInt16 = 76

    static let PRE_SDK_REGISTRATION_DATE: UInt16 = 77

    static let AD_OFFERED_PLACEMENT: UInt16 = 78
    static let AD_OFFERED_TYPE: UInt16 = 79
    // TODO: add more predefined events
}

/// Reason for dropping a batch of events.
///
/// Like the event ids above, these values are a **shared wire contract** with the backend and the
/// other SDKs. Once assigned, a number never changes.
enum KBatchDropReason {
    static let BROKEN_CUSTOM_EVENT_MAPPING: Int64 = 1
    static let TOO_MANY_UNSENT_EVENTS: Int64 = 2

    /// The batch was refused by the ingress repeatedly (see `KEventDispatcher.MAX_BATCH_ATTEMPTS`) and
    /// its events were discarded so the queue behind it could drain.
    ///
    /// **Not in use yet.** The backend must learn this value (and it must be mirrored in the other
    /// SDKs / `predefined_events.h`) before anything may report it; until then the send-failure drop
    /// path reports `TOO_MANY_UNSENT_EVENTS`. Reserved here so the number isn't handed out to anything
    /// else in the meantime.
    static let SEND_FAILED: Int64 = 3
}
