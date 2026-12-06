#if DEBUG
public import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextResources

/// DEBUG ONLY: the tab hover card in each of its kinds over fixture data, for the hover card
/// gallery (`debug.hover_cards {gallery}`, HoverCardGallery, the macOS tour's `hover-card` shots). No thumbnails: the
/// rows are what the gallery shows.
public struct TabHoverCardGallery {
    public init() {}
    @MainActor public static func cards(now: Date = Date()) -> [(name: String, view: NSView)] {
        var running = TabItem(id: TabID("gallery-terminal"), title: "cargo build --release", subtitle: "~/Projects/cmux",
                              icon: .symbol("terminal"), isBusy: true)
        running.hover = TabHoverFacts(kind: .terminal, activity: .running, since: now.addingTimeInterval(-12), branch: "main")
        var failed = TabItem(id: TabID("gallery-terminal-failed"), title: "swift test", subtitle: "~/Projects/cmux",
                             icon: .symbol("terminal"), status: .failure)
        failed.hover = TabHoverFacts(kind: .terminal, branch: "feat/shared-hover-card")
        var page = TabItem(id: TabID("gallery-browser"), title: "cmux docs", subtitle: "https://cmux.com/docs/getting-started",
                           icon: favicon().map(TabIcon.image) ?? .browser)
        page.hover = TabHoverFacts(kind: .browser)
        var blank = TabItem(id: TabID("gallery-blank"), title: "about:blank", subtitle: "about:blank", icon: .browser)
        blank.hover = TabHoverFacts(kind: .browser)
        var chat = TabItem(id: TabID("gallery-chat"), title: "Make the hover cards look like Codex's", subtitle: "~/Projects/cmux",
                           icon: .icon(.agentChat))
        chat.indicator = .working
        chat.hover = TabHoverFacts(kind: .agentChat, activity: .working, since: now.addingTimeInterval(-185), model: "gpt-6.1-sol")
        chat.hover.latest = "Make the tab hover cards look like Codex's: one title line, the state as a dot, and what the chat is on"
        var replied = TabItem(id: TabID("gallery-chat-idle"), title: "Remember the last settings tab", subtitle: "~/code/notes-app", icon: .icon(.agentChat))
        replied.hover = TabHoverFacts(kind: .agentChat, activity: .idle, since: now.addingTimeInterval(-1_260), model: "Opus 5.5")
        replied.hover.latest = "Done: the settings page now remembers the last tab you opened."
        var asking = TabItem(id: TabID("gallery-chat-input"), title: "Fix the flaky upload test", subtitle: "~/code/notes-app",
                             icon: .icon(.agentChat))
        asking.indicator = .waiting(kind: .permission)
        asking.hover = TabHoverFacts(kind: .agentChat, activity: .needsInput, since: now.addingTimeInterval(-40), model: "Opus 5.5")
        asking.hover.latest = "Allow Bash: git push origin fix-upload-test?"
        // CMUX-2256: the "now" line and the one button.
        var hung = page, playing = page, heavy = page
        (hung.id, playing.id, heavy.id) = (TabID("gallery-hung"), TabID("gallery-playing"), TabID("gallery-heavy"))
        (hung.hover.unresponsive, playing.audio) = (true, .playing)
        var answering = TabItem(id: TabID("gallery-answering"), title: "Plan the release notes", subtitle: "https://claude.ai/chat", icon: .browser)
        answering.applyPage(audio: nil, unresponsive: false, answering: true, answeredUnseen: false) // CMUX-2267
        answering.hover.kind = .browser
        let samples: [(TabItem, [Double], UInt64)] = [
            (running, [0.6, 1.2, 2.4, 3.1, 2.8, 3.4], 840), (failed, [], 0), (page, [0.05, 0.1, 0.02], 106), (blank, [], 0),
            (chat, [0.2, 0.3, 0.25], 46), (replied, [0.01, 0.02], 212), (asking, [0.01], 38),
            (hung, [0.98], 412), (playing, [0.2, 0.25], 180), (heavy, [0.1, 0.12], 1_840), (answering, [0.3, 0.4], 520),
        ]
        return [("Terminal running", 0), ("Terminal failed", 1), ("Browser tab", 2), ("Blank page", 3), ("Agent chat", 4),
                ("Agent chat idle", 5), ("Agent chat needs input", 6), ("Page not responding", 7), ("Page playing", 8),
                ("Heavy page in the background", 9), ("Chat site answering", 10)].map { name, index in
            let (item, cpu, megabytes) = samples[index]
            let card = TabHoverCardView()
            card.configure(.tab(item))
            card.setThumbnailVisible(false)
            for value in cpu {
                let usage = ResourceUsage(cpu: value, memoryBytes: megabytes << 20)
                card.setResources(ResourceReport(tabs: [TabResourceReport(id: item.id.rawValue, title: item.title, kind: .terminal, usage: usage,
                                                                         processCount: 1, sharedWithTabs: 0, available: true)],
                                                 total: usage, processCount: 1))
            }
            return (name, HoverCardGalleryHost(body: card, cornerRadius: Metrics.tabCornerRadius) { [weak card] in card?.applyColors() })
        }
    }

    /// A small rounded-square favicon in the cmux blue, drawn here (no network in a gallery).
    private static func favicon() -> TabImage? {
        let side = 32
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 0.22, green: 0.45, blue: 0.95, alpha: 1))
        context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: side, height: side), cornerWidth: Metrics.insetCornerRadius, cornerHeight: Metrics.insetCornerRadius, transform: nil))
        context.fillPath()
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 9, y: 9, width: 14, height: 14))
        return context.makeImage().map(TabImage.init)
    }
}
#endif
