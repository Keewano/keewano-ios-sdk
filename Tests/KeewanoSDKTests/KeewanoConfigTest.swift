import XCTest
@testable import KeewanoSDK

/// Tests for `KeewanoConfig` and its `Info.plist` parsing.
///
/// The parsing is exercised through `fromInfoDictionary`, the bundle-free half of `fromInfoPlist`,
/// so these run without an app bundle.
final class KeewanoConfigTest: XCTestCase {

    func testDefaults() {
        let config = KeewanoConfig(apiKey: "key")
        XCTAssertEqual("key", config.apiKey)
        XCTAssertFalse(config.requireUserConsent)
        XCTAssertFalse(config.disableButtonTracking)
        XCTAssertFalse(config.disableViewControllerTracking)
        XCTAssertEqual(KeewanoConfig.defaultEndpoint, config.endpoint)
        XCTAssertNil(config.proxyAuthBearer)
    }

    // MARK: - fromInfoDictionary

    func testReturnsNilWhenThereIsNoDictionary() {
        XCTAssertNil(KeewanoConfig.fromInfoDictionary(nil))
    }

    /// No API key means "the app didn't opt in" — auto-init must skip rather than start half-configured.
    func testReturnsNilWithoutAnApiKey() {
        XCTAssertNil(KeewanoConfig.fromInfoDictionary([:]))
        XCTAssertNil(KeewanoConfig.fromInfoDictionary([KeewanoConfig.plistKeyRequireUserConsent: true]))
    }

    func testReturnsNilForAnEmptyApiKey() {
        XCTAssertNil(KeewanoConfig.fromInfoDictionary([KeewanoConfig.plistKeyAPIKey: ""]))
    }

    func testApiKeyOnlyUsesDefaultsForEverythingElse() {
        let config = KeewanoConfig.fromInfoDictionary([KeewanoConfig.plistKeyAPIKey: "jwt-token"])
        XCTAssertEqual("jwt-token", config?.apiKey)
        XCTAssertFalse(config?.requireUserConsent ?? true)
        XCTAssertEqual(KeewanoConfig.defaultEndpoint, config?.endpoint)
        XCTAssertNil(config?.proxyAuthBearer)
    }

    func testReadsEveryKey() {
        let config = KeewanoConfig.fromInfoDictionary([
            KeewanoConfig.plistKeyAPIKey: "jwt-token",
            KeewanoConfig.plistKeyRequireUserConsent: true,
            KeewanoConfig.plistKeyDisableButtonTracking: true,
            KeewanoConfig.plistKeyDisableViewControllerTracking: true,
            KeewanoConfig.plistKeyEndpoint: "https://staging.example.com/ingress",
            KeewanoConfig.plistKeyProxyAuthBearer: "bearer-token",
        ])
        XCTAssertEqual("jwt-token", config?.apiKey)
        XCTAssertTrue(config?.requireUserConsent ?? false)
        XCTAssertTrue(config?.disableButtonTracking ?? false)
        XCTAssertTrue(config?.disableViewControllerTracking ?? false)
        XCTAssertEqual("https://staging.example.com/ingress", config?.endpoint)
        XCTAssertEqual("bearer-token", config?.proxyAuthBearer)
    }

    /// An empty endpoint/bearer is treated as absent, so a blank build-setting substitution can't
    /// point the SDK at nothing.
    func testEmptyStringsFallBackToDefaults() {
        let config = KeewanoConfig.fromInfoDictionary([
            KeewanoConfig.plistKeyAPIKey: "jwt-token",
            KeewanoConfig.plistKeyEndpoint: "",
            KeewanoConfig.plistKeyProxyAuthBearer: "",
        ])
        XCTAssertEqual(KeewanoConfig.defaultEndpoint, config?.endpoint)
        XCTAssertNil(config?.proxyAuthBearer)
    }

    func testDisableConnectivityTrackingDefaultsFalseAndIsRead() {
        XCTAssertFalse(KeewanoConfig(apiKey: "k").disableConnectivityTracking)
        let config = KeewanoConfig.fromInfoDictionary([
            KeewanoConfig.plistKeyAPIKey: "k",
            KeewanoConfig.plistKeyDisableConnectivityTracking: true,
        ])
        XCTAssertTrue(config?.disableConnectivityTracking ?? false)
    }

