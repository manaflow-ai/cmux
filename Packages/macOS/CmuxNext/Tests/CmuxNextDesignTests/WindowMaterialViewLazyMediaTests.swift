import AppKit
import AVFoundation
import CoreImage
import CmuxNextDesignTokens
@testable import CmuxNextDesign
import Foundation
import Testing

@MainActor @Suite struct WindowMaterialViewLazyMediaTests {
    @Test func opaqueStillAndGlassBackdropsDoNotMaterializeMediaViewsOrMetalShaders() {
        let store = BackdropImageStore(maxPixelSize: 64)
        #expect(!store.hasInitializedShaders)
        let view = WindowMaterialView(frame: NSRect(x: 0, y: 0, width: 400, height: 300),
                                      images: store, videos: BackdropVideoPlayers())
        #expect(!view.hasMaterializedVideoView)
        #expect(!view.hasMaterializedLiveView)
        #expect(!view.hasMaterializedShaderView)
        #expect(!store.hasInitializedShaders)
        #expect(view.liveArtClip.subviews.isEmpty)

        // Opaque, glass, and still art with blur and badge updates keep all three media views nil.
        var input = ThemeInput.ghosttyDefault
        view.apply(WindowBackdrop(ThemeTokens.derive(from: input)), tint: .black)
        input.backgroundBlur = 20
        view.apply(WindowBackdrop(ThemeTokens.derive(from: input), selection: .art(.vanGoghStarryNight)), tint: .black)
        let badge = LiveWallpaperBadgeIdentity(name: "Ada Lovelace")
        view.setLiveBadgeIdentity(badge)
        #expect(view.liveDebugState.isEmpty)
        #expect(!view.hasMaterializedVideoView)
        #expect(!view.hasMaterializedLiveView)
        #expect(!view.hasMaterializedShaderView)
        #expect(!store.hasInitializedShaders)
    }

    @Test func lazyMaterializationPreservesStateZOrderBlurFitAndBadgeIdentity() {
        let store = BackdropImageStore(maxPixelSize: 64)
        let view = WindowMaterialView(frame: NSRect(x: 0, y: 0, width: 400, height: 300),
                                      images: store, videos: BackdropVideoPlayers())
        var input = ThemeInput.ghosttyDefault
        input.backgroundBlur = 20
        view.apply(WindowBackdrop(ThemeTokens.derive(from: input), selection: .art(.vanGoghStarryNight)), tint: .black)
        view.applyArtFit(DesktopShown(path: "/tmp/test-wallpaper.png", fit: .fit, fill: [0.2, 0.3, 0.4]))
        let badge = LiveWallpaperBadgeIdentity(name: "Grace Hopper")
        view.setLiveBadgeIdentity(badge)

        // Materialize in reverse order (shader -> live -> video) and verify z-order and state match eager init.
        let shader = view.shaderView
        #expect(view.hasMaterializedShaderView)
        #expect(view.hasMaterializedVideoView, "shader sight wiring materializes videoView when shader is created")
        #expect(!view.hasMaterializedLiveView)
        #expect(store.hasInitializedShaders)

        let live = view.liveView
        #expect(view.hasMaterializedLiveView)
        #expect(live.badgeIdentity == badge)

        let video = view.videoView
        #expect(video.playerLayer.videoGravity == .resizeAspect)
        #expect(view.liveArtClip.subviews.count == 3)
        #expect(view.liveArtClip.subviews[0] === video)
        #expect(view.liveArtClip.subviews[1] === live)
        #expect(view.liveArtClip.subviews[2] === shader)

        let expectedFrame = view.liveArtClip.bounds.insetBy(dx: -60, dy: -60)
        for media in [video as NSView, live as NSView, shader as NSView] {
            #expect(media.frame == expectedFrame)
            let names = (media.layer?.filters as? [CIFilter])?.map(\.name) ?? []
            #expect(names == ["CIGaussianBlur"])
            #expect(media.layer?.opacity == Float(view.artView.layer?.opacity ?? 1))
        }
    }

