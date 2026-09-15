import Foundation

/// SDK configuration.
///
/// Supply this either declaratively via `Info.plist` keys (see ``fromInfoPlist(_:)``) for zero-code
/// initialization, or programmatically by passing an instance to ``KeewanoSDK/initialize(config:)``.
public struct KeewanoConfig {

    /// Production Keewano ingress base URL.
    public static let defaultEndpoint = "https://api.keewano.com/event/ingress/v1/data"

    // MARK: - Info.plist keys

    /// `Info.plist` key holding the Keewano project API key (JWT). Required for auto-initialization.
    public static let plistKeyAPIKey = "KeewanoAPIKey"
    /// `Info.plist` key (Boolean) — buffer data locally until consent is granted.
    public static let plistKeyRequireUserConsent = "KeewanoRequireUserConsent"
    /// `Info.plist` key (Boolean) — turn off automatic control/button click capture.
    public static let plistKeyDisableButtonTracking = "KeewanoDisableButtonTracking"
    /// `Info.plist` key (Boolean) — turn off automatic view-controller WINDOW_OPEN/CLOSE reporting.
    public static let plistKeyDisableViewControllerTracking = "KeewanoDisableViewControllerTracking"
    public static let plistKeyDisableSwiftUINavigationTracking = "KeewanoDisableSwiftUINavigationTracking"
    /// `Info.plist` key (Boolean) — turn off automatic connectivity monitoring / INTERNET_* events.
    public static let plistKeyDisableConnectivityTracking = "KeewanoDisableConnectivityTracking"
    /// `Info.plist` key (String) — override the ingress base URL (integration testing only).
    public static let plistKeyEndpoint = "KeewanoEndpoint"
    /// `Info.plist` key (String) — bearer token for an authenticating proxy (test environments only).
    public static let plistKeyProxyAuthBearer = "KeewanoProxyAuthBearer"

    // MARK: - Values

    /// The Keewano project API key (JWT). Required.
    public let apiKey: String
    /// When true, data is buffered locally but not sent until ``KeewanoSDK/setUserConsent(_:)`` is
    /// called (GDPR/CCPA). Defaults to false.
    public let requireUserConsent: Bool
    /// When true, the SDK will not automatically capture control/button taps. NOT recommended —
    /// automatic clicks give the AI analyst valuable behavioral context.
    public let disableButtonTracking: Bool
    /// When true, the SDK will not automatically report view-controller transitions as
    /// WINDOW_OPEN / WINDOW_CLOSE events.
    public let disableViewControllerTracking: Bool
    /// When true, the SDK will not report SwiftUI navigation destinations.
    ///
    /// Separate from ``disableViewControllerTracking`` because the two name screens differently. A
    /// UIKit controller is named by its class — a code identifier, stable everywhere. A SwiftUI
    /// `NavigationStack` destination is type-erased to `AnyView` before it reaches its controller, so
    /// the only identity left is `navigationTitle`, which is **user-facing text and usually
    /// localized**: the same screen then reports as `Checkout`, `Kasse` and `Caisse`.
    ///
    /// Set this in a multi-locale app and report those screens yourself from `.onAppear` with a
    /// stable key. Automatic UIKit tracking keeps working, so a hybrid app does not have to hand-
    /// instrument screens that were already reporting correctly. Doing both would double-report.
    public let disableSwiftUINavigationTracking: Bool
    /// When true, the SDK will not observe network changes and will not report INTERNET_CONNECTED /
    /// INTERNET_DISCONNECTED. No permission attached to this on iOS
    /// (`NWPathMonitor` needs none); it exists for API parity and to let an app opt out of the events.
    public let disableConnectivityTracking: Bool
    /// The Keewano ingress base URL. Defaults to ``defaultEndpoint``; override only for integration
    /// testing against a staging ingress.
    public let endpoint: String
    /// Optional bearer token sent as `Authorization: Bearer <value>` on every request. Intended for
    /// test environments where the ingress sits behind an authenticating proxy. Leave nil in
    /// production.
    public let proxyAuthBearer: String?

