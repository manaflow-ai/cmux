#if os(iOS)
import Foundation
import Observation
import SwiftUI
import UIKit

/// Which design system the key screens draw with: Developer > Switches > Design System
/// (`devswitch.design.brand`, CmuxMobileModel `DevSwitch.designBrand`). `today` is the look the app
/// shipped with; `prompt` is the cmux brand (cmux-next-ios/design/ios-design-system.md).
public enum CmuxMobileBrandStyle: String, Sendable, CaseIterable {
    case today
    case prompt
}

/// The design system the app draws now. One reader for every view: a view that reads ``style`` (or
/// ``isPrompt``) in its body redraws when the switch flips (Observation), so the change shows live,
/// without navigating, as every developer switch does. The switch is a `UserDefaults` string, written by
/// the Developer page, the `cmux-dev://switch` link or `scripts/switch.sh`; this watches the one key.
@Observable
public final class CmuxMobileBrand: @unchecked Sendable {
    public static let shared = CmuxMobileBrand()
    /// `devswitch.design.brand` (DevSwitches.key("design.brand")).
    public static let switchKey = "devswitch.design.brand"

    public private(set) var style: CmuxMobileBrandStyle
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var observer: NSObjectProtocol?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        style = Self.read(defaults)
        // `didChangeNotification` posts for any key on this process's defaults; the read is one
        // dictionary lookup, and the property is only written when the value changed.
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// The Prompt brand is on.
    public var isPrompt: Bool { style == .prompt }

    @MainActor private func refresh() {
        let next = Self.read(defaults)
        if next != style { style = next }
    }

    private static func read(_ defaults: UserDefaults) -> CmuxMobileBrandStyle {
        defaults.string(forKey: switchKey).flatMap(CmuxMobileBrandStyle.init(rawValue:)) ?? .today
    }
}

/// The Prompt brand's tokens: the cmux design system on the phone, one brand with the Mac
/// (schemas/design-scale, type-scale and motion-scale) and the web (`--cmux-product-blue`).
///
/// The idea in one line: **the chevron is where you speak; the cursor is where an agent is alive.**
/// The chrome stays monochrome (true black and white, as today); the one brand color, cmux Blue, is
/// spent only on live marks (a working agent's cursor, the composer's prompt chevron and caret), so
/// color on screen always means "an agent is doing something".
public enum CmuxBrand {
    // MARK: Color

    /// Light and dark values for the Prompt brand. Contrast is checked against `ground`
    /// (cmux-next-ios/design/ios-design-system.md, "Color").
    public enum Palette {
        /// The page: true black and white, the sleek ground the app already has.
        public static let ground = pair("#000000", "#FFFFFF")
        /// Rows' pressed fill, the + sheet's tiles, the code ground.
        public static let raised = pair("#141416", "#F4F4F6")
        /// The person's own message.
        public static let bubble = pair("#1E1F23", "#EEEFF2")
        /// The hairline between panes: 0.5 pt, never a shadow.
        public static let seam = CmuxMobileColorToken(dark: CmuxMobileRGBA(hex: "#FFFFFF", alpha: 0.12),
                                                     light: CmuxMobileRGBA(hex: "#000000", alpha: 0.10))
        /// Ink, in three strengths (titles, lines, hints).
        public static let ink = pair("#FFFFFF", "#0A0A0B")
        public static let ink2 = CmuxMobileColorToken(dark: CmuxMobileRGBA(hex: "#EBEBF5", alpha: 0.62),
                                                     light: CmuxMobileRGBA(hex: "#3C3C43", alpha: 0.68))
        public static let ink3 = CmuxMobileColorToken(dark: CmuxMobileRGBA(hex: "#EBEBF5", alpha: 0.32),
                                                     light: CmuxMobileRGBA(hex: "#3C3C43", alpha: 0.34))
        /// cmux Blue, the web's product blue: a working agent's cursor, the prompt chevron, the caret.
        /// 6.5:1 on black, 4.7:1 on white, so it also reads as text.
        public static let signal = pair("#0091FF", "#0073D9")
        /// An agent waiting for you: the Mac's attention yellow (StatusDotHue) in dark; a gold in light
        /// that keeps the yellow's hue and still clears 3:1 for a mark without text. 14.9:1 on black,
        /// 3.4:1 on white.
        public static let attention = pair("#FFD60A", "#C27C00")
        /// A finished agent: the hollow cursor's outline.
        public static let done = ink2
        /// The app icon's gradient (web/public/cmux-icon.svg). Only the chevron mark may wear it,
        /// never a surface, a button or text.
        public static let iconGradient = ["#12C7F5", "#2D8CFF", "#6C5CFF"]

