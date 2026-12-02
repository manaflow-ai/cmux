#if DEBUG
public import AppKit
import CmuxNextDesign

/// DEBUG ONLY: the UI shell's screen-share scenes (Prototypes/UiLayerHost `cmux-ui-browser --shoot DIR --scene
/// screen-share-picker-menu,...`): every state of the screen-share picker and of the Screen Sharing helper's grant
/// notice in the real prompt bar (``PromptBarView``), each look of each (``ScreenShareDesign``) in its own scene,
/// one window per state, captioned. The pictures posted to https://github.com/manaflow-ai/cmux/issues/13742 for the
/// pick between the looks come from these.
@MainActor
public struct ScreenShareUiScene {
    public init() {}

    static let helper = "cmux NIGHTLY Helper"
    static let origin = "meet.example.com"

    /// Opens the scene `name`'s windows (`screen-share-picker-menu`, `-picker-list`, `-grant-settings`, `-grant-ask`) and
    /// returns what the caller keeps alive for the shot.
    public static func show(_ name: String) -> [AnyObject] {
        switch name {
        case "screen-share-picker-menu": picker(.menu)
        case "screen-share-picker-list": picker(.list)
        case "screen-share-grant-settings": grant(.settings)
        case "screen-share-grant-ask": grant(.ask)
        default: []
        }
    }

    private static func picker(_ style: ScreenShareDesign.Picker) -> [AnyObject] {
        let design = ScreenShareDesign(picker: style)
        let look = style == .menu ? "Picker A, menu" : "Picker B, list"
        return [
            open("\(look): one display", .screenShareSources(helper: helper, sources: Array(sources.prefix(1)), justGranted: false), design),
            open("\(look): three sources", .screenShareSources(helper: helper, sources: [sources[0], sources[1], sources[2]], justGranted: false),
                 design),
            open("\(look): many sources (\(sources.count))", .screenShareSources(helper: helper, sources: sources, justGranted: false), design),
            open("\(look): right after the helper's grant", .screenShareSources(helper: helper, sources: [sources[0], sources[1], sources[2]],
                                                                               justGranted: true), design),
        ]
    }

    private static func grant(_ grant: ScreenShareDesign.Grant) -> [AnyObject] {
        let design = ScreenShareDesign(grant: grant)
        let look = grant == .settings ? "Notice A, Settings" : "Notice B, Ask"
        var windows: [AnyObject] = []
        if grant == .ask {
            windows.append(open("\(look): before macOS asks", .helperCaptureOff(helper: helper, stage: .ask), design))
        }
        windows += [
            open("\(look): before the grant", .helperCaptureOff(helper: helper, stage: .needed), design),
            open("\(look): back in cmux, still off", .helperCaptureOff(helper: helper, stage: .stillOff), design),
            open("\(look): after the grant", .screenShareSources(helper: helper, sources: [sources[0], sources[1], sources[2]], justGranted: true),
                 design),
            open("\(look): the helper did not start", .helperCaptureOff(helper: helper, stage: .notRunning), design),
        ]
        return windows
    }

    /// Two displays, then windows of other apps, as the worker lists them.
    private static let sources: [BrowserCaptureSource] = {
        var list = [
            BrowserCaptureSource(id: "display:1", kind: .display, title: "", width: 3024, height: 1964, isMain: true),
            BrowserCaptureSource(id: "display:2", kind: .display, title: "", width: 3840, height: 2160),
        ]
        let titles = ["Q4 planning notes", "Design review: onboarding", "Terminal: zsh", "Inbox (3)", "Budget 2027.numbers",
                      "Release checklist", "Untitled drawing", "Standup agenda", "Customer interview, Dec 1",
                      "A very long window title that runs past the width of the prompt bar and has to be cut short"]
        for (index, title) in titles.enumerated() {
            list.append(BrowserCaptureSource(id: "window:\(100 + index)", kind: .window, title: title, width: 1440, height: 900))
        }
        return list
    }()

    private static func open(_ caption: String, _ kind: BrowserPromptKind, _ design: ScreenShareDesign) -> NSWindow {
        let content = SceneBackdrop()
        let label = content.caption
        label.stringValue = caption
        let bar = PromptBarView()
        bar.screenShareDesign = design
        bar.show(BrowserPrompt(kind: kind, origin: origin) { _ in })
        for view in [label, bar] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        let inset = BrowserMetrics.overlayInset
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: BrowserMetrics.promptMaxWidth + inset * 2),
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: inset),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            bar.topAnchor.constraint(equalTo: label.bottomAnchor, constant: inset),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -inset),
        ])
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Screen share: \(caption)"
        window.isReleasedWhenClosed = false
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
        window.orderFrontRegardless()
        content.layoutSubtreeIfNeeded()
        return window
    }
}

/// A scene window's ground (the theme's chrome) and caption, repainted in the window's look.
private final class SceneBackdrop: NSView {
    let caption = ChromeLabel(labelWithString: "")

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
#endif
