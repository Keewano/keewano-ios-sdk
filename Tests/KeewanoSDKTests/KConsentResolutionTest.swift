import XCTest
@testable import KeewanoSDK

/// The consent resolution matrix run at every launch (`KeewanoSDK.resolveConsent`).
///
/// Two rules meet here and the ordering between them is the whole point: a decision the *user* made
/// is never overridden, but a change of the *app's* declared intent must still take effect. Getting
/// it wrong in the permissive direction means collecting from someone who was never asked, so each
/// cell is pinned individually.
final class KConsentResolutionTest: XCTestCase {

    private var baseDir: String!

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        baseDir = url.path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: baseDir)
    }

    private func store() -> KStorage { KStorage(baseDir: baseDir) }

    private func config(requiresConsent: Bool) -> KeewanoConfig {
        KeewanoConfig(apiKey: "key", requireUserConsent: requiresConsent)
    }

    private func resolve(requiresConsent: Bool) -> UserConsentState {
        KeewanoSDK.resolveConsent(store(), config(requiresConsent: requiresConsent))
    }

    // MARK: - First launch: nothing persisted yet

    func testFirstLaunchWithoutConsentRequirementIsNotRequired() {
        XCTAssertEqual(.notRequired, resolve(requiresConsent: false))
    }

    func testFirstLaunchWithConsentRequiredStartsPending() {
        XCTAssertEqual(.pending, resolve(requiresConsent: true))
    }

    /// The resolved value is written back, so the next launch reads a decision rather than
    /// re-deriving one.
    func testTheResolvedStateIsPersisted() {
        XCTAssertEqual(.pending, resolve(requiresConsent: true))
        XCTAssertEqual(.pending, store().loadUserConsentState())
    }

    // MARK: - The app changes its mind

    /// Shipped without consent, then turned it on: installs that were never asked must be gated,
    /// not grandfathered in.
    func testTurningConsentOnLaterGatesAnInstallThatWasNeverAsked() {
        XCTAssertEqual(.notRequired, resolve(requiresConsent: false))
        XCTAssertEqual(.pending, resolve(requiresConsent: true))
        XCTAssertEqual(.pending, store().loadUserConsentState())
    }

    /// And the reverse: an install still waiting to be asked is released when the app stops
    /// requiring consent, rather than being stuck buffering forever.
    func testTurningConsentOffLaterReleasesAnInstallThatWasNeverAsked() {
        XCTAssertEqual(.pending, resolve(requiresConsent: true))
        XCTAssertEqual(.notRequired, resolve(requiresConsent: false))
    }

    // MARK: - A real user decision outranks a config change

    func testAGrantedDecisionSurvivesAConfigChangeInEitherDirection() {
        store().saveUserConsentState(.granted)
        XCTAssertEqual(.granted, resolve(requiresConsent: false))
        XCTAssertEqual(.granted, resolve(requiresConsent: true))
    }

    /// The one that matters most: a user who declined must stay declined even if the app stops
    /// declaring that it requires consent.
    func testADeniedDecisionIsNeverRelaxedByAConfigChange() {
        store().saveUserConsentState(.denied)
        XCTAssertEqual(.denied, resolve(requiresConsent: false))
        XCTAssertEqual(.denied, resolve(requiresConsent: true))
        XCTAssertEqual(.denied, store().loadUserConsentState())
    }

    // MARK: - Corrupt state

    /// A corrupt consent file must never read as "permission granted". `fromOrdinal` falls back to
    /// `.pending`, and reconciliation then applies the app's declared intent on top — so an app that
    /// requires consent still asks, and one that doesn't still collects. The invariant is that a
    /// damaged privacy gate can never *manufacture* a grant the user never gave.
    func testACorruptConsentFileNeverReadsAsGranted() throws {
        let consentFile = (baseDir as NSString).appendingPathComponent("Keewano_UserConsent")

        for requiresConsent in [true, false] {
            try Data([0xFF, 0xFF, 0xFF, 0x7F]).write(to: URL(fileURLWithPath: consentFile))
            let resolved = KeewanoSDK.resolveConsent(store(), config(requiresConsent: requiresConsent))

            XCTAssertNotEqual(.granted, resolved, "requireUserConsent = \(requiresConsent)")
            // The app's own declaration decides the rest: gate it, or proceed as never-required.
            XCTAssertEqual(
                requiresConsent ? .pending : .notRequired, resolved,
                "requireUserConsent = \(requiresConsent)")
        }
    }
}
