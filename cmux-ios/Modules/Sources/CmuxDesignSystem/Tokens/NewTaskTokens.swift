import SwiftUI
import UIKit

// The task composer's own sizes, type and colors (New Task, in CmuxWorkspacesFeature/NewTask).
// Values are the current app's, from `CmuxMobileWorkspaces/TaskComposerScreen.swift` and
// `TaskComposerSheets.swift`; where one equals a shared token the composer uses that token.

/// Sizes only the task composer draws.
public enum NewTaskSizing {
    /// The prompt's placeholder sits on the editor's first line: the editor's own 8 pt inset and
    /// 5 pt line padding inside the canvas padding.
    public static let placeholderTop: CGFloat = 26
    public static let placeholderSide: CGFloat = 25
    /// The prompt canvas's padding above and below the editor.
    public static let canvasVertical: CGFloat = 18
    /// A glass circle or pill in the row above the keyboard, inside a 44 pt target.
    public static let control: CGFloat = 38
    /// The gap inside the agents pill (mark, name, chevron) and inside a setting's pill.
    public static let agentsPillGap: CGFloat = 7
    public static let settingPillGap: CGFloat = 5
    /// The agents pill's leading mark: its frame, and the spinner in its place while loading.
    public static let agentMark: CGFloat = 18
    public static let agentSpinner: CGFloat = 14
    /// The count on Start when several agents run the task: its least side, stroke and offset.
    public static let startBadge: CGFloat = 16
    public static let startBadgeStroke: CGFloat = 1
    public static let startBadgeOffset: CGFloat = 5
    /// An attached photo, a file chip's height, and the room its remove button hangs into.
    public static let attachment: CGFloat = 56
    public static let attachmentOverhang: CGFloat = 6
    /// A file chip's name at most.
    public static let fileNameWidth: CGFloat = 140
    /// The thumbnail a photo is decoded to (three times its side).
    public static let thumbnailPixels: CGFloat = 168
    /// How strong a banner's tint is behind its words.
    public static let bannerTint: Double = 0.12
    /// Task Options: a card's corner, a row's least height, the name card's tight padding and
    /// gap, the symbol tile, the divider's inset, and the column's widest.
    public static let optionsCard: CGFloat = 16
    public static let optionsRow: CGFloat = 52
    public static let optionsNameGap: CGFloat = 1
    public static let optionsSymbolTile: CGFloat = 30
    public static let optionsDividerInset: CGFloat = 58
    public static let optionsMaxWidth: CGFloat = 680
    /// A draft row's padding above and below, and its separator.
    public static let draftRowVertical: CGFloat = 11
    public static let draftSeparator: CGFloat = 1 / 3
}

/// Type roles only the task composer uses.
public enum NewTaskTypeface {
    /// The prompt and its placeholder. 20 regular.
    public static let prompt = Font.title3
    /// A pill above the keyboard. 12 semibold.
    public static let pill = Font.caption.weight(.semibold)
    /// A pill's chevron, and the count on Start. 11 bold.
    public static let pillChevron = Font.caption2.weight(.bold)
    /// The Task Options and attach symbols, sized to their 38 pt circles.
    public static let optionsGlyph = Font.system(size: 15, weight: .semibold)
    public static let attachGlyph = Font.system(size: 17)
    /// Start's arrow. 17 semibold.
    public static let startArrow = Font.body.weight(.semibold)
    /// A photo's or file's remove glyph, sized to its corner.
    public static let removeGlyph = Font.system(size: 18, weight: .semibold)
    /// A file chip's name. 12 medium.
    public static let fileName = Font.caption.weight(.medium)
    /// A banner's title. 15 semibold.
    public static let bannerTitle = Font.subheadline.weight(.semibold)
    /// Task Options: a field's name (11 medium), its value (15 semibold), a route row's symbol and chevron.
    public static let optionsCaption = Font.caption2.weight(.medium)
    public static let optionsValue = Font.subheadline.weight(.semibold)
    public static let optionsSymbol = Font.system(size: 17, weight: .regular)
    public static let optionsChevron = Font.caption.weight(.semibold)
    /// A draft row's first line (17 medium) and its second line and time (12 regular).
    public static let draftTitle = Font.body.weight(.medium)
    public static let draftMeta = Font.caption
}

/// Colors only the task composer uses. The sheet's grounds are the system's grouped colors, so a
/// sheet reads as the system's own at each elevation.
public enum NewTaskPalette {
    public static let sheetGround = Color(uiColor: .systemGroupedBackground)
    public static let sheetCard = Color(uiColor: .secondarySystemGroupedBackground)
    public static let separator = Color(uiColor: .separator)
    /// A remove glyph over a photo: a white cross on a dark disc, in both appearances.
    public static let removeCross = Color.white
    public static let removeDisc = Color.black.opacity(0.65)
}
