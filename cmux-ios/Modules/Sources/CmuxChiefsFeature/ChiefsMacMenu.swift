import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Which Mac's Chiefs the Chiefs list shows, and the way to change it.
///
/// The phone follows one Mac's Chiefs at a time: the focused Mac's. This protocol stands in for
/// lines `MacDirectory` is waiting for (docs/team-drawer.md, "Waiting on the ports"). The shell
/// asks whether the directory it holds answers it; without an answer the Mac button is left out.
@MainActor
public protocol ChiefsMacFocus: AnyObject {
    /// The Mac whose Chiefs the list shows. Nil: none yet.
    var focusedMacID: Mac.ID? { get }
    /// Makes `id` the Mac whose Chiefs show, and remembers it for the active team. An online Mac
    /// is linked at once; an offline one is shown from what the phone kept of it.
    func focus(_ id: Mac.ID) async
}

/// The Chiefs bar's Mac button: a menu of the account's Macs, online first, each with its
/// presence, the one whose Chiefs show checked. Choosing another Mac focuses it.
///
/// The shell shows it only with more than one Mac: with one there is nothing to choose.
public struct ChiefsMacMenu: View {
    let macs: any MacDirectory
    let focus: any ChiefsMacFocus

    public init(macs: any MacDirectory, focus: any ChiefsMacFocus) {
        self.macs = macs
        self.focus = focus
    }

    public var body: some View {
        let now = Date.now
        let listed = macs.macs
        let focused = focus.focusedMacID
        Menu {
            Section("Show Chiefs of") {
                // Online first, each group in the account's order.
                ForEach(listed.filter(\.link.isOnline) + listed.filter { !$0.link.isOnline }) { mac in
                    Toggle(isOn: chosen(mac.id, focused: focused)) {
                        Text(mac.name)
                        Text(Self.presence(mac, now: now))
                        Image(systemName: "desktopcomputer")
                    }
                    .accessibilityIdentifier("home.mac.\(mac.id)")
                }
            }
        } label: {
            Label("Mac", systemImage: "desktopcomputer")
        }
        .accessibilityIdentifier("home.mac")
        .accessibilityValue(listed.first { $0.id == focused }?.name ?? "")
    }

    private func chosen(_ id: Mac.ID, focused: Mac.ID?) -> Binding<Bool> {
        Binding(get: { focused == id }, set: { if $0 { choose(id, focused: focused) } })
    }

    private func choose(_ id: Mac.ID, focused: Mac.ID?) {
        guard id != focused else { return }
        Haptics.selection()
        Task { await focus.focus(id) }
    }

    /// Whether a Mac is there: "Online", or when it was last seen. The words of the Workspaces
    /// filter's Mac rows, which this menu sits beside.
    static func presence(_ mac: Mac, now: Date) -> String {
        if mac.link.isOnline { return "Online" }
        guard let lastSeen = mac.lastSeen else { return "Offline" }
        let seconds = now.timeIntervalSince(lastSeen)
        if seconds < 60 { return "Last seen just now" }
        if seconds < 3600 { return "Last seen \(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "Last seen \(Int(seconds / 3600))h ago" }
        if seconds < 7 * 86_400 { return "Last seen \(Int(seconds / 86_400))d ago" }
        return "Last seen \(lastSeen.formatted(date: .numeric, time: .omitted))"
    }
}
