import CoreGraphics
import Foundation

/// How tall a growing composer field is for its text (every composer: the
/// terminal's message composer and the agent chat's).
///
/// The field grows upward with its draft, one line at a time, up to
/// `maxLines`; past that it keeps that height and scrolls inside. Its height
/// depends only on the measured text height, so a keystroke that does not
/// change the line count never changes the height (user report 2026-11-12:
/// the draft ran below the rounded field and "it go down when i y").
public struct ComposerFieldHeight: Equatable, Sendable {
    /// The most lines a composer shows before it scrolls (about a third of an
    /// iPhone's height above the keyboard).
    public static let defaultMaxLines = 6

    public let lineHeight: CGFloat
    /// The text container's top plus bottom inset.
    public let verticalInset: CGFloat
    public let maxLines: Int

    public init(lineHeight: CGFloat, verticalInset: CGFloat, maxLines: Int = Self.defaultMaxLines) {
        self.lineHeight = max(lineHeight, 1)
        self.verticalInset = max(verticalInset, 0)
        self.maxLines = max(maxLines, 1)
    }

    /// One line: the empty field's height.
    public var minHeight: CGFloat { (lineHeight + verticalInset).rounded(.up) }

    /// `maxLines` lines: the tallest the field gets.
    public var maxHeight: CGFloat { (lineHeight * CGFloat(maxLines) + verticalInset).rounded(.up) }

    /// The lines a measured text height holds (at least one).
    public func lines(contentHeight: CGFloat) -> Int {
        max(1, Int(((contentHeight - verticalInset) / lineHeight).rounded()))
    }

    /// Whether the text is taller than the field: it scrolls inside.
    public func scrolls(contentHeight: CGFloat) -> Bool {
        lines(contentHeight: contentHeight) > maxLines
    }

    /// The field's height for a measured text height: the text's own height
    /// (rounded up to whole points, never under one line) until it holds more
    /// than `maxLines` lines, then `maxHeight`.
    public func height(contentHeight: CGFloat) -> CGFloat {
        if scrolls(contentHeight: contentHeight) { return maxHeight }
        return min(max(contentHeight.rounded(.up), minHeight), maxHeight)
    }

    /// The field's height with an attachment strip `reserve` points tall
    /// inside the same composer: strip and text share the cap (Leo,
    /// 2026-11-23: "adding attachments shouldn then expand the [...] composer
    /// EVEN TALLER"), so the text gives up what the strip takes, down to one
    /// line, and scrolls inside.
    public func height(contentHeight: CGFloat, reserve: CGFloat) -> CGFloat {
        min(height(contentHeight: contentHeight), max(minHeight, maxHeight - max(reserve, 0)))
    }

    /// How far a `reserve`-point strip reaches above the field's height
    /// without it. The page's content inset leaves this out, so adding or
    /// removing attachments moves no transcript or terminal row ("the inner
    /// area grows at the top. no shift, nothing."): the strip draws over the
    /// rows behind it instead of pushing them.
    public func stripOverlap(contentHeight: CGFloat, reserve: CGFloat) -> CGFloat {
        guard reserve > 0 else { return 0 }
        let given = height(contentHeight: contentHeight) - height(contentHeight: contentHeight, reserve: reserve)
        return max(0, reserve - given)
    }
}

/// The tallest a composer gets, in lines of its text: past it the draft
/// scrolls inside. The agent chat stops at six; the terminal keeps classic
/// cmux iOS's 14 (the iOS owner kept the classic design, 2026-11-13, and
/// asked to undo #55892's six-line terminal cap, 2026-11-28).
public enum ComposerHeightCap {
    /// The agent chat composer's cap (`ComposerHeightCapUITests` gallery: 4, 6 and 8 lines).
    public static let defaultLines = ComposerFieldHeight.defaultMaxLines

    /// The terminal composer's cap: classic cmux iOS's 14 lines.
    public static let defaultTerminalLines = 14

    /// An attachment strip's height over the composer's field: 56 pt tiles
    /// under a 12 pt top inset (the terminal's and the chat's strips).
    public static let stripHeight: CGFloat = 68

    /// The agent chat's cap in force: `defaultLines`, or the DEBUG gallery's
    /// `-cmux-mobile-composer-max-lines N`.
    public static var lines: Int { galleryLines ?? defaultLines }

    /// The terminal composer's cap in force: `defaultTerminalLines`, or the
    /// DEBUG gallery's `-cmux-mobile-composer-max-lines N`.
    public static var terminalLines: Int { galleryLines ?? defaultTerminalLines }

    /// The room the field gives an attachment strip: none. The strip stacks
    /// over the field and adds its own height to the composer, and the page
    /// above moves up with it (as before #55892; the iOS owner asked to undo
    /// it, 2026-11-28). With no reserve, `stripOverlap` is 0 on every screen.
    public static func stripReserve(hasAttachments: Bool) -> CGFloat { 0 }

    /// DEBUG `-cmux-mobile-composer-max-lines N`: a gallery variant of the cap.
    private static var galleryLines: Int? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-cmux-mobile-composer-max-lines"), index + 1 < args.count,
           let lines = Int(args[index + 1]), lines > 0 {
            return lines
        }
        #endif
        return nil
    }
}
