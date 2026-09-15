import XCTest
@testable import KeewanoSDK

/// Durable-state persistence tests for `KStorage` against a real temp directory.
final class KStorageTest: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A fresh, unique subdirectory (analogue of JUnit's `TemporaryFolder.newFolder()`).
    private func newFolder() -> String {
        root.appendingPathComponent(UUID().uuidString).path
    }

    func testIdentifiersAreCreatedOnceAndPersisted() throws {
        let store = KStorage(baseDir: newFolder())
        let first = try XCTUnwrap(store.loadOrInitIdentifiers())
        XCTAssertNotEqual(KGuid.empty, first.installId)
        XCTAssertEqual(KGuid.empty, first.userId)

        let second = try XCTUnwrap(store.loadOrInitIdentifiers())
        XCTAssertEqual(first.installId, second.installId)  // stable across calls
    }

    func testSavedUserIdSurvivesReloadAndKeepsInstallId() throws {
        let dir = newFolder()
        let store = KStorage(baseDir: dir)
        let ids = try XCTUnwrap(store.loadOrInitIdentifiers())
        ids.userId = KGuid.fromUInt64(99)
        store.saveIdentifiers(ids)

        let reloaded = try XCTUnwrap(KStorage(baseDir: dir).loadOrInitIdentifiers())
        XCTAssertEqual(KGuid.fromUInt64(99), reloaded.userId)
        XCTAssertEqual(ids.installId, reloaded.installId)
    }

    /// A file that exists but cannot be read as an identity must NOT be silently replaced with a fresh
    /// one: doing so permanently destroys the install's history. Here the "file" is actually a
    /// directory, so the read fails — standing in for a transient I/O error.
    func testUnreadableIdentifiersFileIsNotSilentlyReplaced() throws {
        let dir = newFolder()
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // Occupy the identifiers path with a directory, which `Data(contentsOf:)` cannot read.
        let idsPath = (dir as NSString).appendingPathComponent("Keewano_Ids")
        try FileManager.default.createDirectory(atPath: idsPath, withIntermediateDirectories: true)

        XCTAssertNil(
            KStorage(baseDir: dir).loadOrInitIdentifiers(),
            "an unreadable identifiers file must return nil, not mint a new identity")
    }

    func testConsentStatePersistsAndOverwritesAtomically() {
        let dir = newFolder()
        XCTAssertNil(KStorage(baseDir: dir).loadUserConsentState())

        KStorage(baseDir: dir).saveUserConsentState(.granted)
        XCTAssertEqual(.granted, KStorage(baseDir: dir).loadUserConsentState())

        KStorage(baseDir: dir).saveUserConsentState(.denied)
        XCTAssertEqual(.denied, KStorage(baseDir: dir).loadUserConsentState())
    }

    func testPreSdkRegistrationMarkerFlipsOnce() {
        let store = KStorage(baseDir: newFolder())
        XCTAssertFalse(store.hasPreSdkRegistrationBeenReported())
        store.markPreSdkRegistrationAsReported()
        XCTAssertTrue(store.hasPreSdkRegistrationBeenReported())
    }

    func testLastExitWatermarkPersistsA64BitValue() {
        let dir = newFolder()
        XCTAssertEqual(0, KStorage(baseDir: dir).loadLastExitTimestamp())

        let ts: Int64 = 9_000_000_000  // > Int32 range, exercises all 8 bytes
        KStorage(baseDir: dir).saveLastExitTimestamp(ts)
        XCTAssertEqual(ts, KStorage(baseDir: dir).loadLastExitTimestamp())
    }

    // MARK: - Onboarding counters

    /// The counters file is addressed by path, so it needs no `KStorage` instance — a bare temp file
    /// is the whole fixture.
    private func counterFile() -> String {
        root.appendingPathComponent("\(UUID().uuidString).counters").path
    }

    func testOnboardingCountersRoundTrip() {
        let path = counterFile()
        XCTAssertTrue(KStorage.loadOnboardingCounters(path).isEmpty)

        // A non-ASCII key checks that the plist carries the name through unmangled; milestone names
        // come from the app and are not restricted to ASCII.
        let counters: [String: Int64] = ["tutorial": 1, "first_purchase": 12, "níveau_2": 3]
        KStorage.saveOnboardingCounters(path, counters)

        XCTAssertEqual(counters, KStorage.loadOnboardingCounters(path))
    }

    /// Not a realistic milestone count — it pins that the file stores the in-memory `Int64` as-is.
    /// The previous hand-rolled format narrowed each value to 32 bits on the way to disk, so a count
    /// this large came back wrong.
    func testOnboardingCountersSurviveValuesAboveTheUInt32Range() {
        let path = counterFile()
        KStorage.saveOnboardingCounters(path, ["m": 5_000_000_000])
        XCTAssertEqual(5_000_000_000, KStorage.loadOnboardingCounters(path)["m"])
    }

    func testResavingOnboardingCountersReplacesTheWholeFile() {
        let path = counterFile()
        KStorage.saveOnboardingCounters(path, ["a": 1, "b": 2])
        KStorage.saveOnboardingCounters(path, ["a": 9])

        // Not merged with what was there before: the send thread always writes a complete snapshot.
        XCTAssertEqual(["a": 9], KStorage.loadOnboardingCounters(path))
    }

    /// A property list decodes all-or-nothing, so damage can never yield a half-populated map — the
    /// counters simply start over. The cost is a repeat milestone reported as `x` rather than `x (#2)`.
    func testCorruptOnboardingCountersReadAsEmpty() throws {
        let path = counterFile()
        KStorage.saveOnboardingCounters(path, ["tutorial": 4])
        let good = try Data(contentsOf: URL(fileURLWithPath: path))
        try good.prefix(good.count / 2).write(to: URL(fileURLWithPath: path))

        XCTAssertTrue(KStorage.loadOnboardingCounters(path).isEmpty)
    }

    /// The load converts values by hand rather than casting the whole dictionary, so it has to reject
    /// a wrong-typed value outright — silently skipping the bad key would resurrect the partially
    /// populated map the all-or-nothing rule exists to prevent.
    func testCountersWithANonNumericValueAreRejectedWholesale() throws {
        let path = counterFile()
        let bad: [String: Any] = ["tutorial": 3, "boss_fight": "not a number"]
        try PropertyListSerialization.data(fromPropertyList: bad, format: .binary, options: 0)
            .write(to: URL(fileURLWithPath: path))

        XCTAssertTrue(KStorage.loadOnboardingCounters(path).isEmpty)
    }

    /// A valid plist that simply isn't a dictionary must not be coerced into one.
    func testCountersFileHoldingTheWrongRootTypeReadsAsEmpty() throws {
        let path = counterFile()
        try PropertyListSerialization.data(fromPropertyList: ["a", "b"], format: .binary, options: 0)
            .write(to: URL(fileURLWithPath: path))

        XCTAssertTrue(KStorage.loadOnboardingCounters(path).isEmpty)
    }

    func testLoadingMissingOnboardingCountersYieldsAnEmptyMap() {
        XCTAssertTrue(KStorage.loadOnboardingCounters("/no/such/dir/onboarding.counters").isEmpty)
    }

    /// Writing is best-effort: an unwritable path is logged, not thrown, so a full or sandboxed disk
    /// cannot take the send thread down.
    func testSavingOnboardingCountersToAnUnwritablePathDoesNotThrow() {
        KStorage.saveOnboardingCounters("/no/such/dir/onboarding.counters", ["m": 1])
    }

    // MARK: - Test-user marker

    private func testUserFile() -> String {
        root.appendingPathComponent("\(UUID().uuidString).info").path
    }

    func testTestUserNameRoundTrip() {
        let path = testUserFile()
        XCTAssertNil(KStorage.loadTestUserName(path))

        KStorage.saveTestUserName(path, "qa-alice")
        XCTAssertEqual("qa-alice", KStorage.loadTestUserName(path))
    }

    /// Stored as plain text on purpose, so a QA engineer can read it straight off the device.
    func testTestUserNameIsStoredAsPlainText() throws {
        let path = testUserFile()
        KStorage.saveTestUserName(path, "qa-alice")
        XCTAssertEqual("qa-alice", try String(contentsOfFile: path, encoding: .utf8))
    }

    /// The name becomes the `K-Tester` header on every upload, so a file that is empty or whitespace
    /// must read as "not a test user" rather than as an empty header value.
    func testABlankTestUserFileReadsAsNoTestUser() throws {
        let path = testUserFile()
        for blank in ["", "   ", "\n", " \n\t "] {
            try blank.write(toFile: path, atomically: true, encoding: .utf8)
            XCTAssertNil(KStorage.loadTestUserName(path), "blank file \(blank.debugDescription)")
        }
    }

    /// The file is inspectable, which means it gets hand-edited, which means it gains trailing
    /// newlines. That must not travel into the header.
    func testSurroundingWhitespaceIsTrimmedFromTheTestUserName() throws {
        let path = testUserFile()
        try "  qa-alice\n".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual("qa-alice", KStorage.loadTestUserName(path))
    }

    func testLoadingAMissingTestUserFileReturnsNil() {
        XCTAssertNil(KStorage.loadTestUserName("/no/such/dir/test_user.info"))
    }

    func testSavingTheTestUserNameToAnUnwritablePathDoesNotThrow() {
        KStorage.saveTestUserName("/no/such/dir/test_user.info", "qa-alice")
    }
}
