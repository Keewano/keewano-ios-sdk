#if canImport(UIKit)

import Foundation
import ObjectiveC
import UIKit

/// Automatic click tracking, by swizzling `UIApplication.sendAction(_:to:from:for:)` — the single
/// funnel every `UIControl` action passes through.
///
/// iOS hands us the sender directly, so there is no need to hit-test or walk the view hierarchy.
enum KControlTracker {

    // Written once by `install`, which `KAutoTracker` runs on the main thread, and read only from the
    // swizzled `sendAction` — also main-thread. One thread for the write and every read.
    nonisolated(unsafe) private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true

        let cls: AnyClass = UIApplication.self
        let original = #selector(UIApplication.sendAction(_:to:from:for:))
        let replacement = #selector(UIApplication.keewano_sendAction(_:to:from:for:))
        guard let originalMethod = class_getInstanceMethod(cls, original),
            let replacementMethod = class_getInstanceMethod(cls, replacement)
        else { return }
        method_exchangeImplementations(originalMethod, replacementMethod)
    }

    @MainActor static func report(sender: Any?) {
        guard let control = sender as? UIControl else { return }
        // Straight to the facade. It drops calls made before initialization with a warning, so there
        // is nothing for this layer to gate on.
        KeewanoSDK.reportButtonClick(name(of: control))
    }

    /// Uses the accessibility identifier when set, otherwise the class name.
    @MainActor private static func name(of control: UIControl) -> String {
        if let id = control.accessibilityIdentifier, !id.isEmpty { return id }
        return String(describing: type(of: control))
    }
}

private extension UIApplication {
    /// After the swizzle this selector holds the *original* implementation, so calling it here
    /// performs the real `sendAction`.
    @objc func keewano_sendAction(_ action: Selector, to target: Any?, from sender: Any?, for event: UIEvent?) -> Bool {
        KControlTracker.report(sender: sender)
        return keewano_sendAction(action, to: target, from: sender, for: event)
    }
}

#endif
