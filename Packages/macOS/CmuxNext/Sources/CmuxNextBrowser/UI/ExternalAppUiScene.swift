#if DEBUG
public import AppKit
import CmuxNextDesign

/// DEBUG ONLY: the UI shell's scene of a page's link to another app (Prototypes/UiLayerHost `cmux-ui-browser --shoot DIR
/// --scene prompt-external-app`): the real prompt bar (``PromptBarView``) asking to open Slack, placed over a page the
/// way a tab places it (``BrowserPageBars``: centered, the overlay inset from the page's edges, as wide as it wants up
/// to its max) or a popup window does (``BrowserPromptPresenter``: 8 pt from the edges), one window per state, captioned.
/// Leo 2026-12-10, of the bar asking to open Slack: "this is ugly and the layout is bad".
@MainActor
public struct ExternalAppUiScene {
    public init() {}

    static let shortHost = "https://acme-team.slack.com"
    static let longHost = "https://a-very-long-enterprise-grid-workspace-name-for-the-whole-company.enterprise.slack.com"

    /// Opens the scene's windows and returns what the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        let slack = BrowserPromptKind.openExternalApp(app: "Slack", scheme: "slack")
        return [
            open("A short host, a wide pane", slack, origin: shortHost, pageWidth: 760),
            open("A short host, a narrow pane", slack, origin: shortHost, pageWidth: 380),
            open("A short host, a popup window", slack, origin: shortHost, pageWidth: 460, popup: true),
            open("A short host, a 300 pt pane", slack, origin: shortHost, pageWidth: 300),
            open("A very long host", slack, origin: longHost, pageWidth: 760),
            open("A very long host, a narrow pane", slack, origin: longHost, pageWidth: 380),
            open("A redirect: no site, no Always allow", slack, origin: "", pageWidth: 760),
            open("A long app name", .openExternalApp(app: "Microsoft Teams (work or school)", scheme: "msteams"),
                 origin: "https://teams.microsoft.com", pageWidth: 760),
        ]
    }

    private static func open(_ caption: String, _ kind: BrowserPromptKind, origin: String, pageWidth: CGFloat,
                             popup: Bool = false) -> NSWindow {
        let content = ExternalAppSceneBackdrop()
        let label = content.caption
        label.stringValue = caption
        let page = content.page
        let bar = PromptBarView()
        bar.show(BrowserPrompt(kind: kind, origin: origin) { _ in })
        for view in [label, page] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        bar.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(bar)
        let inset = BrowserMetrics.overlayInset
        // A popup's presenter keeps 8 pt from the page's edges; a tab's page bars keep the overlay inset.
        let edge: CGFloat = popup ? 8 : inset
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: pageWidth + inset * 2),
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: inset),
            page.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            page.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            page.topAnchor.constraint(equalTo: label.bottomAnchor, constant: inset),
            page.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -inset),
            bar.topAnchor.constraint(equalTo: page.topAnchor, constant: edge),
            bar.centerXAnchor.constraint(equalTo: page.centerXAnchor),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: page.leadingAnchor, constant: edge),
            page.bottomAnchor.constraint(greaterThanOrEqualTo: bar.bottomAnchor, constant: edge * 4),
        ])
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Open in app: \(caption)"
        window.isReleasedWhenClosed = false
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
        window.orderFrontRegardless()
        content.layoutSubtreeIfNeeded()
        return window
    }
}

/// A scene window's ground (the theme's chrome), its caption, and a page under the bar, repainted in the window's look.
private final class ExternalAppSceneBackdrop: NSView {
    let caption = ChromeLabel(labelWithString: "")
    let page = ExternalAppScenePage()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        caption.font = BrowserMetrics.captionFont
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        performWithTheme {
            layer?.backgroundColor = Palette.chromeBackground.cgColor
            caption.textColor = Palette.textSecondary
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The page the bar floats over: the theme's window background, so the glass shows over it as it does over a page.
private final class ExternalAppScenePage: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        performWithTheme { layer?.backgroundColor = Palette.windowBackground.cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
#endif
