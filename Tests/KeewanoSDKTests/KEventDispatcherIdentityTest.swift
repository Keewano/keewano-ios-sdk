import XCTest
@testable import KeewanoSDK

/// `KeewanoSDK.resetIdentity` (the body of `resetState()`): the new identifiers are saved and the same
/// dispatcher carries on under the new identity. Every batch file is named with its install id, so
/// nothing on disk is renamed. Events after the call carry the new identity, while everything collected before it —
/// in memory or already on disk — still uploads under the old one. Mostly driven synchronously
/// (`startSendThread: false`, `_testLoadAndSendOnce`) so the transport sees the batches in a known order.
final class KEventDispatcherIdentityTest: XCTestCase {

    var baseDir: String!
    var workDir: String { "\(baseDir!)/batches" }
    var store: KStorage!

    let oldInstall = KGuid.fromUInt64(0xA)
    let oldSession = KGuid.fromUInt64(0xD1)
    let user = KGuid.fromUInt64(0x42)
    var oldIds: UserIdentifiers { UserIdentifiers(installId: oldInstall, userId: user) }

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        baseDir = url.path
        try FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        store = KStorage(baseDir: baseDir)
        XCTAssertTrue(store.saveIdentifiers(oldIds))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: baseDir)
    }

    func testEventsBeforeAndAfterAResetUploadUnderTheirOwnIdentity() throws {
        let fake = FakeTransport(result: .unreachable)
        let d = makeDispatcher(fake)
        defer { d.stop() }
        d.reportButtonClick("before")  // still in memory when the reset happens

        let newIds = try reset(d)
        d.reportButtonClick("after")
        d.persistNow()
        fake.result = .accepted
        XCTAssertTrue(d._testLoadAndSendOnce())

        let before = try XCTUnwrap(sent(fake, containing: "before"))
        XCTAssertEqual(oldInstall, before.installId)
        XCTAssertEqual(user, before.userId)
        XCTAssertEqual(oldSession, before.dataSessionId)

        let after = try XCTUnwrap(sent(fake, containing: "after"))
        XCTAssertEqual(newIds.installId, after.installId)
        XCTAssertNotEqual(oldInstall, after.installId)
        XCTAssertEqual(KGuid.empty, after.userId, "the reset clears the user id")
        XCTAssertNotEqual(oldSession, after.dataSessionId)
        XCTAssertEqual(newIds.installId, store.loadOrInitIdentifiers()?.installId)
    }

    /// The frame has no install id, so every batch carries it in its file name, and a reset renames
    /// nothing: the old identity's batch keeps its name and the next one is named with the new id.
    func testEveryBatchFileIsNamedWithItsInstallId() throws {
        let fake = FakeTransport(result: .unreachable)
        let d = makeDispatcher(fake)
        defer { d.stop() }
        d.reportButtonClick("queued")
        d.persistNow()
        let old = "1000_0_\(oldInstall.wireHex).kwub"
        XCTAssertEqual([old], batchNames())

        let newIds = try reset(d)
        XCTAssertEqual([old], batchNames(), "the reset renames nothing")

        d.reportButtonClick("after")
        d.persistNow()
        XCTAssertEqual(Set([old, "1000_1_\(newIds.installId.wireHex).kwub"]), Set(batchNames()))

        fake.result = .accepted
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(oldInstall, sent(fake, containing: "queued")?.installId)
        XCTAssertEqual(newIds.installId, sent(fake, containing: "after")?.installId)
    }

    /// An older SDK named batches `<end>_<num>.kwub`, without the install id. At init they are renamed
    /// to carry the current one, so they keep uploading under it after a later reset.
    func testABatchLeftByAnOlderSDKIsNamedWithTheInstallIdAtInit() throws {
        seedBatch("1000_0.kwub", payload: "legacy")
        let fake = FakeTransport(result: .unreachable)
        let d = makeDispatcher(fake)
        defer { d.stop() }
        XCTAssertEqual(["1000_0_\(oldInstall.wireHex).kwub"], batchNames())

        _ = try reset(d)
        fake.result = .accepted
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(oldInstall, sent(fake, containing: "legacy")?.installId)
    }

    /// The rename replaces a batch already at the new name (`rename(2)`, not `moveItem`), so the legacy
    /// file is never stranded under a name the loader ignores.
    func testALegacyBatchWhoseNewNameIsTakenIsStillRenamed() throws {
        let tagged = "1000_0_\(oldInstall.wireHex).kwub"
        seedBatch(tagged, payload: "twin")
        seedBatch("1000_0.kwub", payload: "legacy")
        let fake = FakeTransport(result: .accepted)
        let d = makeDispatcher(fake)
        defer { d.stop() }
        XCTAssertEqual([tagged], batchNames(), "no legacy name left behind")

        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(oldInstall, sent(fake, containing: "legacy")?.installId)
    }

    /// The tester flag is not part of the identity: it outlives a reset, like consent, so batches on
    /// both sides of it carry `K-Tester` — including a name the send thread had not written yet.
    func testTheTesterFlagOutlivesAReset() throws {
        let fake = FakeTransport(result: .unreachable)
        let d = makeDispatcher(fake)
        defer { d.stop() }
        d.setTestUserName("qa-alice")  // not on disk yet: only the send thread writes it
        d.reportButtonClick("before")

        _ = try reset(d)

        d.reportButtonClick("after")
        d.persistNow()
        fake.result = .accepted
        XCTAssertTrue(d._testLoadAndSendOnce())

        XCTAssertEqual("qa-alice", sent(fake, containing: "before")?.testUser)
        XCTAssertEqual("qa-alice", sent(fake, containing: "after")?.testUser)
    }

    /// Consent is the user's decision, not part of their identity, so a reset keeps it — and a later
    /// withdrawal still purges everything, the old identity's batches included.
    func testConsentSurvivesAResetAndADenialPurgesTheOldBatches() throws {
        let d = makeDispatcher(FakeTransport(result: .unreachable), consent: .granted)
        defer { d.stop() }
        d.reportButtonClick("queued")

        _ = try reset(d)
        XCTAssertEqual(.granted, d.consentState, "still granted after the reset")
        XCTAssertEqual(["1000_0_\(oldInstall.wireHex).kwub"], batchNames())

        d.setUserConsent(false)
        d.reportButtonClick("denied")
        d.persistNow()  // a denied collect purges the queue

        XCTAssertEqual([], batchNames())
    }

    /// A caller that fetched the dispatcher just before `resetState` hid it can report after the reset
    /// persisted. That event belongs to the old identity, so the switch drops it rather than letting it
    /// upload under the new one.
    func testAnEventReportedAfterTheResetPersistedIsDroppedNotRelabeled() throws {
        let fake = FakeTransport(result: .unreachable)
        let d = makeDispatcher(fake)
        defer { d.stop() }
        d.reportButtonClick("before")
        d.persistNow()  // what `resetIdentity` does first
        d.reportButtonClick("straggler")
        let newInstall = KGuid.newGuid()
        d.switchIdentity(installId: newInstall, dataSessionId: KGuid.newGuid())
        d.reportButtonClick("after")
        d.persistNow()

        fake.result = .accepted
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(oldInstall, sent(fake, containing: "before")?.installId)
        XCTAssertNil(sent(fake, containing: "straggler"), "never uploaded, under either identity")
        XCTAssertEqual(newInstall, sent(fake, containing: "after")?.installId)
    }

    /// If the new identifiers cannot be saved, the reset is abandoned: the identity stays as it was.
    func testAResetThatCannotSaveTheIdentifiersLeavesTheIdentityUnchanged() throws {
        let fake = FakeTransport(result: .unreachable)
        let d = makeDispatcher(fake)
        defer { d.stop() }
        d.reportButtonClick("before")
        // A folder where the ids file should be: the save fails even as root.
        let idsFile = "\(baseDir!)/Keewano_Ids"
        try FileManager.default.removeItem(atPath: idsFile)
        try FileManager.default.createDirectory(atPath: idsFile, withIntermediateDirectories: false)

        XCTAssertNil(KeewanoSDK.resetIdentity(d, store))
        d.reportButtonClick("after")
        d.persistNow()
        fake.result = .accepted
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(oldInstall, sent(fake, containing: "before")?.installId)
        XCTAssertEqual(oldInstall, sent(fake, containing: "after")?.installId)
        XCTAssertEqual(user, sent(fake, containing: "after")?.userId, "the user id is kept too")
    }

    // MARK: - Helpers

    /// Resets `d` in place on this test's folder and returns the new identifiers.
    func reset(_ d: KEventDispatcher, file: StaticString = #filePath, line: UInt = #line) throws -> UserIdentifiers {
        try XCTUnwrap(KeewanoSDK.resetIdentity(d, store), "the reset failed", file: file, line: line)
    }

    func makeDispatcher(
        _ transport: FakeTransport, consent: UserConsentState = .notRequired, ids: UserIdentifiers? = nil,
        startSendThread: Bool = false
    ) -> KEventDispatcher {
        KEventDispatcher(
            workingDirectory: workDir, endpoint: "https://example.test", appSecret: "token",
            initialConsent: consent, installId: ids?.installId ?? oldInstall, initialUserId: ids?.userId ?? user,
            dataSessionId: ids == nil ? oldSession : KGuid.newGuid(),
            now: { 1000 }, network: transport, startSendThread: startSendThread)
    }

    func seedBatch(_ name: String, payload: String) {
        let b = KBatch(installId: KGuid.empty, userId: user, dataSessionId: oldSession)
        b.batchStartTime = 900
        b.batchEndTime = 1000
        b.data.writeUInt32(900)
        b.data.writeUInt16(KEvents.BUTTON_CLICK)
        b.data.writeString(payload)
        _ = KSerializer.saveToFile(b, "\(workDir)/\(name)")
    }

    func batchNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: workDir)) ?? []).filter { $0.hasSuffix(".kwub") }
            .sorted()
    }

    func sent(_ fake: FakeTransport, containing text: String) -> FakeTransport.Sent? {
        fake.sent.first { contains($0.bytes, text) }
    }

    func contains(_ bytes: [UInt8], _ text: String) -> Bool {
        Data(bytes).range(of: Data(text.utf8)) != nil
    }
}
