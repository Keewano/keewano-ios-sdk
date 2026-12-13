import Foundation
@testable import KeewanoSDK

/// A programmable `KTransport` for driving the dispatcher's send path without a network.
final class FakeTransport: KTransport {
    /// What every `sendBatch` call returns.
    var result: SendResult
    /// Answers used, in order, before falling back to `result`.
    var script: [SendResult] = []
    /// How many times `sendBatch` was invoked.
    private(set) var sendCount = 0
    /// The tester name carried by the most recent `sendBatch` — what becomes the `K-Tester` header.
    private(set) var lastTestUser: String?
    /// Whether the thread that called `sendBatch` carried the SDK's own-thread mark. `sendBatch` runs
    /// on the dispatcher's send thread, so this is how a test observes that the mark was applied.
    private(set) var sawOwnedThread: Bool?

    /// What one `sendBatch` call would have put on the wire: the `K-InstallId`, `K-Uid`, `K-DS` and
    /// `K-Tester` header values, and the event bytes.
    struct Sent {
        let installId: KGuid
        let userId: KGuid
        let dataSessionId: KGuid
        let testUser: String?
        let bytes: [UInt8]
    }
    /// Every `sendBatch` call, accepted or not, in order.
    private(set) var sent = [Sent]()

    var lookupResult = KNetwork.CustomEventLookup(hasMapping: true, needToRegister: false)
    var registerResult = SendResult.accepted
    /// How many times `getCustomEventIds` and `registerCustomEvents` were invoked.
    private(set) var lookupCount = 0
    private(set) var registerCount = 0

    init(result: SendResult) { self.result = result }

    func sendBatch(_ batch: KBatch, testUser: String?) -> SendResult {
        sendCount += 1
        lastTestUser = testUser
        sawOwnedThread = KThreadMarker.isCurrentThreadOwned
        sent.append(
            Sent(
                installId: batch.installId, userId: batch.userId, dataSessionId: batch.dataSessionId,
                testUser: testUser, bytes: batch.data.toByteArray()))
        return script.isEmpty ? result : script.removeFirst()
    }

    /// Forgets what has been seen so far, so a test can distinguish observations made before and after
    /// something it triggered — a send thread being torn down and restarted, for instance.
    func resetObservations() {
        sendCount = 0
        lastTestUser = nil
        sawOwnedThread = nil
        sent.removeAll()
    }

    func getCustomEventIds(_ ceVersion: UInt32) -> KNetwork.CustomEventLookup {
        lookupCount += 1
        return lookupResult
    }

    func registerCustomEvents(version: UInt32, eventCount: Int, gzipData: [UInt8]) -> SendResult {
        registerCount += 1
        return registerResult
    }
}
