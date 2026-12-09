#if os(iOS)
import SwiftUI
import UIKit

/// Calls `appeared` when UIKit brings the page it sits in on screen: its view controller's
/// `viewWillAppear`, which comes only once the page is in a navigation controller's stack.
/// SwiftUI's `onAppear` is not that: as iPhone Duo folds, SwiftUI built the open workspace's page
/// for the new stack and ran its `onAppear`, but never put the page in the stack
/// (``ShellModel/workspacesStackWrote(_:)``).
struct StackPageAppearance: UIViewControllerRepresentable {
    let appeared: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(appeared: appeared) }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.appeared = appeared
    }

    final class Controller: UIViewController {
        var appeared: () -> Void

        init(appeared: @escaping () -> Void) {
            self.appeared = appeared
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            appeared()
        }
    }
}
#endif