        private static func pair(_ dark: String, _ light: String) -> CmuxMobileColorToken {
            CmuxMobileColorToken(dark: CmuxMobileRGBA(hex: dark), light: CmuxMobileRGBA(hex: light))
        }
    }

    // MARK: Type

    /// SF Pro for words, SF Mono for machine facts (a branch, a path, a model, a time), and never a
    /// serif. Every role is a Dynamic Type style, so all of it scales.
    public enum Typeface {
        /// A screen's title (the system navigation title).
        public static let display = Font.largeTitle.weight(.bold)
        /// A sheet's title.
        public static let title = Font.title3.weight(.semibold)
        /// A row's name.
        public static let rowTitle = Font.body.weight(.semibold)
        /// Prose: chat text, descriptions.
        public static let body = Font.body
        /// A row's second line.
        public static let line = Font.subheadline
        /// Machine facts in a row: branch, folder, model.
        public static let machine = Font.system(.subheadline, design: .monospaced)
        /// Times and counts (mono digits, so columns of times line up).
        public static let stamp = Font.system(.footnote, design: .monospaced)
        /// A section label: mono, small, tracked, upper case ("NEEDS YOU").
        public static let label = Font.system(.caption, design: .monospaced).weight(.medium)
        public static let labelTracking: CGFloat = 0.8
        /// The + sheet's tile captions.
        public static let tile = Font.footnote.weight(.medium)
    }

    // MARK: Space and shape

    /// The 4 pt grid (design-scale `space`), plus the phone's 20 pt side margin.
    public enum Space {
        public static let xxs: CGFloat = 2
        public static let xs: CGFloat = 4
        public static let s: CGFloat = 8
        public static let m: CGFloat = 12
        public static let l: CGFloat = 16
        public static let margin: CGFloat = 20
        public static let xl: CGFloat = 24
        public static let xxl: CGFloat = 32
    }

    /// Radii: small and square-ish, as a terminal's cells are, growing with the thing's size.
    public enum Radius {
        /// The cursor itself (a fraction of its height: ``CmuxCursorMark``).
        public static let cursorFraction: CGFloat = 0.14
        /// Chips and keys.
        public static let key: CGFloat = 8
        /// The + sheet's tiles.
        public static let tile: CGFloat = 14
        /// Cards in the chat.
        public static let card: CGFloat = 18
        /// The composer at rest is a capsule; drafting it is this.
        public static let composer: CGFloat = 24
    }

    // MARK: Icons

    /// SF Symbols only, monochrome in ink, `.regular` at body size; the one custom glyph family is the
    /// cmux chevron and the cursor (``CmuxPromptChevron``, ``CmuxCursorMark``). `chevron.right` stays
    /// the system's navigation glyph; the cmux chevron is never used as a disclosure.
    public enum Icon {
        public static let weight = Font.Weight.regular
        public static let tileSymbolSize: CGFloat = 22
        public static let rendering = SymbolRenderingMode.monochrome
    }

    // MARK: Motion

    /// The Mac's motion scale (schemas/motion-scale): 80/120/180/240 ms, springs that never overshoot.
    public enum Motion {
        public static let quick = Animation.spring(duration: 0.12, bounce: 0)
        public static let standard = Animation.spring(duration: 0.18, bounce: 0)
        public static let large = Animation.spring(duration: 0.24, bounce: 0)
        /// One blink of a working cursor: half the shared spinner period (CmuxSpinnerPeriod, 2 s), so
        /// every cursor on screen, and every spinner, keeps the same clock. On for half, off for half,
        /// eased: a terminal's blink, softened.
        public static let blinkPeriod: TimeInterval = 1.0
        /// How far a blink dims: never to nothing, so the cursor reads as one steady pulse and a still
        /// frame never loses it.
        public static let blinkFloor: Float = 0.35
    }
}
#endif
