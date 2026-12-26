#if DEBUG && os(iOS)
import CmuxAgentBrands
import CmuxMobileSupport
import ObjectiveC
import UIKit

/// Diagnosis only (issue 89369): counts UIKit's menu calls, and a plain UIKit menu in the same window.
@MainActor enum MenuTraceRig {
    static var updates = 0, dismisses = 0, sets = 0
    static var stack = ""
    static let label = UILabel()

    static func attach() {
        guard ProcessInfo.processInfo.environment["CMUX_MOBILE_MENU_TRACE"] == "1",
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        swap(UIContextMenuInteraction.self, "updateVisibleMenuWithBlock:", #selector(UIContextMenuInteraction.trace_update(_:)))
        swap(UIContextMenuInteraction.self, "dismissMenu", #selector(UIContextMenuInteraction.trace_dismiss))
        swap(UIButton.self, "setMenu:", #selector(UIButton.trace_setMenu(_:)))
        label.frame = CGRect(x: 4, y: 110, width: 380, height: 14)
        label.font = .systemFont(ofSize: 8)
        label.textColor = .red
        label.accessibilityIdentifier = "menu.trace"
        window.addSubview(label)
        let button = UIButton(type: .system)
        button.setTitle("Native", for: .normal)
        button.accessibilityIdentifier = "menu.native"
        button.frame = CGRect(x: 150, y: 420, width: 90, height: 44)
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        button.menu = UIMenu(children: AgentBrandCatalog.agents.dropFirst().map { agent in
            UIMenu(title: agent.name, children: [UIAction(title: "\(agent.name) One") { _ in }])
        })
        window.addSubview(button)
        sets = 0
        show()
    }

    static func show() {
        label.text = "updates=\(updates) dismisses=\(dismisses) setMenu=\(sets) built=\(MenuBuildProbe.count("chat.picker"))"
        label.accessibilityLabel = label.text
        label.accessibilityValue = stack
    }

    static func note() {
        stack = Thread.callStackSymbols.dropFirst(2).prefix(14).map { $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).joined(separator: " ").prefix(110) }.joined(separator: " | ")
        show()
    }

    private static func swap(_ type: AnyClass, _ original: String, _ mine: Selector) {
        guard let a = class_getInstanceMethod(type, NSSelectorFromString(original)), let b = class_getInstanceMethod(type, mine) else {
            stack = "no \(original)"
            return
        }
        method_exchangeImplementations(a, b)
    }
}

extension UIContextMenuInteraction {
    @objc func trace_update(_ block: @escaping (UIMenu) -> UIMenu) {
        MenuTraceRig.updates += 1
        MenuTraceRig.note()
        trace_update(block)
    }

    @objc func trace_dismiss() {
        MenuTraceRig.dismisses += 1
        MenuTraceRig.note()
        trace_dismiss()
    }
}

extension UIButton {
    @objc func trace_setMenu(_ menu: UIMenu?) {
        MenuTraceRig.sets += 1
        MenuTraceRig.show()
        trace_setMenu(menu)
    }
}
#endif
