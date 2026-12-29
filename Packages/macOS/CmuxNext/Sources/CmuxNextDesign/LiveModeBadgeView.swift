public import AppKit

/// Swift live mode's quiet mark on the sidebar's footer line, right of the profile avatar, and in the
/// window's top row only while the sidebar is hidden: "Live mode" in secondary caption text on the subtle
/// hover gray, no glyph, no motion. It shows while this app is the live code build
/// (`cmux live start --swift`, docs/cmux-next/live-code.md), which is slower and bigger than the
/// normal build; its tooltip says so and how to go back. A press on it never moves the window.
/// A DEV build's mark (`DevBuildMark`: its commit, slot, build time and branch) is the same quiet text in the same
/// places, through ``init(title:help:identifier:)``; in live mode the two read as one line.
public final class LiveModeBadgeView: NSView, TitlebarPressDeciding {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedColorKey: Equatable {
        let ink: ColorKey
        let fill: ColorKey
        let scale: CGFloat
    }

    private let label: ChromeLabel
    private var appliedColorKey: AppliedColorKey?
    var onApplyColors: (@MainActor () -> Void)?

    public static var title: String {
        String(localized: "liveMode.badge", defaultValue: "Live mode", bundle: .localizedModule)
    }

    public static var help: String {
        String(localized: "liveMode.badgeHelp",
               defaultValue: "Live code build: slower and bigger than normal.",
               bundle: .localizedModule)
    }

    /// The text it shows (tests).
    public var text: String { label.stringValue }

    /// The window's quiet mark, as a maker (the sidebar's footer and the top row each take their own view): a DEV
    /// build's line (CmuxNextCompat `DevBuildMark`, Leo 2026-12-10: "you can roll back and clone and whatever the
    /// thing really quickly. we want it to feel as ergonomic as an electron app"), in live mode after "Live mode";
    /// nil for a build that is neither (NIGHTLY, RC, staging, Stable).
    public static func chromeMark(live: Bool, devBuild: String?, details: String?) -> (() -> LiveModeBadgeView)? {
        switch (live, devBuild) {
        case (false, nil):
            return nil
        case let (false, line?):
            return { LiveModeBadgeView(title: line, help: details ?? line, identifier: "window.devBuild.badge") }
        case let (true, line):
            // The build first: a narrow sidebar cuts the tail, and which build runs matters most.
            let text = line.map { "\($0) \u{00B7} \(title)" } ?? title
            return { LiveModeBadgeView(title: text, help: help, identifier: "window.liveMode.badge") }
        }
    }

    override public convenience init(frame frameRect: NSRect) {
        self.init(title: Self.title, help: Self.help, identifier: "window.liveMode.badge")
        frame = frameRect
    }

    /// - Parameters:
    ///   - title: The line it shows ("Live mode", or a DEV build's `DevBuildMark.line`).
    ///   - help: The accessibility label.
    ///   - identifier: The accessibility identifier tests and drivers find it by.
    public init(title: String, help: String, identifier: String) {
        label = ChromeLabel(labelWithString: title)
        super.init(frame: .zero)
        wantsLayer = true
        label.font = Typography.caption
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        // It shows its word: no tooltip (a1315's cut 2); the accessibility label carries the help.
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(help)
        setAccessibilityIdentifier(identifier)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public func titlebarPress(atWindowPoint windowPoint: CGPoint) -> TitlebarPress { .staysPut }

    override public func layout() {
        super.layout()
        let radius = Metrics.chipCornerRadius(height: bounds.height)
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// Theme tokens only: secondary text on the hover gray, as the incognito badge.
    func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let ink = Palette.textSecondary
            let fill = Palette.hoverFill
            let key: AppliedColorKey?
            if let inkKey = ColorKey(ink), let fillKey = ColorKey(fill) {
                key = AppliedColorKey(ink: inkKey, fill: fillKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedColorKey == key { return }
            label.textColor = ink
            layer?.backgroundColor = fill.cgColor
            appliedColorKey = key
            onApplyColors?()
        }
    }

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }
}
