import XCTest
@testable import KeewanoSDK

// MARK: - Events reported while a reset runs

/// The facade hands out no dispatcher during a reset, but a caller that fetched it just before can
/// still be reporting into it. Such an event may be dropped, but never uploaded twice or under the
/// wrong identity.
extension KEventDispatcherIdentityTest {

    /// One thread reports numbered events without pause while the dispatcher is reset five times.
    /// Every event reported before a reset began uploads under an identity from before it, every event
    /// reported after it returned uploads under the new one, and only events reported while it ran may
    /// be missing. None uploads twice, and identities follow the order the events were reported in.
    func testEventsReportedThroughSeveralResetsAreNeitherDuplicatedNorMisattributed() throws {
        let fake = FakeTransport(result: .unreachable)
        let d = makeDispatcher(fake)
        defer { d.stop() }

        let reporter = Reporter(d)
        reporter.start()
        var installs = [oldInstall]
        var windows = [(first: Int, last: Int)]()  // event numbers that may have been in flight
        for _ in 0..<5 {
            reporter.waitUntilReported(atLeast: reporter.count + 200)
            let first = reporter.count  // events 0..<first completed before the reset began
            installs.append(try reset(d).installId)
            windows.append((first, reporter.count))  // events after this one started after it returned
        }
        reporter.waitUntilReported(atLeast: reporter.count + 200)
        let total = reporter.stop()

        d.persistNow()
        fake.result = .accepted
        // Bounded, so a build where uploads never succeed fails here instead of spinning forever.
        for _ in 0..<10_000 where d._testPendingCount() > 0 {
            guard d._testLoadAndSendOnce() else { return XCTFail("an upload cycle failed") }
        }
        XCTAssertEqual(0, d._testPendingCount(), "everything uploaded")

        var identityOf = [Int: Int]()  // event number -> index into `installs`
        for batch in fake.sent {
            let identity = try XCTUnwrap(installs.firstIndex(of: batch.installId), "an unknown install id")
            for n in eventNumbers(in: batch.bytes) {
                XCTAssertNil(identityOf[n], "event \(n) uploaded twice")
                identityOf[n] = identity
            }
        }
        var previous = 0
        for n in 0..<total {
            // The resets this event was reported entirely before, and entirely after.
            let resetsBefore = windows.filter { n < $0.first }.count
            let resetsAfter = windows.filter { n > $0.last }.count
            guard let identity = identityOf[n] else {
                XCTAssertNotEqual(
                    resetsBefore + resetsAfter, windows.count, "event \(n) was lost outside a reset")
                continue
            }
            XCTAssertGreaterThanOrEqual(identity, resetsAfter, "event \(n) carries an identity from before a reset")
            XCTAssertLessThanOrEqual(identity, windows.count - resetsBefore, "event \(n) carries a later identity")
            XCTAssertGreaterThanOrEqual(
                identity, previous, "event \(n) carries an older identity than an earlier event")
            previous = identity
        }
        XCTAssertEqual(installs.count - 1, previous, "the last events carry the last identity")
        XCTAssertEqual(Set(identityOf.values).count, installs.count, "every identity received events")
    }

    /// The numbers of the `evt-<n>;` events in a batch's bytes.
    private func eventNumbers(in bytes: [UInt8]) -> [Int] {
        let marker = Array("evt-".utf8)
        var numbers = [Int]()
        var i = 0
        while i + marker.count < bytes.count {
            guard Array(bytes[i..<i + marker.count]) == marker else {
                i += 1
                continue
            }
            var j = i + marker.count
            var n = 0
            while j < bytes.count, bytes[j] >= 0x30, bytes[j] <= 0x39 {
                n = n * 10 + Int(bytes[j] - 0x30)
                j += 1
            }
            if j < bytes.count, bytes[j] == UInt8(ascii: ";") { numbers.append(n) }
            i = j
        }
        return numbers
    }
}

/// Reports `evt-0;`, `evt-1;`, ... into a dispatcher from its own thread until stopped.
private final class Reporter: @unchecked Sendable {
    private let dispatcher: KEventDispatcher
    private let lock = NSCondition()
    private var reported = 0
    private var stopping = false
    private var finished = false

    init(_ dispatcher: KEventDispatcher) { self.dispatcher = dispatcher }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return reported
    }

    func start() {
        Thread.detachNewThread { [self] in
            var n = 0
            while true {
                lock.lock()
                if stopping {
                    finished = true
                    lock.broadcast()
                    lock.unlock()
                    return
                }
                lock.unlock()
                dispatcher.reportButtonClick("evt-\(n);")
                n += 1
                lock.lock(); reported = n; lock.broadcast(); lock.unlock()
            }
        }
    }

    func waitUntilReported(atLeast target: Int) {
        lock.lock(); defer { lock.unlock() }
        while reported < target { lock.wait() }
    }

    /// Stops the thread and returns how many events it reported.
    func stop() -> Int {
        lock.lock(); defer { lock.unlock() }
        stopping = true
        while !finished { lock.wait() }
        return reported
    }
}
