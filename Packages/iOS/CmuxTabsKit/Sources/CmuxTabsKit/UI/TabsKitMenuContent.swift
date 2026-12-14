#if os(iOS)
import SwiftUI

/// `groups` as the rows of a system menu (SwiftUI `Menu`, a `UIMenu` underneath): each group a
/// section with a separator between, a row with `children` a submenu, a destructive row red, a
/// disabled row dimmed. A system menu is anchored to its button, sized to its rows, and kept clear
/// of the bars around it by the system, which the kit's glass `PageMenu` panel was not.
public struct TabsKitMenuContent: View {
    public var groups: [[TabsKitMenuItem]]

    public init(groups: [[TabsKitMenuItem]]) {
        self.groups = groups
    }

    public var body: some View {
        ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
            Section {
                ForEach(group) { item in Self.row(item) }
            }
        }
    }

    @ViewBuilder static func row(_ item: TabsKitMenuItem) -> some View {
        if item.children.isEmpty {
            Button(role: item.isDestructive ? .destructive : nil) {
                item.action()
            } label: {
                Label(item.title, systemImage: item.systemImage)
            }
            .disabled(!item.isEnabled)
            .accessibilityIdentifier("tabs.pageMenu.\(item.id)")
        } else {
            Menu {
                TabsKitMenuContent(groups: item.children)
            } label: {
                Label(item.title, systemImage: item.systemImage)
            }
            .accessibilityIdentifier("tabs.pageMenu.\(item.id)")
        }
    }
}
#endif
