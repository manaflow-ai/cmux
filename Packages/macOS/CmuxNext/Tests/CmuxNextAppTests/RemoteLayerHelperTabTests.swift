import AppKit
@testable import CmuxNextApp
import CmuxNextIcons
import CmuxNextTabs
import CoreGraphics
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
        // What AppControl.start hands the socket (`helpers:`): this provider's running helpers.
        let helpers = (services.pages.provider(.remoteLayer) as? RemoteLayerPageService)?.panes.helpers
        #expect(helpers === provider.panes.helpers)
        #expect(helpers?.current == [])
    }

    /// A helper tab with no icon of its own drew the dashed `square.on.square.dashed` symbol at text size in the
    /// tab's ink: thin dashed strokes, faint on a light strip. It shows the pack's app icon instead, a whole outline
    /// that fills the icon box and takes the same ink, as an app's page does; a helper app's own icon still wins.
    @Test func aHelperTabWithNoIconShowsThePacksAppIcon() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.pages.register(RemoteLayerPageService(services: services))
        let provider = try #require(services.pages.provider(.remoteLayer) as? RemoteLayerPageService)
        #expect(InternalPageTabStore.tabIcon(provider, key: nil) == .icon(.appGeneric))
        #expect(InternalPageTabStore.tabIcon(provider, key: "remote-layer:none") == .icon(.appGeneric), "a tab whose helper has no icon")
        // The pack draws it (no fall back to a symbol), in the ink of an unselected tab on a light strip and on a dark
        // one: some pixel is the ink at full strength, and the drawing is not a speck.
        for ink in [NSColor(srgbRed: 0.35, green: 0.35, blue: 0.35, alpha: 1), NSColor(srgbRed: 0.75, green: 0.75, blue: 0.75, alpha: 1)] {
            let icon = try #require(CGImage.icon(.appGeneric, size: 16, scale: 2, tint: ink.cgColor), "the pack draws the app icon")
            let drawn = Self.ink(icon)
            #expect(drawn.strongest > 0.9, "ink \(ink.redComponent): a stroke at the ink's full strength, \(drawn.strongest)")
            #expect(drawn.coverage > 0.05, "ink \(ink.redComponent): the icon reads at tab size, \(drawn.coverage)")
        }
    }

    /// How much of `image`'s box its ink covers (its alpha, averaged over every pixel) and its strongest pixel's alpha.
    static func ink(_ image: CGImage) -> (coverage: Double, strongest: Double) {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (0, 0) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let alphas = stride(from: 3, to: pixels.count, by: 4).map { Int(pixels[$0]) }
        return (Double(alphas.reduce(0, +)) / Double(255 * width * height), Double(alphas.max() ?? 0) / 255)
    }
}
