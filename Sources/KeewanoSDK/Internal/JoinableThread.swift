import Foundation

/// A thread you can wait for.
///
/// Foundation's `Thread` has no join, and *subclassing* it is not portable: swift-corelibs-foundation's
/// `Thread` has overridable members the Linux toolchain refuses to load from a package in Swift 5
/// language mode ("cannot inherit from class 'Thread' … compiled with Swift 6.x"). So this holds a
/// `Thread(block:)` instead of being one; the `DispatchGroup` is the join.
/// `@unchecked Sendable`: after `init` the only stored state is the `Thread` and its `DispatchGroup`,
/// neither of which this type mutates again, and `join()` is the `DispatchGroup.wait` that exists to
/// be called from another thread. Handing one thread's handle to another is the whole point of it.
final class JoinableThread: @unchecked Sendable {
    private let joinGroup: DispatchGroup
    private let thread: Thread

    init(block: @escaping @Sendable () -> Void) {
        // The group has to exist before `self` is fully initialized so the thread body can capture it.
        let group = DispatchGroup()
        joinGroup = group
        thread = Thread {
            defer { group.leave() }
            block()
        }
    }

    var name: String? {
        get { thread.name }
        set { thread.name = newValue }
    }

    func start() {
        joinGroup.enter()
        thread.start()
    }

    func join() {
        joinGroup.wait()
    }

    /// Timed Join: blocks until the thread exits or the specified absolute timeout is reached.
    /// - Parameter timeout: The DispatchTime deadline to stop waiting (e.g., `.now() + 2.0`)
    /// - Returns: `true` if the thread exited successfully; `false` if it timed out.
    @discardableResult
    func join(timeout: DispatchTime) -> Bool {
        switch joinGroup.wait(timeout: timeout) {
        case .success: return true
        case .timedOut: return false
        }
    }
}