    // MARK: - normalizeEndpoint

    func testNormalizeEndpointKeepsValidHttps() {
        XCTAssertEqual(
            "https://staging.example.com/ingress",
            KeewanoConfig.normalizeEndpoint("https://staging.example.com/ingress"))
    }

    func testNormalizeEndpointTrimsTrailingSlash() {
        XCTAssertEqual(
            "https://x.example.com/in",
            KeewanoConfig.normalizeEndpoint("https://x.example.com/in/"))
    }

    /// The K-Token API key travels in a header, so a non-https endpoint would leak a credential;
    /// fall back to the (https) default instead.
    func testNormalizeEndpointRejectsNonHttps() {
        XCTAssertEqual(
            KeewanoConfig.defaultEndpoint,
            KeewanoConfig.normalizeEndpoint("http://x.example.com/in"))
    }

    /// `KNetwork` appends `/in` to this string, so a query swallows the suffix: the request would go
    /// to `…/data` with a query of `token=abc/in`. The URL stays valid, so nothing else would catch it.
    func testNormalizeEndpointRejectsAQuery() {
        for bad in [
            "https://x.example.com/data?token=abc",
            "https://x.example.com/data?",
            "https://x.example.com?a=1&b=2",
        ] {
            XCTAssertEqual(KeewanoConfig.defaultEndpoint, KeewanoConfig.normalizeEndpoint(bad), bad)
        }
    }

    /// Fragments are never sent to a server, so `…/data#section` + `/in` requests plain `…/data`.
    func testNormalizeEndpointRejectsAFragment() {
        for bad in [
            "https://x.example.com/data#section",
            "https://x.example.com/data#",
            "https://x.example.com/data?token=abc#section",
        ] {
            XCTAssertEqual(KeewanoConfig.defaultEndpoint, KeewanoConfig.normalizeEndpoint(bad), bad)
        }
    }

    /// The guard must reject only the delimiters. A percent-encoded `?` or `#` is an ordinary path
    /// character and does not split the URL, so such an endpoint stays usable.
    func testNormalizeEndpointKeepsPercentEncodedDelimiters() {
        XCTAssertEqual(
            "https://x.example.com/data%3Fnot-a-query",
            KeewanoConfig.normalizeEndpoint("https://x.example.com/data%3Fnot-a-query"))
    }

    func testNormalizeEndpointRejectsMalformed() {
        XCTAssertEqual(KeewanoConfig.defaultEndpoint, KeewanoConfig.normalizeEndpoint("not a url"))
        XCTAssertEqual(KeewanoConfig.defaultEndpoint, KeewanoConfig.normalizeEndpoint("example.com"))
    }

    /// A non-https override from the plist is normalized away to the default.
    func testPlistEndpointIsNormalized() {
        let config = KeewanoConfig.fromInfoDictionary([
            KeewanoConfig.plistKeyAPIKey: "k",
            KeewanoConfig.plistKeyEndpoint: "http://insecure.example.com/in",
        ])
        XCTAssertEqual(KeewanoConfig.defaultEndpoint, config?.endpoint)
    }

    /// Values substituted from an `.xcconfig` arrive as strings, not booleans.
    func testAcceptsStringAndNumericBooleans() {
        for truthy in ["YES", "yes", "true", "TRUE", "1"] as [Any] {
            let config = KeewanoConfig.fromInfoDictionary([
                KeewanoConfig.plistKeyAPIKey: "k",
                KeewanoConfig.plistKeyRequireUserConsent: truthy,
            ])
            XCTAssertTrue(config?.requireUserConsent ?? false, "\(truthy)")
        }
        for falsy in ["NO", "no", "false", "0", ""] as [Any] {
            let config = KeewanoConfig.fromInfoDictionary([
                KeewanoConfig.plistKeyAPIKey: "k",
                KeewanoConfig.plistKeyRequireUserConsent: falsy,
            ])
            XCTAssertFalse(config?.requireUserConsent ?? true, "\(falsy)")
        }
        let numeric = KeewanoConfig.fromInfoDictionary([
            KeewanoConfig.plistKeyAPIKey: "k",
            KeewanoConfig.plistKeyRequireUserConsent: NSNumber(value: 1),
        ])
        XCTAssertTrue(numeric?.requireUserConsent ?? false)
    }
}
