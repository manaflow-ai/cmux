import CmuxDesignSystem
import SwiftUI

// Small pieces the task composer's files share: a pill's look, the banner above the controls,
// and a folder's short name.

/// A pill in the row above the keyboard: caption semibold on a 38 pt glass capsule inside a
/// 44 pt target. An error (no agents, a failed read) takes the danger text color.
struct NewTaskPillLabel: ViewModifier {
    let isError: Bool

    func body(content: Content) -> some View {
        content
            .font(NewTaskTypeface.pill)
            .foregroundStyle(isError ? Palette.dangerText : Palette.label)
            .lineLimit(1)
            .padding(.horizontal, Spacing.m)
            .frame(minHeight: NewTaskSizing.control)
            .glassEffect(.regular.interactive(), in: .capsule)
            .frame(minHeight: Sizing.touch)
            .contentShape(.rect)
    }
}

/// The small chevron that ends a pill.
struct NewTaskPillChevron: View {
    var body: some View {
        Image(systemName: "chevron.down")
            .font(NewTaskTypeface.pillChevron)
            .foregroundStyle(Palette.label2)
            .accessibilityHidden(true)
    }
}

/// A warning above the controls: a refused start (with the Mac's words) or why Start is off.
struct NewTaskBanner: View {
    let title: String?
    let message: String
    let symbol: String
    let tint: ColorToken

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.snug) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                if let title {
                    Text(title).font(NewTaskTypeface.bannerTitle)
                }
                Text(message)
                    .font(Typeface.meta)
                    .foregroundStyle(title == nil ? Palette.label : Palette.label2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Spacing.m)
        .background(tint.color.opacity(NewTaskSizing.bannerTint), in: RoundedRectangle(cornerRadius: Radius.input, style: .continuous))
        .padding(.horizontal, Spacing.l)
        .accessibilityElement(children: .combine)
    }
}

enum NewTaskWords {
    /// A folder's short name: its last path component, and "Home" for the home folder.
    static func folderName(_ directory: String) -> String {
        directory == "~" ? "Home" : (directory as NSString).lastPathComponent
    }

    /// An agent's name when the Mac sent none: "Claude" for `claude`, "Agent" for none.
    static func agentTitle(_ agentID: String) -> String {
        switch agentID {
        case "": "Agent"
        case "claude": "Claude"
        case "codex": "Codex"
        default: agentID.prefix(1).uppercased() + agentID.dropFirst()
        }
    }
}
