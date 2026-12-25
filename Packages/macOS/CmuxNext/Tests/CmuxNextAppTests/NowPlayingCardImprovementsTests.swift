import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextDesign
@testable import CmuxNextNowPlaying
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// Covers the 4 card UX improvements:
/// 1. PiP capability gating (audio-only `<video>` hides PiP and ignores `.pictureInPicture`)
/// 2. Scrubber time interpolation, clamping, tabular time labels, drag/seek without snap-back, track-change reset
/// 3. Jump-to-source tab/pane activation from the card header (`revealButton` -> `tab.focus`)
/// 4. Left-aligned concentric artwork and non-overlapping top-right dismiss button
@MainActor @Suite(.serialized, .closesItsWindows) struct NowPlayingCardImprovementsTests {
    static let labels = SidebarNowPlaying.Labels(
        play: "Play", pause: "Pause", previous: "Previous Track", next: "Next Track",
        pictureInPicture: "Picture in Picture", exitPictureInPicture: "Exit Picture in Picture",
        reveal: "Go to Tab")

    static func sampleTrack(title: String = "day by day", artist: String = "gothcandy",
                            site: String = "music.youtube.com", position: TimeInterval = 60,
                            duration: TimeInterval = 240, playing: Bool = true,
                            canPip: Bool = false, canReveal: Bool = true,
                            positionDate: Date = Date()) -> SidebarNowPlaying {
        SidebarNowPlaying(
            title: title, artist: artist, artwork: NowPlayingCardTests.artwork(),
            isPlaying: playing, position: position, duration: duration, rate: 1,
            positionDate: positionDate, canPrevious: true, canNext: true,
            site: site, canPictureInPicture: canPip, isPictureInPicture: false,
            canReveal: canReveal, labels: labels)
    }

