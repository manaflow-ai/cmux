import CmuxDesignSystem
import CmuxDomain
import CmuxFeatureKit
import SwiftUI

/// The Chiefs bar's Mac button: a menu of the account's Macs, online first, each with its
/// presence, the one whose Chiefs show checked. Choosing another Mac focuses it
/// (`MacDirectory.focus`): the phone follows one Mac's Chiefs at a time.
///
/// The shell shows it only when the directory offers the choice and lists more than one Mac:
/// with one there is nothing to choose.
public struct ChiefsMacMenu: View {
    let macs: any MacDirectory
    let didChoose: @MainActor (Mac.ID) -> Void

    /// - Parameter didChoose: The person picked this Mac. The menu focuses it; the shell
    ///   remembers it as the team's Mac, the choice the Workspaces filter shares.
    public init(macs: any MacDirectory, didChoose: @escaping @MainActor (Mac.ID) -> Void = { _ in }) {
        self.macs = macs
        self.didChoose = didChoose
    }

    public var body: some View {
        let now = Date.now
        let listed = macs.macs
        let focused = macs.focusedMacID
        Menu {
            Section("Show Chiefs of") {
                // Online first, each group in the account's order.
                ForEach(listed.filter(\.link.isOnline) + listed.filter { !$0.link.isOnline }) { mac in
                    Toggle(isOn: chosen(mac.id, focused: focused)) {
                        Text(mac.name)
                        Text(MacPresenceWords.text(for: mac, now: now))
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
        didChoose(id)
        Task { await macs.focus(id) }
    }
}
