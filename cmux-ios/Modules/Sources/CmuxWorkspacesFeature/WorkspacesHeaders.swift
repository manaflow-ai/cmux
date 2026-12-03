import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// What a section head of the Workspaces list does when touched. The list hosts a head outside
/// the screen's environment, so it takes its actions as values.
struct WorkspacesHeadActions {
    var toggleGroup: @MainActor (WorkspaceGroup, Mac.ID, _ open: Bool) -> Void
    var toggleFold: @MainActor (WorkspacesFold) -> Void
    /// Connect, or Retry, on the line of a Mac that is not connected.
    var reach: @MainActor (WorkspacesFold) -> Void
    /// The group's menu, or nil when the Mac takes no group edits from this phone.
    var groupMenu: @MainActor (WorkspaceGroup, Mac.ID, _ isOpen: Bool) -> WorkspaceGroupMenu?
}

/// A section's head: its title, then the group, folder or Mac line the section is under.
struct WorkspacesHeadView: View {
    let head: WorkspacesHead
    let actions: WorkspacesHeadActions

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let column = ListColumn.plain(typeSize)
        VStack(alignment: .leading, spacing: 0) {
            if let title = head.title {
                Text(title)
                    .font(Typeface.sectionHeader)
                    .foregroundStyle(Palette.label2)
                    .padding(.leading, column.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(ListRowMetrics.headerInsets)
                    .accessibilityAddTraits(.isHeader)
            }
            switch head.kind {
            case .title:
                EmptyView()
            case .group(let group, let macID, let isOpen):
                WorkspaceGroupHeader(group: group, isOpen: isOpen, column: column) {
                    actions.toggleGroup(group, macID, !isOpen)
                }
                .contextMenu { actions.groupMenu(group, macID, isOpen) }
                .padding(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 20))
            case .folder(let folder, let count):
                WorkspaceFolderHeader(folder: folder, count: count, column: column)
                    .padding(EdgeInsets(top: 10, leading: 0, bottom: 2, trailing: 20))
            case .fold(let fold):
                WorkspacesFoldLine(fold: fold, column: column, toggle: { actions.toggleFold(fold) }, reach: { actions.reach(fold) })
                    .padding(EdgeInsets(top: 10, leading: 0, bottom: 4, trailing: 20))
            }
        }
        .padding(.top, head.hasGapAbove ? WorkspacesPlan.areaSpacing : 0)
    }
}

/// A sidebar group's line: a chevron in the gutter, the name, its color, and the count while collapsed.
struct WorkspaceGroupHeader: View {
    let group: WorkspaceGroup
    let isOpen: Bool
    let column: ListColumn
    let toggle: @MainActor () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 0) {
                Image(systemName: "chevron.right")
                    .font(Typeface.sectionHeader)
                    .foregroundStyle(Palette.label2)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: column.text)
                    .accessibilityHidden(true)
                Text(group.name)
                    .font(Typeface.sectionHeader)
                    .foregroundStyle(Palette.label)
                    .lineLimit(1)
                Circle()
                    .fill(WorkspaceSwatch.color(stored: group.color) ?? Palette.label3.color)
                    .frame(width: 8, height: 8)
                    .padding(.leading, Spacing.s)
                    .accessibilityHidden(true)
                Spacer(minLength: Spacing.s)
                if !isOpen {
                    Text("\(group.count)")
                        .font(Typeface.meta)
                        .monospacedDigit()
                        .foregroundStyle(Palette.label2)
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(group.name)
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed, \(group.count) workspaces")
        .accessibilityAddTraits([.isHeader, .isButton])
        .accessibilityIdentifier("workspace.group.\(group.id)")
    }
}

/// A folder's line under Group by Folder: the folder glyph in the gutter, its name and how many rows it has.
struct WorkspaceFolderHeader: View {
    let folder: String?
    let count: Int
    let column: ListColumn

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: "folder")
                .font(Typeface.sectionHeader)
                .foregroundStyle(Palette.label2)
                .frame(width: column.text)
                .accessibilityHidden(true)
            Text(WorkspaceLine.folderName(folder) ?? "No Folder")
                .font(Typeface.sectionHeader)
                .foregroundStyle(Palette.label)
                .lineLimit(1)
            Spacer(minLength: Spacing.s)
            Text("\(count)")
                .font(Typeface.meta)
                .monospacedDigit()
                .foregroundStyle(Palette.label2)
        }
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A Mac that is not connected, as one line at the end of the list: an offline Mac unfolds to
/// its last known workspaces in place; any other offers the way to reach it.
struct WorkspacesFoldLine: View {
    let fold: WorkspacesFold
    let column: ListColumn
    let toggle: @MainActor () -> Void
    let reach: @MainActor () -> Void

    var body: some View {
        Button {
            if fold.reason == .offline { toggle() } else { reach() }
        } label: {
            HStack(spacing: 0) {
                Image(systemName: fold.reason == .offline ? "moon.zzz" : "bolt.horizontal.circle")
                    .frame(width: column.text)
                    .accessibilityHidden(true)
                Text("\(fold.macName) · \(fold.detail)")
                    .lineLimit(1)
                Spacer(minLength: Spacing.s)
                trailing
            }
            .font(Typeface.sectionHeader)
            .foregroundStyle(Palette.label2)
            .frame(minHeight: ListRowMetrics.compactMinHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(fold.reason == .offline ? (fold.isOpen ? "Expanded" : "Collapsed") : "")
        .accessibilityIdentifier("workspaces.fold.\(fold.macID)")
    }

    /// An offline Mac's count and chevron; any other Mac's way to reach it.
    @ViewBuilder private var trailing: some View {
        switch fold.reason {
        case .offline:
            Text("\(fold.count)").monospacedDigit()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .rotationEffect(.degrees(fold.isOpen ? 90 : 0))
                .padding(.leading, 6)
                .accessibilityHidden(true)
        case .notConnected:
            Text("Connect").foregroundStyle(Palette.label)
        case .failed:
            Text("Retry").foregroundStyle(Palette.label)
        }
    }
}

/// What tops the list while every Mac is offline: the rows under it are the last ones known.
struct WorkspacesAsleepHeader: View {
    var body: some View {
        VStack(spacing: Spacing.s) {
            Image(systemName: "moon.zzz")
                .font(.system(size: Sizing.emptyStateSymbol))
                .foregroundStyle(Palette.label)
                .accessibilityHidden(true)
            Text("Your Macs are asleep")
                .font(Typeface.emptyTitle)
                .foregroundStyle(Palette.label)
            Text("Wake a Mac or open cmux on it to open its workspaces.")
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, Spacing.xl)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("workspaces.empty.asleep")
    }
}
