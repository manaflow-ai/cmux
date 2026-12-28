public import AppKit
public import CmuxNextDesign
public import CmuxNextPageContract
import Foundation

nonisolated extension PageConfirmation {
    /// The sheet's title.
    public var title: String {
        switch kind {
        case .install: String(format: PageStrings.installTitle, name)
        case .uninstall: String(format: PageStrings.uninstallTitle, name)
        case .update: String(format: PageStrings.updateTitle, name)
        case .grant: String(format: PageStrings.grantTitle, name, scopes.map(\.scope).joined(separator: ", "))
        case .delete: String(format: PageStrings.deleteTitle, name)
        case .custom: name
        }
    }

    /// The confirm button.
    public var confirmTitle: String {
        switch kind {
        case .install: PageStrings.install
        case .uninstall: PageStrings.remove
        case .update: PageStrings.update
        case .grant: PageStrings.allow
        case .delete: PageStrings.delete
        case .custom: PageStrings.continueTitle
        }
    }

    /// Whether the confirm button is destructive.
    public var isDestructive: Bool { kind == .uninstall || kind == .delete }

    /// The body lines: the detail, the scopes (riskiest first, with their class), the web origins.
    public var lines: [String] {
        var lines: [String] = []
        if let detail { lines.append(detail) }
        if let deployTarget { lines.append(String(format: PageStrings.deploysTo, deployTarget)) }
        let order = ["restricted": 0, "sensitive": 1, "standard": 2]
        let sorted = scopes.sorted { (order[$0.risk] ?? 3, $0.scope) < (order[$1.risk] ?? 3, $1.scope) }
        if !sorted.isEmpty, kind != .grant {
            lines.append(PageStrings.asksFor)
            for scope in sorted { lines.append("• \(scope.scope) (\(PageStrings.risk(scope.risk))): \(scope.reason)") }
        } else if kind == .grant {
            for scope in sorted { lines.append("\(PageStrings.risk(scope.risk)): \(scope.reason)") }
        }
        if let webURL {
            lines.append(PageStrings.opensWeb)
            for url in [webURL] + webOrigins { lines.append("• \(url)") }
        }
        return lines
    }
}

/// Shows a confirmation and answers whether the person approved it.
@MainActor
public protocol PageConfirmationPresenter: AnyObject {
    func confirm(_ confirmation: PageConfirmation, anchor: NSView?) async -> Bool
}

/// The cmux dialog for a page op (`CmuxDialogCenter`, drawn natively above every page, so page
/// script cannot answer it): on the page's window, app-wide when the page has none. A removal's
/// confirm button is destructive and Return presses nothing; otherwise Return confirms.
@MainActor
public final class DialogPageConfirmationPresenter: PageConfirmationPresenter {
    private let center: CmuxDialogCenter

    public init(center: CmuxDialogCenter = .shared) {
        self.center = center
    }

    public static func spec(_ confirmation: PageConfirmation) -> CmuxDialogSpec {
        let confirm = CmuxDialogButton(id: "confirm", title: confirmation.confirmTitle,
                                       role: confirmation.isDestructive ? .destructive : .default)
        return CmuxDialogSpec(title: confirmation.title, lines: confirmation.lines,
                              buttons: [.cancel(PageStrings.cancel), confirm], identifier: "cmux.dialog.pageConfirmation")
    }

    public func confirm(_ confirmation: PageConfirmation, anchor: NSView?) async -> Bool {
        let scope: CmuxDialogScope = anchor?.window.map { .window($0) } ?? .app
        return await center.present(Self.spec(confirmation), in: scope).button == "confirm"
    }
}

public nonisolated extension PageConfirmation {
    /// The sheet for a confirmed namespace op (``PageDescriptor/confirmedOps``) run through
    /// `cmux.app.action.run {action: <op>, args}`. `name` is the subject the args name (the machine's
    /// display name or id); ops without a subject ask about the action itself.
    static func forOp(_ op: String, kind: Kind, args: [String: String]) -> PageConfirmation {
        let name = args["displayName"] ?? args["name"] ?? args["machine"] ?? args["snapshot"] ?? args["publication"]
            ?? args["firewall"] ?? args["id"] ?? op
        switch op {
        case "cmux.cloud.publication.create": return PageConfirmation(kind: .custom, name: String(format: PageStrings.cloudPublish, name))
        case "cmux.cloud.firewall.create": return PageConfirmation(kind: .custom, name: String(format: PageStrings.cloudFirewall, name))
        case "cmux.cloud.billing.open": return PageConfirmation(kind: .custom, name: PageStrings.cloudBilling)
        case "cmux.cloud.auth.sign_in": return PageConfirmation(kind: .custom, name: PageStrings.cloudSignIn)
        case "cmux.cloud.auth.sign_out": return PageConfirmation(kind: .custom, name: PageStrings.cloudSignOut)
        case "cmux.cloud.machine.connect":
            let displayName = args["displayName"].map { value in
                value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? PageStrings.cloudMachine : value
            } ?? PageStrings.cloudMachine
            return PageConfirmation(kind: .custom, name: String(format: PageStrings.cloudConnect, displayName),
                                    detail: PageStrings.cloudConnectDetail)
        default: return PageConfirmation(kind: kind, name: name)
        }
    }
}
