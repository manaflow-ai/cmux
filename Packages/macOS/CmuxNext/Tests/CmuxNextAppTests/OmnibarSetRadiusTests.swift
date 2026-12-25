import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextDesignTestSupport
import Testing

/// `browser.omnibar.cornerRadius`: a corner the person sets for the address bar is the one the bar draws, at rest, with
/// the keyboard and open, and the one the list under it draws. Unset, all of them draw the tab's corner.
@MainActor @Suite(.serialized) struct OmnibarSetRadiusTests {
    private static let width: CGFloat = 400
    private static let rows: CGFloat = 164
    /// The card's reach above the bar.
    private static let reach: CGFloat = 5

    private func with(_ radius: Double?, _ body: () throws -> Void) rethrows {
        let appearance = OmnibarGlassAppearance()
        appearance.apply(glass: "off", tint: "background", tintStrength: 0.35, cornerRadius: radius, shadow: false)
        try OmnibarGlassAppearance.$scoped.withValue(appearance) { try body() }
    }

    private func bar(_ state: OmnibarPillView.State) -> OmnibarPillView {
        let bar = OmnibarPillView(frame: NSRect(x: 0, y: 0, width: Self.width, height: OmnibarStyle.barHeight))
        bar.state = state
        bar.layout()
        return bar
    }

    /// The open list under a bar, as the app places it under a tab strip.
    private func list() -> SuggestionCardView {
        let height = OmnibarStyle.barHeight
        let list = SuggestionCardView(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.rows + height + Self.reach))
        list.cardFrame = NSRect(x: 0, y: 0, width: Self.width, height: Self.rows)
        list.ringFrame = NSRect(x: 0, y: Self.rows, width: Self.width, height: height + Self.reach)
        list.ringHole = NSRect(x: 0, y: Self.rows, width: Self.width, height: height)
        list.layout()
        return list
    }

    private func top() -> OmnibarCardTopView {
        let top = OmnibarCardTopView(frame: NSRect(x: 0, y: 0, width: Self.width, height: OmnibarStyle.barHeight + Self.reach))
        top.layout()
        return top
    }

    /// Unset, small, large, and past a capsule (`"full"` is infinite).
    @Test(arguments: [nil, 2, 12, 40, .infinity] as [Double?])
    func theBarAndItsListDrawTheSetCorner(radius: Double?) {
        with(radius) {
            let height = OmnibarStyle.barHeight
            let want = radius.map { min(CGFloat($0), height / 2) } ?? OmnibarStyle.tabCornerRadius(height: height)
            let set = String(describing: radius)
            for state in [OmnibarPillView.State.idle, .editing, .card] {
                let drawn = bar(state).layer?.cornerRadius
                #expect(drawn == want, "radius \(set): the bar (\(state)) draws \(String(describing: drawn)) pt, want \(want) pt")
            }
            #expect(top().card.cornerRadius == want, "radius \(set): the card behind the open bar")
            #expect(list().card.layer?.cornerRadius == want, "radius \(set): the open list")
            #expect(list().ring.cornerRadius == want, "radius \(set): the list's ring around the bar")
        }
    }

    /// The contact sheet a fleet run returns: the bar at rest and the open bar with its list, unset and at two set corners.
    @Test func theSetCornerRendersToTheContactSheet() throws {
        var shots: [(String, CGImage)] = []
        for radius in [nil, 2, 14] as [Double?] {
            try with(radius) { shots.append((radius.map { "corner set to \(Int($0))" } ?? "unset (the tab's corner)", try render())) }
        }
        let out = ShotSheet.packageRoot.appending(path: ".build/omnibar-set-radius.png")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #require(NSBitmapImageRep(cgImage: ShotSheet.contactSheet(shots)).representation(using: .png, properties: [:])).write(to: out)
        print("omnibar-set-radius: wrote \(out.path)")
    }

    private func render() throws -> CGImage {
        let size = CGSize(width: 2 * Self.width + 72, height: 250)
        let root = NSView(frame: CGRect(origin: .zero, size: size))
        root.wantsLayer = true
        // Mid gray, so a dark bar and a light one both show their corners.
        root.layer?.backgroundColor = NSColor(white: 0.5, alpha: 1).cgColor
        let window = NSWindow(contentRect: root.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer { window.close() }
        let rest = bar(.idle), open = bar(.card), behind = top(), under = list()
        rest.setFrameOrigin(NSPoint(x: 24, y: 24 + Self.rows))
        let column = Self.width + 48
        under.setFrameOrigin(NSPoint(x: column, y: 24))
        behind.setFrameOrigin(NSPoint(x: column, y: 24 + Self.rows))
        open.setFrameOrigin(NSPoint(x: column, y: 24 + Self.rows))
        let views: [NSView] = [rest, behind, under, open]
        for view in views { root.addSubview(view) }
        root.layoutSubtreeIfNeeded()
        // Never shown, so every view is asked to draw itself.
        var waiting = views
        while let view = waiting.popLast() {
            view.displayIfNeeded()
            waiting += view.subviews
        }
        let scale: CGFloat = 2
        let context = try #require(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        root.layer?.render(in: context)
        return try #require(context.makeImage())
    }
}