    public init(
        apiKey: String,
        requireUserConsent: Bool = false,
        disableButtonTracking: Bool = false,
        disableViewControllerTracking: Bool = false,
        disableSwiftUINavigationTracking: Bool = false,
        disableConnectivityTracking: Bool = false,
        endpoint: String = KeewanoConfig.defaultEndpoint,
        proxyAuthBearer: String? = nil
    ) {
        self.apiKey = apiKey
        self.requireUserConsent = requireUserConsent
        self.disableButtonTracking = disableButtonTracking
        self.disableViewControllerTracking = disableViewControllerTracking
        self.disableSwiftUINavigationTracking = disableSwiftUINavigationTracking
        self.disableConnectivityTracking = disableConnectivityTracking
        self.endpoint = endpoint
        self.proxyAuthBearer = proxyAuthBearer
    }

    /// Builds a config from the bundle's `Info.plist`, or returns nil if no API key is declared (in
    /// which case auto-init is skipped and the app is expected to call
    /// ``KeewanoSDK/initialize(config:)`` itself).
    public static func fromInfoPlist(_ bundle: Bundle = .main) -> KeewanoConfig? {
        fromInfoDictionary(bundle.infoDictionary)
    }

    /// The parsing half of ``fromInfoPlist(_:)``, split out so it is unit-testable without a bundle.
    static func fromInfoDictionary(_ info: [String: Any]?) -> KeewanoConfig? {
        guard let info = info else { return nil }
        guard let apiKey = nonEmptyString(info[plistKeyAPIKey]) else { return nil }
        return KeewanoConfig(
            apiKey: apiKey,
            requireUserConsent: boolValue(info[plistKeyRequireUserConsent]),
            disableButtonTracking: boolValue(info[plistKeyDisableButtonTracking]),
            disableViewControllerTracking: boolValue(info[plistKeyDisableViewControllerTracking]),
            disableSwiftUINavigationTracking: boolValue(info[plistKeyDisableSwiftUINavigationTracking]),
            disableConnectivityTracking: boolValue(info[plistKeyDisableConnectivityTracking]),
            endpoint: normalizeEndpoint(nonEmptyString(info[plistKeyEndpoint]) ?? defaultEndpoint),
            proxyAuthBearer: nonEmptyString(info[plistKeyProxyAuthBearer])
        )
    }

    /// Validates and canonicalizes an ingress base URL, falling back to ``defaultEndpoint``.
    ///
    /// Not just cosmetic. `KNetwork` builds its request URLs by appending `/in` and `/custom` to this
    /// string, so anything that makes that concatenation land somewhere other than the path silently
    /// misroutes every upload:
    ///
    ///  - A trailing slash produces `…/data//in`.
    ///  - A query produces `…/data?token=abc/in`, whose path is just `…/data` — the `/in` becomes part
    ///    of the query value.
    ///  - A fragment produces `…/data#section/in`, and fragments are never sent to a server at all, so
    ///    again the path is just `…/data`.
    ///
    /// The last two are the dangerous ones: the result is a perfectly valid URL that passes every
    /// other check here, so the SDK would post to the wrong endpoint indefinitely with nothing in the
    /// logs. They are rejected rather than stripped — silently discarding a token someone deliberately
    /// put in the query would be its own confusing bug.
    ///
    /// The `K-Token` API key also travels as a request header, so a non-`https` endpoint would put a
    /// credential on the wire in plaintext. Any malformed value logs and falls back to the default.
    public static func normalizeEndpoint(_ endpoint: String) -> String {
        var cleaned = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        guard let url = URL(string: cleaned), let host = url.host, !host.isEmpty else {
            KLog.error("Endpoint '\(endpoint)' is not a valid URL; using the default.")
            return defaultEndpoint
        }
        guard url.scheme?.lowercased() == "https" else {
            KLog.error("Endpoint '\(endpoint)' is not https; using the default.")
            return defaultEndpoint
        }
        // Checked on the raw string, not on `url.query`/`url.fragment`: a bare trailing `?` or `#`
        // parses to an empty component (or none at all) yet still breaks the concatenation above.
        guard !cleaned.contains("?"), !cleaned.contains("#") else {
            KLog.error("Endpoint '\(endpoint)' must not contain a query or fragment; using the default.")
            return defaultEndpoint
        }
        return cleaned
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty else { return nil }
        return s
    }

    /// Accepts a real Boolean as well as the string/number forms Xcode and build settings produce
    /// (`"YES"`, `"true"`, `1`), so a value substituted from an `.xcconfig` still reads correctly.
    private static func boolValue(_ value: Any?) -> Bool {
        switch value {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.lowercased() {
            case "yes", "true", "1": return true
            default: return false
            }
        default: return false
        }
    }
}