    static func makeCard(_ track: SidebarNowPlaying) -> (SidebarNowPlayingCardView, NSWindow) {
        _ = NSApplication.shared
        let height = SidebarNowPlayingCardView.height(for: track)
        let card = SidebarNowPlayingCardView(frame: NSRect(x: 0, y: 0, width: Metrics.sidebarWidth, height: height))
        let window = NSWindow(contentRect: card.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = card
        window.orderFrontRegardless()
        card.configure(track)
        card.isHidden = false
        card.layoutSubtreeIfNeeded()
        return (card, window)
    }

    @Test func artworkIsOnTheLeftConcentricAndNeverOverlappedByDismissButton() throws {
        let track = Self.sampleTrack()
        let (card, window) = Self.makeCard(track)
        defer { window.close() }
        card.setHovered(true)
        card.layoutSubtreeIfNeeded()

        #expect(!card.artworkView.isHidden && !card.artworkView.frame.isEmpty)
        #expect(card.artworkView.frame.minX < card.titleLabel.frame.minX,
                "artwork \(card.artworkView.frame) must be to the left of title \(card.titleLabel.frame)")
        #expect(card.artworkView.frame.maxX <= card.titleLabel.frame.minX,
                "artwork \(card.artworkView.frame) overlaps title \(card.titleLabel.frame)")
        #expect(card.artworkView.frame.maxX <= card.siteLabel.frame.minX,
                "artwork \(card.artworkView.frame) overlaps site \(card.siteLabel.frame)")
        #expect(!card.closeButton.frame.intersects(card.artworkView.frame),
                "dismiss button \(card.closeButton.frame) overlaps artwork \(card.artworkView.frame)")
        #expect(!card.closeButton.frame.intersects(card.siteLabel.frame),
                "dismiss button \(card.closeButton.frame) overlaps site label \(card.siteLabel.frame)")
        #expect(!card.closeButton.frame.intersects(card.revealButton.frame),
                "dismiss button \(card.closeButton.frame) overlaps reveal button \(card.revealButton.frame)")
        let expectedRadius = max(Metrics.space1, card.surface.cornerRadius - Metrics.cardPadding)
        #expect(abs((card.artworkView.layer?.cornerRadius ?? 0) - expectedRadius) < 0.01,
                "artwork corner radius must be concentric with the card surface")
        #expect(card.surface.takesThemeTint, "card surface must preserve theme tint")
    }

    @Test func audioOnlySourceHidesPiPAndIgnoresPiPCommand() async {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://music.youtube.com/watch?v=1")))
        let media = BrowserMediaState(title: "day by day", artist: "gothcandy", isPlaying: true, isVideo: false, canPictureInPicture: false)
        let source = BrowserTabsNowPlaying(labels: SidebarNowPlaying.Labels(play: BrowserMediaStrings.play, pause: BrowserMediaStrings.pause, previous: BrowserMediaStrings.previous, next: BrowserMediaStrings.next, pictureInPicture: BrowserMediaStrings.pictureInPicture, exitPictureInPicture: BrowserMediaStrings.exitPictureInPicture, reveal: BrowserMediaStrings.goToTab))
        source.follow(sessions: { [NowPlayingSession(tab: tab.id, media: media)] }, tabURL: { _ in .some(tab.state.url) }, sendMedia: { _, cmd in await tab.media(cmd) }, fetchArtwork: { _, url in await tab.fetchFavicon(url) })

        #expect(source.nowPlaying?.canPictureInPicture == false)
        source.perform(.pictureInPicture)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!tab.commands.contains(.evaluate(BrowserMediaCommand.pictureInPictureScript)),
                "audio-only source must not dispatch PiP script")

        let (card, window) = Self.makeCard(Self.sampleTrack(canPip: false))
        defer { window.close() }
        #expect(card.pictureInPictureButton.isHidden && card.controlsDivider.isHidden)
    }

    @Test func clickingRevealHeaderJumpsToPlayingTab() throws {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://music.youtube.com/watch?v=1")))
        let media = BrowserMediaState(title: "day by day", artist: "gothcandy", isPlaying: true, position: 30, duration: 180)
        var revealedTab: BrowserTabID?
        let source = BrowserTabsNowPlaying(labels: SidebarNowPlaying.Labels(play: BrowserMediaStrings.play, pause: BrowserMediaStrings.pause, previous: BrowserMediaStrings.previous, next: BrowserMediaStrings.next, pictureInPicture: BrowserMediaStrings.pictureInPicture, exitPictureInPicture: BrowserMediaStrings.exitPictureInPicture, reveal: BrowserMediaStrings.goToTab))
        source.follow(sessions: { [NowPlayingSession(tab: tab.id, media: media)] }, tabURL: { _ in .some(tab.state.url) }, sendMedia: { _, cmd in await tab.media(cmd) }, fetchArtwork: { _, url in await tab.fetchFavicon(url) })
        source.onRevealTab = { revealedTab = $0 }

        let shown = try #require(source.nowPlaying)
        #expect(shown.canReveal)
        #expect(shown.site == "music.youtube.com")
        #expect(shown.labels.reveal == BrowserMediaStrings.goToTab)

        let (card, window) = Self.makeCard(shown)
        defer { window.close() }
        card.onCommand = { source.perform($0) }
        #expect(!card.revealButton.isHidden && !card.revealButton.frame.isEmpty)
        #expect(card.revealButton.toolTip == BrowserMediaStrings.goToTab)
        #expect(!card.revealIconView.isHidden)

        _ = card.revealButton.sendAction(card.revealButton.action, to: card.revealButton.target)
        #expect(revealedTab == tab.id, "clicking card header must reveal the playing tab")
    }

    @Test func scrubberFormatsClampsAndDoesNotSnapBackOnStaleHeartbeats() throws {
        #expect(SidebarNowPlayingScrubber.formatTime(0) == "0:00")
        #expect(SidebarNowPlayingScrubber.formatTime(-5) == "0:00")
        #expect(SidebarNowPlayingScrubber.formatTime(65) == "1:05")
        #expect(SidebarNowPlayingScrubber.formatTime(3723) == "1:02:03")

        let now = Date()
        let track = Self.sampleTrack(position: 60, duration: 240, playing: true, positionDate: now)
        let (card, window) = Self.makeCard(track)
        defer { window.close() }
        let scrubber = card.scrubber
        var sought: [TimeInterval] = []
        scrubber.onSeek = { sought.append($0) }

        #expect(scrubber.elapsedLabel.stringValue == "1:00")
        #expect(scrubber.durationLabel.stringValue == "4:00")

        // Drag to 75% (180s): stale heartbeat arriving mid-drag must not snap drag position back.
        let dragPoint = scrubber.convert(NSPoint(x: scrubber.bounds.width * 0.75, y: scrubber.bounds.midY), to: nil)
        let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: dragPoint, modifierFlags: [], timestamp: 0,
                                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                   clickCount: 1, pressure: 1))
        scrubber.mouseDown(with: down)
        #expect(scrubber.isDragging)
        #expect(abs(scrubber.displayedPosition() - 180) < 2)
        #expect(scrubber.elapsedLabel.stringValue == "3:00")

        let staleMidDrag = Self.sampleTrack(position: 62, duration: 240, playing: true, positionDate: Date())
        scrubber.show(staleMidDrag)
        #expect(scrubber.isDragging, "stale heartbeat must not cancel active drag")
        #expect(abs(scrubber.displayedPosition() - 180) < 2, "stale heartbeat snapped drag back to \(scrubber.displayedPosition())")

        // Commit seek on mouseUp: stale pre-seek heartbeat arriving before page confirms must not snap back.
        let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: dragPoint, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: 1))
        scrubber.mouseUp(with: up)
        #expect(!scrubber.isDragging)
        #expect(sought.count == 1 && abs(sought[0] - 180) < 2)

        let staleAfterCommit = Self.sampleTrack(position: 63, duration: 240, playing: true, positionDate: Date())
        scrubber.show(staleAfterCommit)
        #expect(abs(scrubber.displayedPosition() - 180) < 3, "stale heartbeat snapped committed seek back to \(scrubber.displayedPosition())")

        // Track change must immediately reset pending seek to the new track's position.
        let nextTrack = Self.sampleTrack(title: "next song", artist: "gothcandy", position: 5, duration: 200, playing: true, positionDate: Date())
        scrubber.show(nextTrack)
        #expect(abs(scrubber.displayedPosition() - 5) < 1, "track change did not reset scrubber to new track position")
        #expect(scrubber.durationLabel.stringValue == "3:20")
    }
}
