import Foundation
@testable import KeewanoSDK

/// A programmable `KTransport` for driving the dispatcher's send path without a network.
final class FakeTransport: KTransport {
    /// What every `sendBatch` call returns.
    var result: SendResult
    /// How many times `sendBatch` was invoked.
    private(set) var sendCount = 0
    /// The tester name carried by the most recent `sendBatch` — what becomes the `K-Tester` header.
    private(set) var lastTestUser: String?
    /// Whether the thread that called `sendBatch` carried the SDK's own-thread mark. `sendBatch` runs
    /// on the dispatcher's send thread, so this is how a test observes that the mark was applied.
    private(set) var sawOwnedThread: Bool?

    var lookupResult = KNetwork.CustomEventLookup(hasMapping: true, needToRegister: false)
    var registerResult = true

    init(result: SendResult) { self.result = result }

    func sendBatch(_ batch: KBatch, testUser: String?) -> SendResult {
        sendCount += 1
        lastTestUser = testUser
        sawOwnedThread = KThreadMarker.isCurrentThreadOwned
        return result
    }

    /// Forgets what has been seen so far, so a test can distinguish observations made before and after
    /// something it triggered — a send thread being torn down and restarted, for instance.
    func resetObservations() {
        sendCount = 0
        lastTestUser = nil
        sawOwnedThread = nil
    }

    func getCustomEventIds(_ ceVersion: UInt32) -> KNetwork.CustomEventLookup { lookupResult }

    func registerCustomEvents(version: UInt32, eventCount: Int, gzipData: [UInt8]) -> Bool { registerResult }
}
