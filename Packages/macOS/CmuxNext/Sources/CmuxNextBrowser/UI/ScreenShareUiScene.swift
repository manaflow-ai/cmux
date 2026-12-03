#if DEBUG
public import AppKit
import CmuxNextDesign

/// DEBUG ONLY: the UI shell's Screen Sharing helper scenes (Prototypes/UiLayerHost `cmux-ui-browser --shoot DIR --scene
/// screen-share-picker,screen-share-grant,page-location,page-camera-mic`): every state of the screen-share picker, of
/// the helper's grant notice, of a page's location read by the helper and of a page's camera and microphone opened by
/// it, in the real prompt bar (``PromptBarView``), one window per state, captioned.
@MainActor
public struct ScreenShareUiScene {
    public init() {}

    static let helper = "cmux NIGHTLY Helper"
    static let origin = "meet.example.com"

    /// Opens the scene `name`'s windows (`screen-share-picker`, `screen-share-grant`, `page-location`,
    /// `page-camera-mic`) and returns what the caller keeps alive for the shot.
    public static func show(_ name: String) -> [AnyObject] {
        switch name {
        case "screen-share-picker": picker()
        case "screen-share-grant": grant()
        case "page-location": location()
        case "page-camera-mic": cameraAndMicrophone()
        default: []
        }
    }

    private static func picker() -> [AnyObject] {
        let three = [sources[0], sources[1], sources[2]]
        let longTitle = sources.last.map { [sources[0], $0] } ?? []
        return [
            open("One display", .screenShareSources(helper: helper, sources: Array(sources.prefix(1)), justGranted: false)),
            open("Three sources", .screenShareSources(helper: helper, sources: three, justGranted: false)),
            open("Many sources (\(sources.count)): it scrolls", .screenShareSources(helper: helper, sources: sources, justGranted: false)),
            open("A long window title", .screenShareSources(helper: helper, sources: longTitle, justGranted: false)),
            open("Right after the helper's grant", .screenShareSources(helper: helper, sources: three, justGranted: true)),
        ]
    }

    private static func grant() -> [AnyObject] {
        [
            open("Before macOS asks", .helperCaptureOff(helper: helper, stage: .ask)),
            open("Before the grant", .helperCaptureOff(helper: helper, stage: .needed)),
            open("Back in cmux, still off", .helperCaptureOff(helper: helper, stage: .stillOff)),
            open("After the grant", .screenShareSources(helper: helper, sources: [sources[0], sources[1], sources[2]], justGranted: true)),
            open("The helper did not start", .helperCaptureOff(helper: helper, stage: .notRunning)),
        ]
    }

    /// A page's location: cmux's question (unchanged), then each notice the helper's worker can lead to.
    private static func location() -> [AnyObject] {
        [
            open("The page asks", .permission(.location), origin: mapsOrigin, title: "Location"),
            open("Location Services off for the helper", .helperLocationOff(helper: helper, reason: .denied), origin: mapsOrigin,
                 title: "Location"),
            open("Location Services off on this Mac", .helperLocationOff(helper: helper, reason: .servicesOff), origin: mapsOrigin,
                 title: "Location"),
            open("The helper did not start", .helperLocationOff(helper: helper, reason: .notRunning), origin: mapsOrigin,
                 title: "Location"),
        ]
    }

    /// A page's camera and microphone: cmux's question (unchanged), then each notice the helper's worker can lead to,
    /// for the camera, the microphone and both.
    private static func cameraAndMicrophone() -> [AnyObject] {
        let title = "Camera and microphone"
        var windows: [AnyObject] = [
            open("The page asks for the camera", .permission(.camera), title: title),
            open("The page asks for the microphone", .permission(.microphone), title: title),
            open("The page asks for both", .permission(.cameraAndMicrophone), title: title),
        ]
        let devices: [(String, BrowserHelperDevice)] = [("Camera", .camera), ("Microphone", .microphone),
                                                        ("Camera and microphone", .cameraAndMicrophone)]
        for (name, device) in devices {
            windows.append(open("\(name) off for the helper", .helperDeviceOff(helper: helper, device: device, reason: .denied), title: title))
        }
        for (name, device) in devices {
            windows.append(open("\(name): the helper did not start", .helperDeviceOff(helper: helper, device: device, reason: .notRunning),
                                title: title))
        }
        return windows
    }

    static let mapsOrigin = "maps.example.com"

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

    private static func open(_ caption: String, _ kind: BrowserPromptKind, origin: String = ScreenShareUiScene.origin,
                             title: String = "Screen share") -> NSWindow {
        let content = SceneBackdrop()
        let label = content.caption
        label.stringValue = caption
        let bar = PromptBarView()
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
        window.title = "\(title): \(caption)"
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
