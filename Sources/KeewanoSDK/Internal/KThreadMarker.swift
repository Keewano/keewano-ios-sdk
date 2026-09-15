import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Marks the threads the SDK creates and runs its own code on, so an uncaught exception raised on one
/// can be attributed to the SDK rather than to the host app.
///
/// **Why a thread mark and not the call stack.** Reading `callStackSymbols` only works while symbols
/// exist, and in a shipped app they usually do not: linked statically — the default for both SwiftPM
/// and CocoaPods — the SDK has no image of its own, so the only trace of it is the mangled module name
/// inside each symbol, and `STRIP_STYLE = all` removes every one of them at archive time. A mark set
/// on the thread itself is independent of symbols, of linkage, and of how the SDK was distributed.
///
/// **Why it is never cleared.** The threads marked here run nothing but SDK code for their whole
/// lifetime, so there is no correct moment to unset it — and nothing to get wrong. That matters: an
/// exception unwinding out of a Swift frame skips both `defer` blocks and any explicit cleanup after
/// the throw point, so a mark with an exit path would leak and stay set. Since the mark decides
/// whether a crash is reported at all, a leaked one would silently discard the host app's crashes.
///
/// **What this deliberately does not cover.** Code entered from the app's own threads — the public
/// reporting API, and the swizzled UIKit callbacks — is unmarked, so a crash there reads as the app's.
/// Marking those needs set/clear around every entry and exit, which is exactly the leak above.
enum KThreadMarker {

    /// One process-wide TLS key. No destructor is registered: the stored value is a sentinel pointer,
    /// not an allocation, so there is nothing to free when a thread exits.
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()

    /// Marks the calling thread as one the SDK owns, for the rest of that thread's life.
    ///
    /// The sentinel is built here rather than held in a `static let` because `UnsafeRawPointer` is not
    /// `Sendable`; any non-null value would do, since only its presence is ever read.
    static func markCurrentThreadAsOwned() {
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: 1))
    }

    /// True when the calling thread is one the SDK created. Read from the uncaught-exception handler,
    /// which runs on the thread that raised.
    static var isCurrentThreadOwned: Bool {
        pthread_getspecific(key) != nil
    }
}
