import CmuxDesignSystem
import CmuxDomain
import SwiftUI
import UIKit

/// One workspace in the list: its status mark in the gutter, its icon and name, the time of its
/// last activity, and a line that says what its agent is doing or where it is.
///
/// The list hosts a row outside the screen's environment, so the row takes everything it draws
/// from as values.
struct WorkspaceRow: View {
    let workspace: Workspace
    /// The workspace's Mac is offline: the row is the last one known.
    var isOffline = false
    /// The rows around it are of several Macs: a quiet row names its own.
    var showsMac = false
    /// The list could not refresh: every row is the last one known.
    var isStale = false

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let column = ListColumn.plain(typeSize)
        let line = WorkspaceLine(workspace, isOffline: isOffline, showsMac: showsMac)
        let wraps = typeSize.isAccessibilitySize
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            WorkspaceMark(kind: markKind)
                .frame(width: column.text)
                .alignmentGuide(.firstTextBaseline) { dimensions in
                    dimensions[VerticalAlignment.center] + ListColumn.scaled(Sizing.unreadDot, typeSize) / 2
                }
                .motion(Motion.snap, value: workspace.status)
            VStack(alignment: .leading, spacing: ListRowMetrics.lineSpacing) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    WorkspaceName(workspace: workspace, isOffline: isOffline)
                        .lineLimit(wraps ? 2 : 1)
                    Spacer(minLength: Spacing.s)
                    if let date = workspace.lastActivity {
                        WorkspaceTime(date: date, isStrong: workspace.needsYou && !isOffline)
                    }
                }
                if line != .none {
                    WorkspaceStatusLine(line: line)
                        .lineLimit(wraps ? 2 : 1)
                        .opacity(isOffline ? 0.6 : 1)
                }
            }
        }
        .frame(minHeight: line == .none ? ListRowMetrics.compactMinHeight : ListRowMetrics.minHeight, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ListRowMetrics.insets)
        .opacity(isStale ? 0.55 : 1)
        .motion(Motion.smooth, value: isStale)
        // The list draws no separators of its own: the row's sits on its bottom edge, from the
        // text column to short of the trailing edge, and adds no height.
        .overlay(alignment: .bottom) {
            Palette.separator.color
                .frame(height: 1)
                .padding(.leading, column.text)
                .padding(.trailing, ListRowMetrics.separatorTrailing)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel(line))
        .accessibilityHint(isOffline ? "\(workspace.macName) is offline" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("workspace.row.\(workspace.id)")
    }

    private var markKind: WorkspaceMark.Kind {
        if isOffline { return .color(workspace.colorName ?? workspace.colorHex) }
        if workspace.isCreating { return .creating }
        return switch workspace.status {
        case .needsYou: .needsYou
        case .working: .working
        case .finished: .done
        case .idle: .color(workspace.colorName ?? workspace.colorHex)
        }
    }

    private func spokenLabel(_ line: WorkspaceLine) -> String {
        let color = workspace.colorName.map(WorkspaceGroup.colorTitle)
        let time = workspace.lastActivity.map { WorkspaceStamp.spoken($0, now: .now) }
        return [workspace.name, workspace.isPinned ? "pinned" : nil, color, line.spoken, time]
            .compactMap(\.self).joined(separator: ", ")
    }
}

/// The mark in a row's gutter: what the workspace's agent is doing, or the workspace's color.
struct WorkspaceMark: View {
    enum Kind: Equatable {
        case needsYou, working, creating, done
        /// A quiet workspace: a bar in its color, or nothing.
        case color(String?)
    }

    let kind: Kind
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let dot = ListColumn.scaled(Sizing.statusDot, typeSize)
        switch kind {
        case .needsYou:
            let disc = ListColumn.scaled(Sizing.unreadDot, typeSize)
            Circle().fill(Palette.warning)
                .frame(width: disc, height: disc)
                .accessibilityIdentifier("workspace.needs-you")
        case .working:
            Spinner(.mini).accessibilityIdentifier("workspace.working")
        case .creating:
            Spinner(.mini).accessibilityIdentifier("workspace.creating")
        case .done:
            Circle().fill(Palette.label)
                .frame(width: dot, height: dot)
                .accessibilityIdentifier("workspace.done")
        case .color(let stored):
            if let color = WorkspaceSwatch.color(stored: stored) {
                RoundedRectangle(cornerRadius: 2).fill(color)
                    .frame(width: dot / 2, height: dot * 2)
                    .accessibilityIdentifier("workspace.color")
            } else {
                Color.clear.frame(width: dot, height: dot)
            }
        }
    }
}

/// A row's first line: the workspace's icon, if the person set one, and its name.
struct WorkspaceName: View {
    let workspace: Workspace
    let isOffline: Bool

    var body: some View {
        HStack(spacing: 5) {
            if let icon = workspace.icon, !icon.isEmpty {
                if WorkspaceIcon.isSymbol(icon) {
                    Image(systemName: icon)
                        .font(Typeface.rowTitle)
                        .foregroundStyle(Palette.label2)
                        .accessibilityIdentifier("workspace.icon")
                } else {
                    Text(icon).font(Typeface.rowTitle)
                }
            }
            Text(workspace.name)
                .font(Typeface.rowTitleStrong)
                .foregroundStyle(isOffline ? Palette.label3 : Palette.label)
        }
    }
}

/// When the workspace was last active, kept current while the row is on screen.
struct WorkspaceTime: View {
    let date: Date
    /// The workspace needs the person: the time is in the primary color.
    let isStrong: Bool

    var body: some View {
        TimelineView(.everyMinute) { _ in
            Text(WorkspaceStamp.short(date, now: .now))
                .font(Typeface.meta)
                .monospacedDigit()
                .foregroundStyle(isStrong ? Palette.label : Palette.label2)
                .fixedSize()
        }
    }
}

/// A workspace's icon is an SF Symbol name or one emoji.
@MainActor
enum WorkspaceIcon {
    /// Whether the phone draws `name` as an SF Symbol, looked up once per name, not on every row pass.
    static func isSymbol(_ name: String) -> Bool {
        if let known = symbols[name] { return known }
        let known = UIImage(systemName: name) != nil
        symbols[name] = known
        return known
    }

    private static var symbols: [String: Bool] = [:]
}