    @Test func adversarialChurnBetweenOpaqueArtShaderAndLive() {
        let store = BackdropImageStore(maxPixelSize: 64)
        let view = WindowMaterialView(frame: NSRect(x: 0, y: 0, width: 500, height: 350),
                                      images: store, videos: BackdropVideoPlayers())
        let tokens = ThemeTokens.derive(from: ThemeInput.ghosttyDefault)

        // Rapid switching among opaque and still art never touches Metal or AVPlayerLayer.
        for _ in 0..<25 {
            view.apply(WindowBackdrop(tokens), tint: .black)
            view.apply(WindowBackdrop(tokens, selection: .art(.vanGoghStarryNight)), tint: .darkGray)
        }
        #expect(!view.hasMaterializedVideoView && !view.hasMaterializedLiveView && !view.hasMaterializedShaderView)
        #expect(!store.hasInitializedShaders)

        // Applying a shader selection materializes shaderView (and its sight videoView) on demand, not liveView.
        if let firstShader = BackdropShader.allCases.first {
            view.apply(WindowBackdrop(tokens, selection: .shader(firstShader)), tint: .black)
            #expect(view.hasMaterializedShaderView)
            #expect(!view.hasMaterializedLiveView)
            #expect(store.hasInitializedShaders)
            // Switching back to opaque hides shader cleanly without crashing.
            view.apply(WindowBackdrop(tokens), tint: .black)
            #expect(view.shaderView.shader == nil)
        }

        // Updating badge after liveView is materialized still propagates immediately.
        let beforeBadge = LiveWallpaperBadgeIdentity(name: "Before")
        view.setLiveBadgeIdentity(beforeBadge)
        #expect(view.liveView.badgeIdentity == beforeBadge)
        let afterBadge = LiveWallpaperBadgeIdentity(name: "After")
        view.setLiveBadgeIdentity(afterBadge)
        #expect(view.liveView.badgeIdentity == afterBadge)
    }

    @Test func benchmarkLazyVsEagerWindowMaterialViewCreation() {
        let count = 40
        let frame = NSRect(x: 0, y: 0, width: 1100, height: 720)
        let clock = ContinuousClock()

        let lazyStore = BackdropImageStore(maxPixelSize: 64)
        let lazyVideos = BackdropVideoPlayers()
        let lazyElapsed = clock.measure {
            var views: [WindowMaterialView] = []
            views.reserveCapacity(count)
            for _ in 0..<count {
                let v = WindowMaterialView(frame: frame, images: lazyStore, videos: lazyVideos)
                v.setLiveBadgeIdentity(LiveWallpaperBadgeIdentity(name: "Benchmark User"))
                views.append(v)
            }
            #expect(views.count == count)
            #expect(!lazyStore.hasInitializedShaders)
            #expect(views.allSatisfy { !$0.hasMaterializedVideoView && !$0.hasMaterializedLiveView && !$0.hasMaterializedShaderView })
        }

        // Same-harness eager baseline: mirrors prior init that constructed all 3 media views + Metal shader renderer.
        let eagerStore = BackdropImageStore(maxPixelSize: 64)
        let eagerVideos = BackdropVideoPlayers()
        let eagerElapsed = clock.measure {
            var views: [WindowMaterialView] = []
            views.reserveCapacity(count)
            for _ in 0..<count {
                let v = WindowMaterialView(frame: frame, images: eagerStore, videos: eagerVideos)
                _ = v.videoView
                _ = v.liveView
                _ = v.shaderView
                v.liveView.badgeIdentity = LiveWallpaperBadgeIdentity(name: "Benchmark User")
                views.append(v)
            }
            #expect(views.count == count)
            #expect(eagerStore.hasInitializedShaders)
        }

        let toMs: (Duration) -> Double = { Double($0.components.seconds) * 1000.0 + Double($0.components.attoseconds) / 1e15 }
        let lazyMs = toMs(lazyElapsed)
        let eagerMs = toMs(eagerElapsed)
        let speedup = eagerMs / max(lazyMs, 0.0001)
        print(String(format: "BENCH WindowMaterialViewLazyMedia(n=%d): eager=%.3fms lazy=%.3fms speedup=%.2fx", count, eagerMs, lazyMs, speedup))
        #expect(lazyMs <= eagerMs)
    }
}
