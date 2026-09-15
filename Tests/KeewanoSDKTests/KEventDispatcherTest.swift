import XCTest
@testable import KeewanoSDK

/// Tests the event-encoding path of `KEventDispatcher`, pinning the on-the-wire byte layout of
/// representative events — part of the backend contract.
///
/// The background send thread is harmless here: with `.notRequired` consent and only tiny events
/// (well under the 1 KB send threshold) nothing is swapped/persisted, so `_testSnapshotInBatch`
/// observes exactly what the app thread wrote.
final class KEventDispatcherTest: XCTestCase {

    private var workDir: String!
    private var dispatcher: KEventDispatcher!

    private let ts: Int64 = 0x1122_3344  // fixed frame timestamp -> known LE bytes 44 33 22 11

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        workDir = url.path
        dispatcher = KEventDispatcher(
            workingDirectory: workDir,
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: .notRequired,
            installId: KGuid.newGuid(),
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.newGuid(),
            // The frame timestamp is read at event-write time, so pin the clock to make the
            // byte assertions below deterministic.
            now: { [ts] in ts }
        )
    }

    override func tearDownWithError() throws {
        dispatcher.stop()
        try? FileManager.default.removeItem(atPath: workDir)
    }

    /// Little-endian uint32 of the fixed timestamp, the prefix of every event.
    private var tsLE: [UInt8] { [0x44, 0x33, 0x22, 0x11] }

    /// uint16 little-endian.
    private func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }

    func testButtonClickEncoding() {
        dispatcher.reportButtonClick("AB")
        let (bytes, start) = dispatcher._testSnapshotInBatch()

        // timestamp | eventId(BUTTON_CLICK=20) | string("AB": len 0x02, 'A','B')
        var expected = tsLE
        expected += u16(KEvents.BUTTON_CLICK)
        expected += [0x02, 0x41, 0x42]
        XCTAssertEqual(expected, bytes)
        XCTAssertEqual(UInt32(truncatingIfNeeded: ts), start)  // batchStartTime stamped on first event
    }

    func testBoolEventEncoding() {
        // A raw bool event uses the 2/1 encoding.
        dispatcher.addEventBool(KEvents.GENUINITY_CHECK, true)
        let (bytes, _) = dispatcher._testSnapshotInBatch()
        var expected = tsLE
        expected += u16(KEvents.GENUINITY_CHECK)
        expected += [0x02]  // true
        XCTAssertEqual(expected, bytes)
    }

    func testInAppPurchaseUsdEncodingIsThreeSubEvents() {
        dispatcher.reportInAppPurchase("prod", priceUsdCents: 250)
        let (bytes, _) = dispatcher._testSnapshotInBatch()

        var expected = [UInt8]()
        // PURCHASE_TIMESTAMP + uint32 timestamp
        expected += tsLE + u16(KEvents.PURCHASE_TIMESTAMP) + tsLE
        // PURCHASE_PRODUCT_ID + string("prod")
        expected += tsLE + u16(KEvents.PURCHASE_PRODUCT_ID) + [0x04, 0x70, 0x72, 0x6F, 0x64]
        // PURCHASE_PRODUCT_PRICE_USD_CENTS + uint32(250 = 0xFA)
        expected += tsLE + u16(KEvents.PURCHASE_PRODUCT_PRICE_USD_CENTS) + [0xFA, 0x00, 0x00, 0x00]
        XCTAssertEqual(expected, bytes)
    }

    func testItemsExchangeEncoding() {
        dispatcher.reportItemExchange("shop", from: [Item("gold", 5)], to: [Item("gem", 1)])
        let (bytes, _) = dispatcher._testSnapshotInBatch()

        var expected = tsLE + u16(KEvents.ITEMS_EXCHANGE)
        expected += [0x04, 0x73, 0x68, 0x6F, 0x70]  // "shop"
        // from: int32 count=1 | string "gold" | uint32 5
        expected += [0x01, 0x00, 0x00, 0x00]
        expected += [0x04, 0x67, 0x6F, 0x6C, 0x64] + [0x05, 0x00, 0x00, 0x00]
        // to: int32 count=1 | string "gem" | uint32 1
        expected += [0x01, 0x00, 0x00, 0x00]
        expected += [0x03, 0x67, 0x65, 0x6D] + [0x01, 0x00, 0x00, 0x00]
        XCTAssertEqual(expected, bytes)
    }

    /// Two little-endian uint16s, x then y — the payload shape `SCREEN_RESOLUTION` and the
    /// custom-event pair reporter both use.
    func testUShortPairEncodingIsTwoLittleEndianUInt16sInOrder() {
        dispatcher.addEventUShortPair(KEvents.SCREEN_RESOLUTION, 800, 1600)
        let (bytes, _) = dispatcher._testSnapshotInBatch()

        var expected = tsLE + u16(KEvents.SCREEN_RESOLUTION)
        expected += [0x20, 0x03]  // 800
        expected += [0x40, 0x06]  // 1600
        XCTAssertEqual(expected, bytes)
    }

    /// The full uint16 range round-trips, including both ends.
    func testUShortPairCarriesTheFullUInt16Range() {
        dispatcher.addEventUShortPair(UInt16(KEvents.CUSTOM_EVENT_ID_MIN), 0, 65_535)
        let (bytes, _) = dispatcher._testSnapshotInBatch()

        var expected = tsLE + u16(KEvents.CUSTOM_EVENT_ID_MIN)
        expected += [0x00, 0x00]  // 0
        expected += [0xFF, 0xFF]  // 65535
        XCTAssertEqual(expected, bytes)
    }

    /// Custom events are numbered from the first legal id upwards without gaps, so a generated set
    /// starts at `CUSTOM_EVENT_ID_MIN` (2500). This pins the encoding of the three payload shapes
    /// codegen emits, using the same ids as the worked example in `docs-internal/custom-events.md`.
    func testCustomEventEncodingFromFirstLegalId() {
        let first = Int(KEvents.CUSTOM_EVENT_ID_MIN)
        XCTAssertEqual(2500, first)

        dispatcher.addEvent(UInt16(first), "orc")  // 2500 — string
        dispatcher.addEventUInt(UInt16(first + 1), 7)  // 2501 — uint32
        dispatcher.addEventBool(UInt16(first + 2), true)  // 2502 — bool

        let (bytes, _) = dispatcher._testSnapshotInBatch()

        var expected = tsLE + u16(2500) + [0x03] + Array("orc".utf8)
        expected += tsLE + u16(2501) + [0x07, 0x00, 0x00, 0x00]
        expected += tsLE + u16(2502) + [0x02]  // bool true is encoded as 2
        XCTAssertEqual(expected, bytes)
    }

    /// The counter is updated in memory synchronously but written to disk by the send thread. This
    /// checks both halves: the file appears once the loop runs, and a *fresh* dispatcher on the same
    /// directory reads it back — so the repeat is numbered `(#2)` across "launches".
    func testOnboardingCounterIsPersistedByDeferredWrite() throws {
        let dir = workDir + "/onboarding"
        let counterFile = (dir as NSString).appendingPathComponent("onboarding.counters")
        let fake = FakeTransport(result: .unreachable)

        do {
            let d = KEventDispatcher(
                workingDirectory: dir,
                endpoint: "https://example.test",
                appSecret: "token",
                initialConsent: .notRequired,
                installId: KGuid.newGuid(),
                initialUserId: KGuid.empty,
                dataSessionId: KGuid.newGuid(), now: { [ts] in ts },
                network: fake,
                startSendThread: false,
                flushIntervalMs: 100
            )
            defer { d.stop() }
            d.reportOnboardingMilestone("tutorial")  // updates the counter in memory, marks it dirty
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: counterFile),
                "the write is deferred: nothing on disk before the send thread runs")
            d._testStartSendThread()

            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline && !FileManager.default.fileExists(atPath: counterFile) { usleep(20_000) }
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: counterFile),
                "the send thread should persist the counter via flushDeferredWrites")
        }

        // A fresh dispatcher on the same directory must read the persisted count, so the repeat is (#2).
        let d2 = KEventDispatcher(
            workingDirectory: dir,
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: .notRequired,
            installId: KGuid.newGuid(),
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.newGuid(), now: { [ts] in ts },
            network: fake,
            startSendThread: false
        )
        defer { d2.stop() }
        d2.reportOnboardingMilestone("tutorial")
        let (bytes, _) = d2._testSnapshotInBatch()

        let repeated = Array("tutorial (#2)".utf8)
        let expected = tsLE + u16(KEvents.ONBOARDING_MILESTONE) + [UInt8(repeated.count)] + repeated
        XCTAssertEqual(expected, bytes)
    }

    /// `markAsTestUser` has to stick across launches — a QA device marked once must keep its data out
    /// of production. Like the onboarding counters the write is deferred to the send thread, so this
    /// checks the whole path: deferred write, re-read at init, then out as the `K-Tester` value.
    func testTheTestUserNameSurvivesARestartAndReachesTheTransport() throws {
        let dir = workDir + "/testuser"
        let markerFile = (dir as NSString).appendingPathComponent("test_user.info")
        let fake = FakeTransport(result: .unreachable)

        do {
            let d = KEventDispatcher(
                workingDirectory: dir,
                endpoint: "https://example.test",
                appSecret: "token",
                initialConsent: .notRequired,
                installId: KGuid.newGuid(),
                initialUserId: KGuid.empty,
                dataSessionId: KGuid.newGuid(), now: { [ts] in ts },
                network: fake,
                startSendThread: false,
                flushIntervalMs: 100
            )
            defer { d.stop() }
            d.setTestUserName("qa-alice")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: markerFile),
                "the write is deferred: nothing on disk before the send thread runs")
            d._testStartSendThread()

            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline && !FileManager.default.fileExists(atPath: markerFile) { usleep(20_000) }
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: markerFile),
                "the send thread should persist the marker via flushDeferredWrites")
        }

        let d2 = KEventDispatcher(
            workingDirectory: dir,
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: .notRequired,
            installId: KGuid.newGuid(),
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.newGuid(), now: { [ts] in ts },
            network: fake,
            startSendThread: false
        )
        defer { d2.stop() }
        d2.reportButtonClick("buy")
        d2.persistNow()
        fake.result = .accepted
        d2._testLoadAndSendOnce()

        XCTAssertEqual("qa-alice", fake.lastTestUser)
    }

    /// The A/B group reaches the wire as one raw byte — the code point, not the UTF-8 encoding.
    ///
    /// `é` is the case that distinguishes them: one byte `0xE9` here, versus `0xC3 0xA9` had the
    /// character been UTF-8 encoded. Two bytes where the backend reads one would shift every
    /// following event in the batch, so this pins the encoding rather than just the value.
    func testABTestGroupIsWrittenAsASingleRawByte() {
        // 0xFF is the boundary the guard turns on, so it is worth writing as well as reading. Reported
        // into one batch, which also checks the records pack back to back with nothing between them.
        let cases: [(Character, UInt8)] = [("A", 0x41), ("\u{00E9}", 0xE9), ("\u{00FF}", 0xFF)]
        let name = Array("layout".utf8)
        var expected = [UInt8]()
        for (group, byte) in cases {
            dispatcher.assignToABTestGroup("layout", group)
            expected += tsLE + u16(KEvents.AB_TEST_ASSIGNMENT) + [UInt8(name.count)] + name + [byte]
        }

        XCTAssertEqual(expected, dispatcher._testSnapshotInBatch().bytes)
    }

    /// The dispatcher's own backstop: a group that cannot fit in a byte writes nothing at all, rather
    /// than a truncated byte that would report a different group.
    func testADispatcherLevelOversizedGroupWritesNothing() {
        dispatcher.assignToABTestGroup("layout", "👍")
        XCTAssertEqual([], dispatcher._testSnapshotInBatch().bytes)
    }

    func testOnboardingMilestoneDeduplicatesWithOccurrenceSuffix() {
        dispatcher.reportOnboardingMilestone("tutorial")
        dispatcher.reportOnboardingMilestone("tutorial")
        let (bytes, _) = dispatcher._testSnapshotInBatch()

        // First: "tutorial"; second: "tutorial (#2)". Each prefixed by ts + ONBOARDING_MILESTONE.
        let first = Array("tutorial".utf8)
        let second = Array("tutorial (#2)".utf8)
        var expected = tsLE + u16(KEvents.ONBOARDING_MILESTONE) + [UInt8(first.count)] + first
        expected += tsLE + u16(KEvents.ONBOARDING_MILESTONE) + [UInt8(second.count)] + second
        XCTAssertEqual(expected, bytes)
    }

    /// The platform layer holds an OS background assertion while the final flush runs, and needs to
    /// know when it is done so it can release early instead of burning the whole allowance. That
    /// signal is `waitForBackgroundFlush`: it must return promptly once the events are on disk.
    func testBackgroundFlushIsObservableAndPrompt() throws {
        // Deliberately no delay: backgrounding immediately after start-up must still flush, which is
        // the case that regressed when the loop's exit check sat at the top.
        dispatcher.reportButtonClick("goodbye")

        let start = DispatchTime.now()
        XCTAssertTrue(dispatcher.onAppBackground(), "buffered in-memory data should ask for more time")
        XCTAssertTrue(dispatcher.waitForBackgroundFlush(timeout: .now() + 5), "flush should complete")
        let elapsedMs = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000

        // The point of joining the send thread: it returns when the work is actually finished, not
        // after a fixed budget. Generous bound — it should be milliseconds.
        XCTAssertLessThan(elapsedMs, 2_000, "waited \(elapsedMs)ms; should return as soon as the thread exits")

        let batches = try FileManager.default.contentsOfDirectory(atPath: workDir).filter { $0.hasSuffix(".kwub") }
        XCTAssertFalse(batches.isEmpty, "the buffered event should have reached disk")
    }

    /// With nothing buffered there is no work to protect, so the platform layer must not ask the OS
    /// for extra background time at all.
    func testBackgroundWithNothingBufferedDoesNotRequestMoreTime() {
        XCTAssertFalse(dispatcher.onAppBackground(), "no in-memory data means no assertion is needed")
    }

    /// Events below the 1 KB send threshold must reach disk on their own, within the flush interval —
    /// otherwise a grace-period-less kill (Swift trap, OOM/watchdog SIGKILL) would lose them, launch
    /// metadata included. Uses a tiny interval and an unreachable transport (so the flushed batch is
    /// not deleted after an upload attempt), and buffers the event before starting the loop so the
    /// assertion doesn't race the thread's first idle wait.
    func testSmallEventsAreFlushedPeriodically() throws {
        let dir = workDir + "/periodic"
        let fake = FakeTransport(result: .unreachable)
        let d = KEventDispatcher(
            workingDirectory: dir,
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: .notRequired,
            installId: KGuid.newGuid(),
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.newGuid(), now: { [ts] in ts },
            network: fake,
            startSendThread: false,
            flushIntervalMs: 100
        )
        defer { d.stop() }

        d.reportButtonClick("hi")  // small: well under SEND_THRESHOLD, so it never signals a send
        d._testStartSendThread()

        let deadline = Date().addingTimeInterval(3)
        var found = false
        while Date() < deadline {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
            if names.contains(where: { $0.hasSuffix(".kwub") }) { found = true; break }
            usleep(20_000)  // 20 ms
        }
        XCTAssertTrue(found, "a sub-threshold event should be flushed to disk within the flush interval")
    }

    func testConsentGrantThenWithdrawFromAnyState() {
        let d = KEventDispatcher(
            workingDirectory: workDir + "/consent",
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: .pending,
            installId: KGuid.empty,
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.empty, now: { [ts] in ts }
        )
        defer { d.stop() }
        XCTAssertEqual(.granted, d.setUserConsent(true))
        // Withdrawal is honoured from *any* state, including Granted (GDPR Art. 7(3)).
        XCTAssertEqual(.denied, d.setUserConsent(false))
    }

    /// `.notRequired` is the app declaring consent isn't needed; an explicit grant leaves it there
    /// rather than promoting to `.granted`.
    func testConsentGrantIsNoOpWhenNotRequired() {
        XCTAssertEqual(.notRequired, dispatcher.setUserConsent(true))
    }
}
