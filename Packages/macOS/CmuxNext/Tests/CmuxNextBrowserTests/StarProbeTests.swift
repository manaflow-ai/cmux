import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import Testing

/// Throwaway: why the bookmark star has no tint in a window that was never shown.
@MainActor @Suite(.serialized)
struct StarProbeTests {
    private func say(_ step: String, _ bar: AddressBarView, _ window: NSWindow) {
        let star = bar.starButton
        var up: [String] = []
        var view: NSView? = star
        while let v = view { up.append("\(type(of: v)) hidden=\(v.isHidden) alpha=\(v.alphaValue) \(v.frame)"); view = v.superview }
        print("STAR-PROBE \(step): tint=\(String(describing: star.shownTint)) chip=\(String(describing: bar.chip.subviews.compactMap { $0 as? NSImageView }.first?.contentTintColor)) needsDisplay=\(star.needsDisplay) "
            + "layerNeeds=\(star.layer?.needsDisplay() ?? false) state=\(star.state) visible=\(window.isVisible) occlusion=\(window.occlusionState.rawValue) screens=\(NSScreen.screens.count)")
        print("STAR-PROBE \(step) views: \(up.joined(separator: " < "))")
    }

    @Test func theStarsTint() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        let bar = AddressBarView(suggestionEngine: OmniboxSuggestionEngine())
        bar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
                                     bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
                                     bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 20)])
        bar.update(url: URL(string: "https://github.com/manaflow-ai/cmux"), security: .secure)
        bar.setBookmarkStar(.off)
        say("made", bar, window)
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        say("displayIfNeeded, never shown", bar, window)
        bar.starButton.displayIfNeeded()
        say("star displayIfNeeded", bar, window)
        window.orderFrontRegardless()
        window.displayIfNeeded()
        CATransaction.flush()
        say("ordered in", bar, window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        say("half a second later", bar, window)
        bar.starButton.updateLayer()
        say("updateLayer by hand", bar, window)
    }
}
