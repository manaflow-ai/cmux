#if DEBUG
public import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import Foundation

/// DEBUG ONLY: the Chief's profile sheet (``HomeChiefProfileView`` around ``HomeChiefSettingsView``) with its three
/// tabs side by side, Details · Settings · Computer, on a sample Chief (an engine that answers at once, two automations,
/// the Appearance rows the app adds), so a still capture shows the whole sheet. The UI shell's `chief-profile` scene
/// (cmux issue 74459); the sample words are DEV-only English, the sheet's own words are the product's strings.
@MainActor
public struct HomeChiefProfilePlayground {
    public init() {}
    private static let identifier = NSUserInterfaceItemIdentifier("cmux.home.chief.profile.playground")

    /// Shows the playground (one window, found by its identifier: a second call brings it front).
    public static func show() {
        if let window = NSApp.windows.first(where: { $0.identifier == identifier }) {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 24
        row.edgeInsets = NSEdgeInsets(top: 16, left: 24, bottom: 24, right: 24)
        for tab in HomeChiefProfileTab.allCases {
            let profile = profile(showing: tab)
            profile.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(profile)
            NSLayoutConstraint.activate([
                profile.widthAnchor.constraint(equalToConstant: HomeChiefSettingsView.width),
                profile.heightAnchor.constraint(equalToConstant: 780),
            ])
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: row.fittingSize), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.identifier = identifier
        window.title = "Chief Profile Playground"
        window.isReleasedWhenClosed = false
        // The sheet on the theme's own surface, as the popover draws it: with no fill the window's system
        // background showed through, light under a dark theme's white ink (the shots read white on light grey).
        let backdrop = Backdrop()
        row.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: backdrop.topAnchor), row.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor), row.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
        ])
        window.contentView = backdrop
        window.setContentSize(row.fittingSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private static func profile(showing tab: HomeChiefProfileTab) -> HomeChiefProfileView {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chief-profile-playground", isDirectory: true)
        let card = HomeChiefSettingsView(muxHome: home, source: SampleEngine())
        card.addAppearanceRow("Show Chief Pet", control: NSSwitch())
        let bubble = ThemedPopUpButton(frame: .zero, pullsDown: false)
        bubble.addItems(withTitles: ["iMessage", "Theme"])
        bubble.font = Typography.body
        card.addAppearanceRow("Bubble Style", control: bubble)
        let colors = NSButton(title: "", target: nil, action: nil)
        colors.bezelStyle = .rounded
        colors.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: "Chat Colors")
        card.addAppearanceRow("Chat Colors", control: colors)
        card.setName("Chief")
        card.setPrimary(true)
        let profile = HomeChiefProfileView(settings: card)
        profile.name = { "Chief" }
        profile.computerComingSoon = true
        profile.setAvatar(picture: nil, text: "🦊")
        profile.select(tab)
        return profile
    }

    /// The playground's fill: the theme's surface, again on every appearance change.
    private final class Backdrop: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            layer?.backgroundColor = performWithTheme { Palette.surfaceBackground.cgColor }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }
    }

    /// A Chief whose brain answers at once: Claude Opus 5.5 at low effort, two automations (one paused).
    private struct SampleEngine: HomeChiefEngineSource {
        var isLocal: Bool { true }
        var place: String? { nil }
        var choosesHarness: Bool { true }

        func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
            HomeChiefSnapshot(harness: "claude", model: "claude-opus-5-5", effort: "low", avatar: nil, turns: [])
        }

        func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot { try await read() }

        func automations() async throws(HomeChiefEngineError) -> [ChiefAutomation] {
            [ChiefAutomation(id: "a1", name: "PR sweep: surface ready, close merged", trigger: .schedule(cron: "*/30 * * * *"), paused: true),
             ChiefAutomation(id: "a2", name: "Morning summary", trigger: .schedule(cron: "0 9 * * *"))]
        }

        func updateAutomation(_ id: String, _ action: ChiefAutomationAction) async throws(HomeChiefEngineError) -> [ChiefAutomation] {
            try await automations()
        }
    }
}
#endif
