import CoreGraphics

/// The welcome and sign-in screens' own sizes. Spacing between their parts comes from `Spacing`.
public enum WelcomeSizing {
    /// The solid chevron's height on the launch screen and on the welcome's first frame.
    public static let launchMark: CGFloat = 72
    /// The wordmark lockup's greatest width, and the least room on each side of it.
    public static let wordmarkWidth: CGFloat = 292
    public static let wordmarkMargin: CGFloat = 40
    /// How far above the middle of the free space the wordmark sits (its optical center).
    public static let wordmarkLift: CGFloat = 16
    /// The least room between the wordmark and the sign-in rows.
    public static let wordmarkToButtons: CGFloat = 72
    /// The size the wordmark's outlines are made at (the lockup then scales to its width), and
    /// the tracking between its letters at that size.
    public static let wordmarkFontSize: CGFloat = 100
    public static let wordmarkTracking: CGFloat = -2.5
    /// The legal line's greatest width.
    public static let legalWidth: CGFloat = 340
    /// A sign-in row's mark at the default text size, and the most it grows to with the text.
    public static let signInIcon: CGFloat = 18
    public static let signInIconMax: CGFloat = 28
    /// The slot a sign-in row's mark sits in, and the most it grows to with the text.
    public static let signInIconSlot: CGFloat = 22
    public static let signInIconSlotMax: CGFloat = 30
    /// Half the `cta` cap height: lifts a sign-in row's mark onto the middle of its first line.
    public static let signInIconLift: CGFloat = 6

    public static let all: [(name: String, value: CGFloat)] = [
        ("launchMark", launchMark), ("wordmarkWidth", wordmarkWidth), ("wordmarkMargin", wordmarkMargin),
        ("wordmarkLift", wordmarkLift), ("wordmarkToButtons", wordmarkToButtons),
        ("wordmarkFontSize", wordmarkFontSize), ("wordmarkTracking", wordmarkTracking), ("legalWidth", legalWidth),
        ("signInIcon", signInIcon), ("signInIconMax", signInIconMax), ("signInIconSlot", signInIconSlot),
        ("signInIconSlotMax", signInIconSlotMax), ("signInIconLift", signInIconLift),
    ]
}

/// The welcome intro's times, in seconds. The intro runs on one clock: each value is a moment on
/// it or a length of time along it, never a separate animation.
public enum WelcomeMotion {
    /// Reduce Motion: everything crossfades into its settled place over this long, and the
    /// clock stops this long after the start.
    public static let reducedFade: Double = 0.35
    public static let reducedSettle: Double = 0.4
    /// The sign-in rows and legal line: their opacity on the first frame, and how long they take
    /// to reach full.
    public static let controlsStartOpacity: Double = 0.35
    public static let controlsFade: Double = 0.22
    /// The launch mark: how long it takes to dissolve, and how much it shrinks as it does.
    public static let markDissolve: Double = 0.3
    public static let markShrink: Double = 0.12
    /// The wordmark's cursor: when it first shows, and one blink (on for 60%, off for 40%).
    public static let cursorOnAt: Double = 0.04
    public static let cursorCycle: Double = 0.45
    /// Typing: one letter every `letterInterval`; a letter fades in over `letterFade`; the cursor
    /// steps past it in `cursorStep`.
    public static let letterInterval: Double = 0.1
    public static let letterFade: Double = 0.1
    public static let cursorStep: Double = 0.08
    /// The cursor's flight home as the chevron.
    public static let flight: Double = 0.5
    /// The icon's own chevron comes in over the drawn one from `landingLead` before the cursor
    /// lands to `landingFade` after.
    public static let landingLead: Double = 0.04
    public static let landingFade: Double = 0.22
    /// How long the timeline stays awake after the cursor lands, and after the intro's end.
    public static let landingTail: Double = 0.25
    public static let settleMargin: Double = 0.05

    public static let all: [(name: String, value: Double)] = [
        ("reducedFade", reducedFade), ("reducedSettle", reducedSettle),
        ("controlsStartOpacity", controlsStartOpacity), ("controlsFade", controlsFade),
        ("markDissolve", markDissolve), ("markShrink", markShrink), ("cursorOnAt", cursorOnAt),
        ("cursorCycle", cursorCycle), ("letterInterval", letterInterval), ("letterFade", letterFade),
        ("cursorStep", cursorStep), ("flight", flight), ("landingLead", landingLead),
        ("landingFade", landingFade), ("landingTail", landingTail), ("settleMargin", settleMargin),
    ]
}
