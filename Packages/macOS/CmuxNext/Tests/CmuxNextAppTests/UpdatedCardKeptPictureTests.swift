import AppKit
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Leo, 2026-11-28, on the relaunch after Restart to Update: "first frame is good, second frame ruins it, then the
/// settled frame is the same as the first frame so you shouldnt have torn down during second frame". The relaunch
/// bench saw the sidebar's Updated card appear about half a second after the first frame: its page stayed clear
/// until it reported its words. The card now draws its kept picture in its first frame, with its page's view
/// already drawn over it, and the page takes over in place: no view shows, hides, appears or moves.
@MainActor
@Suite(.serialized)
struct UpdatedCardKeptPictureTests {
    final class FakeIsland: SidebarSurfaceIsland {
        let view = NSView()
        var contentHeight: CGFloat = 0
        var contentSettled = false
        var nativeCardSurface = false
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        func close() {}
        func report(height: CGFloat) {
            (contentHeight, contentSettled) = (height, true)
            onHeightChange?()
        }
    }

    final class FakeSurfaces: SidebarUpdateSurfaces {
        var islands: [FakeIsland] = []
        func island(_ kind: SidebarUpdateSurfaceKind) -> any SidebarSurfaceIsland {
            let island = FakeIsland()
            islands.append(island)
            return island
        }
    }

    static let card = SidebarUpdatedCard(title: "Updated to 1.0.0", whatsNewTitle: "See What's New", dismissLabel: "Close")
    static let size = NSSize(width: 216, height: 66)

    /// A clear-cornered picture of `size` points at 2x.
    static func picture(_ size: NSSize) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: Int(size.width) * 2, height: Int(size.height) * 2, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 0.6))
        context.fill(CGRect(x: 4, y: 4, width: size.width * 2 - 8, height: size.height * 2 - 8))
        return try #require(context.makeImage())
    }

    static func host(_ defaults: UserDefaults) -> (SidebarUpdatedCardHost, FakeSurfaces) {
        _ = NSApplication.shared
        let host = SidebarUpdatedCardHost(frame: NSRect(origin: .zero, size: size))
        host.pictures = SidebarUpdatedCardPicture(defaults: defaults)
        host.anchor = .bottom
        let surfaces = FakeSurfaces()
        host.configure(card)
        host.surfaces = surfaces
        return (host, surfaces)
    }

    /// The views a frame draws: name, frame, shown (the relaunch recorder's `WindowViewGeometry` reads the same).
    static func drawn(_ host: NSView) -> [String] {
        var out: [String] = []
        func walk(_ view: NSView, shown: Bool) {
            let on = shown && !view.isHidden && view.alphaValue > 0.01
            out.append("\(type(of: view)) \(view.frame) \(on)")
            view.subviews.forEach { walk($0, shown: on) }
        }
        walk(host, shown: true)
        return out
    }

    @Test func theKeptPictureIsTheFirstFrameAndThePageTakesOverWithNoViewChange() throws {
        let suite = "UpdatedCardKeptPictureTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (host, surfaces) = Self.host(defaults)
        let key = try #require(host.pictureKey)
        // Kept by the last run.
        host.pictures.save(try Self.picture(Self.size), for: key)

        host.layoutSubtreeIfNeeded()
        host.layout()
        #expect(host.showsPicture, "the first frame draws the kept picture")
        #expect(host.pictureLayer.contents != nil)
        #expect(host.pictureLayer.frame.size == Self.size)
        let first = Self.drawn(host)
        let island = try #require(surfaces.islands.last)
        #expect(island.view.alphaValue == 1, "the page's view is drawn from the first frame, under no later show")

        island.report(height: Self.size.height)
        host.layoutSubtreeIfNeeded()
        host.layout()
        #expect(!host.showsPicture, "the page took over")
        #expect(host.pictureLayer.contents == nil)
        #expect(Self.drawn(host) == first, "a view showed, hid or moved when the page took over")
    }

    @Test func theCompactSurfaceFollowsWidthBeforeAnotherPageReport() throws {
        let suite = "UpdatedCardKeptPictureTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (host, surfaces) = Self.host(defaults)
        let key = try #require(host.pictureKey)
        let png = try #require(Self.picture(Self.size).pngData())
        host.pictures.save(png: png, for: key, needsSurface: true)
        host.layout()
        #expect(host.showsPicture)
        #expect(!host.nativeCardSurface.isHidden)
        #expect(host.nativeCardSurface.frame == host.cardRect)

        let island = try #require(surfaces.islands.last)
        island.nativeCardSurface = true
        island.report(height: Self.size.height)
        let widths: [CGFloat] = [300, 185, 245]
        for width in widths {
            host.setFrameSize(NSSize(width: width, height: Self.size.height))
            host.layoutSubtreeIfNeeded()
            #expect(host.nativeCardSurface.frame.width == width)
            #expect(!host.nativeCardSurface.isHidden)
            #expect(host.glass.isHidden)
        }
        #expect(!host.showsPicture)
    }

    /// Another look (other words, width or appearance) draws no picture: the card waits for its page as before.
    @Test func aPictureOfAnotherLookIsNotDrawn() throws {
        let suite = "UpdatedCardKeptPictureTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (host, surfaces) = Self.host(defaults)
        var other = try #require(host.pictureKey)
        other.title = "Updated to 0.9.0"
        host.pictures.save(try Self.picture(Self.size), for: other)
        host.layout()
        #expect(!host.showsPicture)
        #expect(try #require(surfaces.islands.last).view.alphaValue == 0)
    }

    @Test func onlyAPictureWithClearCornersIsKept() throws {
        #expect(SidebarUpdatedCardHost.keepsClearCorners(try Self.picture(Self.size)))
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        #expect(!SidebarUpdatedCardHost.keepsClearCorners(try #require(context.makeImage())))
    }
}
