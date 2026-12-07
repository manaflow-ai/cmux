// DEBUG builds only: a page that opens while a finger is held on the root tab bar.
#if os(iOS) && DEBUG
import AVFoundation
import CmuxMobileModel
import UIKit

/// TabBarPressHideUITests' rig. `CMUX_MOBILE_DEBUG_TABBAR_PRESS=MODE`:
/// - `open`: 0.15 s into a press held on the root tab bar, with the Workspaces list on screen, the
///   app opens a workspace page as a row tap does (`workspacesPath`), so the shell hides the bar
///   (its stack is pushed on), as a link, a notification or the launch restore can while a finger
///   is down on the bar.
/// - `openprompt`: `open`, then 0.35 s in the system's camera prompt comes up over the press.
/// - `openaway`: `open`, then 0.35 s in the app sends the person to the Settings app (as a call,
///   Control Center or the app switcher would take the screen), which cancels the touch.
///
/// A tap shorter than 0.15 s sets off nothing. `CMUX_MOBILE_MOCK_NO_ATTENTION=1` (mock data): no
/// row needs you, so the Workspaces tab has no badge.
@MainActor
enum TabBarPressRig {
    enum Mode: String { case open, openprompt, openaway }

    static func attach(_ shell: ShellModel) {
        let environment = ProcessInfo.processInfo.environment
        if environment["CMUX_MOBILE_MOCK_NO_ATTENTION"] == "1" { quiet(shell.store) }
        guard let raw = environment["CMUX_MOBILE_DEBUG_TABBAR_PRESS"], let mode = Mode(rawValue: raw) else { return }
        Task { @MainActor [weak shell] in
            for _ in 0..<200 {
                guard let shell else { return }
                let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .flatMap(\.windows).first { $0.isKeyWindow }
                if let window {
                    window.addGestureRecognizer(Watcher(mode: mode, shell: shell))
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// No row needs you (again once the mock rows land, in case they come after the shell).
    private static func quiet(_ store: AppStore) {
        Task { @MainActor [weak store] in
            for delay in [0, 500, 1500, 3000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let store else { return }
                for macID in Set(store.workspaces.map(\.macID)) {
                    let rows = store.workspaces.filter { $0.macID == macID && $0.needsAttention }.map { row -> Workspace in
                        var row = row
                        row.needsAttention = false
                        return row
                    }
                    store.updateWorkspaces(macID: macID, rows: rows)
                }
            }
        }
    }

    /// Sees the window's touches without taking any; acts on one that starts on the tab bar.
    private final class Watcher: UIGestureRecognizer {
        let mode: Mode
        weak var shell: ShellModel?
        private var down = false

        init(mode: Mode, shell: ShellModel) {
            self.mode = mode
            self.shell = shell
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard !down, let shell, shell.tab == .workspaces, shell.workspacesPath.isEmpty,
                  let window = view as? UIWindow, let bar = Self.tabBar(in: window), !bar.isHidden,
                  let touch = touches.first, bar.bounds.contains(touch.location(in: bar)) else { return }
            down = true
            after(0.15) { [weak self] in
                guard let self, self.down, let shell = self.shell,
                      let row = shell.store.workspaces.first(where: { $0.id == "ws-cmux" }) ?? shell.store.workspaces.first
                else { return }
                print("CMUX_TABBAR_PRESS open \(row.id) under the press")
                shell.workspacesPath.append(row)
            }
            guard mode != .open else { return }
            after(0.35) { [weak self] in
                guard let self, self.down else { return }
                if self.mode == .openprompt {
                    print("CMUX_TABBAR_PRESS camera prompt under the press")
                    AVCaptureDevice.requestAccess(for: .video) { _ in }
                } else if let settings = URL(string: UIApplication.openSettingsURLString) {
                    print("CMUX_TABBAR_PRESS the Settings app under the press")
                    UIApplication.shared.open(settings)
                }
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { end() }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { end() }

        private func end() {
            down = false
            state = .failed
        }

        override func reset() {
            super.reset()
            down = false
        }

        private func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                body()
            }
        }

        private static func tabBar(in window: UIWindow) -> UITabBar? {
            var queue: [UIViewController] = window.rootViewController.map { [$0] } ?? []
            while !queue.isEmpty {
                let controller = queue.removeFirst()
                if let tabs = controller as? UITabBarController { return tabs.isTabBarHidden ? nil : tabs.tabBar }
                queue += controller.children
            }
            return nil
        }
    }
}
#endif
