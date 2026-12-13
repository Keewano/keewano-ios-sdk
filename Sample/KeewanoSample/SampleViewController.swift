import KeewanoSDK
import UIKit

/// Exercises the Keewano reporting API, one button per scenario.
///
/// Note that these buttons are *also* captured automatically as BUTTON_CLICK events — each one sets
/// an `accessibilityIdentifier` so the automatic capture reports a readable name instead of falling
/// back to `UIButton`. This view controller's appearance likewise shows up automatically as a
/// WINDOW_OPEN event.
final class SampleViewController: UIViewController {

    private let stack = UIStackView()
    private let statusLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Keewano Sample"
        view.backgroundColor = .white

        buildLayout()

        addButton("Report Purchase", id: "report_purchase") {
            KeewanoSDK.reportInAppPurchase("com.example.gems_100", priceUsdCents: 499)
            KeewanoSDK.reportInAppPurchaseItemsGranted("com.example.gems_100", items: [Item("gems", 100)])
            self.show("Purchase reported")
        }

        addButton("Report Ad Watched", id: "report_ad") {
            KeewanoSDK.reportAdOffered("level_complete", adType: .rewarded)
            KeewanoSDK.reportAdRevenue("level_complete", revenueUsdCents: 2)
            KeewanoSDK.reportAdItemsGranted("level_complete", items: [Item("coins", 50)])
            self.show("Ad reported")
        }

        addButton("Report Item Exchange", id: "report_exchange") {
            KeewanoSDK.reportItemsExchange("shop", from: [Item("coins", 100)], to: [Item("sword", 1)])
            self.show("Exchange reported")
        }

        addButton("Report Onboarding Milestone", id: "report_milestone") {
            KeewanoSDK.reportOnboardingMilestone("finished_tutorial_step_1")
            self.show("Milestone reported")
        }

        addButton("Assign A/B Group", id: "assign_ab_group") {
            KeewanoSDK.reportABTestGroupAssignment("new_shop_layout", group: "B")
            self.show("A/B group assigned")
        }

        addButton("Set User Id", id: "set_user_id") {
            KeewanoSDK.setUserId(UInt64(1_111_555_896))
            self.show("User id set")
        }

        addButton("Grant Consent", id: "grant_consent") {
            KeewanoSDK.setUserConsent(true)
            self.show("Consent granted")
        }

        addButton("Show Modal (WINDOW_OPEN)", id: "show_modal") {
            let modal = SampleModalViewController()
            modal.modalPresentationStyle = .formSheet
            self.present(modal, animated: true)
        }

        addErrorButtons()
        addIdentityButtons()
        addCustomEventButtons()
    }

    private func addErrorButtons() {
        addButton("Log Error", id: "log_error") {
            KeewanoSDK.logError("Sample manual error at \(Date().timeIntervalSince1970)")
            self.show("Error logged")
        }

        addButton("Raise ObjC Exception", id: "raise_exception") {
            // Caught by the SDK's NSSetUncaughtExceptionHandler, reported as ERROR_MSG and flushed
            // before the process dies.
            NSException(name: .genericException, reason: "Sample uncaught exception", userInfo: nil).raise()
        }

        addButton("Force Hang (block UI 10s)", id: "force_hang") {
            // Deliberately block the main thread. On a real device the OS records a hang and MetricKit
            // delivers an MXHangDiagnostic on a later launch, which the SDK reports as ERROR_MSG.
            // The simulator does not produce MetricKit payloads, so this only shows up on device.
            Thread.sleep(forTimeInterval: 10)
        }
    }

    private func addIdentityButtons() {
        addButton("Show Install Id", id: "show_install_id") {
            self.show("installId: \(KeewanoSDK.installId() ?? "not initialized")")
        }

        addButton("Reset State (anonymize)", id: "reset_state") {
            // Synchronous and writes to disk: keep it off the main thread.
            Task {
                await Task.detached { KeewanoSDK.resetState() }.value
                self.show("New installId: \(KeewanoSDK.installId() ?? "not initialized")")
            }
        }
    }

    private func addCustomEventButtons() {
        addButton("Save World Custom Event", id: "save_world") {
            KeewanoSDK.reportSaveWorld()
            self.show("Save World Custom Event")
        }

        addButton("Solve Hunger Custom Event", id: "solve_hunger") {
            KeewanoSDK.reportSolveHunger(true)
            self.show("Solve Hunger Custom Event")
        }

        addButton("Score Delta Custom Event", id: "score_delta") {
            KeewanoSDK.reportScoreDelta(-5)
            self.show("Score Delta Custom Event")
        }

        addButton("Difficulty Multiplier Custom Event", id: "difficulty_multiplier") {
            KeewanoSDK.reportDifficultyMultiplier(1.25)
            self.show("Difficulty Multiplier Custom Event")
        }
    }

    private func buildLayout() {
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        statusLabel.textColor = .darkGray
        statusLabel.font = .systemFont(ofSize: 13)

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        view.addSubview(scroll)
        view.addSubview(statusLabel)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        // `safeAreaLayoutGuide` keeps the content clear of the notch and home indicator.
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safe.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -24),
            scroll.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -12),

            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.widthAnchor),

            statusLabel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -24),
            statusLabel.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -12),
        ])
    }

    private func addButton(_ title: String, id: String, action: @escaping () -> Void) {
        let button = SampleButton(title: title, identifier: id, action: action)
        stack.addArrangedSubview(button)
    }

    private func show(_ message: String) {
        statusLabel.text = message
    }
}

/// A `UIControl` subclass keeps the action closure alive without a target/selector dance.
private final class SampleButton: UIButton {

    private let action: () -> Void

    init(title: String, identifier: String, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        setTitle(title, for: .normal)
        setTitleColor(.white, for: .normal)
        backgroundColor = .systemBlue
        layer.cornerRadius = 8
        titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        heightAnchor.constraint(equalToConstant: 44).isActive = true
        // What the SDK's automatic click capture reports for this control.
        accessibilityIdentifier = identifier
        addTarget(self, action: #selector(fire), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { action() }
}

/// A second screen, so the sample produces WINDOW_OPEN / WINDOW_CLOSE transitions.
final class SampleModalViewController: UIViewController {

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white

        let label = UILabel()
        label.text = "Dismiss me to produce a WINDOW_CLOSE event."
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)

        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])
    }
}
