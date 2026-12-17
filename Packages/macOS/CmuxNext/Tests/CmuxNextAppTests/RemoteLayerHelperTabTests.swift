import AppKit
@testable import CmuxNextApp
import CmuxNextIcons
import CmuxNextTabs
import Foundation
import Testing

/// What the App wires for any-content panes before its first frame: the provider the control socket reads its
/// untrusted helper processes from, and the icon of a helper tab with none of its own.
@MainActor @Suite(.serialized, .closesItsWindows)
struct RemoteLayerHelperTabTests {
    /// The control socket refuses the helpers cmux started, and all they start (PROTOCOL.md, "Isolation and safety").
    /// `AppControl.start` takes that set once, from the any-content pane provider, when it starts the socket: a
    /// provider registered only by the deferred binder (after the first frame) would not be there yet, and the socket
    /// would refuse no helper, with nothing to say so. So the launch binder registers it before any deferred work.
    @Test func theHelperProviderIsRegisteredBeforeDeferredBinding() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services, deferring: true)
        let provider = try #require(services.pages.provider(.remoteLayer) as? RemoteLayerPageService,
                                    "the launch binder registers the any-content pane provider; AppControl.start reads its helpers")
        // What AppControl.start captures for the socket's `untrustedProcesses`: this provider's running helpers.
        let helpers = (services.pages.provider(.remoteLayer) as? RemoteLayerPageService)?.panes.helpers
        #expect(helpers === provider.panes.helpers)
        #expect(helpers?.current == [])
    }

    /// A helper tab with no icon of its own drew the dashed `square.on.square.dashed` symbol at text size in the
    /// tab's ink: thin strokes, faint on a light strip. It shows the pack's app icon instead, which fills the icon
    /// box and takes the same ink, as an app's page does; a helper app's own icon still wins.
    @Test func aHelperTabWithNoIconShowsThePacksAppIcon() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        RemoteLayerPageService.bind(services)
        let provider = try #require(services.pages.provider(.remoteLayer) as? RemoteLayerPageService)
        #expect(InternalPageTabStore.tabIcon(provider, key: nil) == .icon(.appGeneric))
        #expect(InternalPageTabStore.tabIcon(provider, key: "remote-layer:none") == .icon(.appGeneric), "a tab whose helper has no icon")
        // In the ink of an unselected tab on a light strip and on a dark one, the icon covers more of its box than the
        // dashed symbol did (ink summed over the 16-point box at 2x).
        for ink in [NSColor(white: 0.35, alpha: 1), NSColor(white: 0.75, alpha: 1)] {
            let icon = try #require(CGImage.icon(.appGeneric, size: 16, scale: 2, tint: ink.cgColor), "the pack draws the app icon")
            let dashed = try #require(Self.symbol("square.on.square.dashed", ink: ink))
            #expect(Self.coverage(icon) > Self.coverage(dashed), "ink \(ink.whiteComponent): \(Self.coverage(icon)) vs \(Self.coverage(dashed))")
            #expect(Self.coverage(icon) > 0.1, "the icon reads at tab size: \(Self.coverage(icon))")
        }
    }

    /// The dashed symbol as the tab strip drew it: text size (12 points) in a 16-point box at 2x, in `ink`.
    static func symbol(_ name: String, ink: NSColor) -> CGImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular).applying(NSImage.SymbolConfiguration(paletteColors: [ink]))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config),
              let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: 2, y: 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let size = symbol.size, ratio = min(16 / size.width, 16 / size.height, 1)
        symbol.draw(in: CGRect(x: (16 - size.width * ratio) / 2, y: (16 - size.height * ratio) / 2, width: size.width * ratio, height: size.height * ratio))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// The share of `image`'s box its ink covers: its alpha, averaged over every pixel.
    static func coverage(_ image: CGImage) -> Double {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let alpha = stride(from: 3, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1]) }
        return Double(alpha) / Double(255 * width * height)
    }
}
