import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import QuartzCore
import Testing

/// Window Opacity (how much of the desktop the window hides) and Picture Opacity (how strongly the
/// background picture or video shows over the theme color) are applied apart (Lawrence,
/// 2026-12-06). Before, one value was both: over a picture `appearance.backgroundOpacity` became
/// the tint over it (5440fb91) and the picture always hid the desktop, so a person could not see
/// their desktop through a window with a picture, nor make the picture stronger without making a
/// picture-less window more see-through.
@MainActor struct WindowAndPictureOpacityTests {
    private let tokens = ThemeTokens.derive(from: .ghosttyDefault)
    private let art = BackdropSelection.art(.vanGoghStarryNight)

    private func backdrop(window: Double?, picture: Double?, reduce: Bool = false) -> WindowBackdrop {
        WindowBackdrop(tokens, reduceTransparency: reduce, selection: art, tintOpacity: picture.map { 1 - $0 }, windowOpacity: window)
    }

    @Test func eachOpacityMovesOnlyWhatItNames() throws {
        for window in [0.3, 0.6, 0.9, 1.0] {
            for picture in [0.1, 0.4, 0.8] {
                let drawn = backdrop(window: window, picture: picture)
                #expect(abs(drawn.windowOpacity - window) < 0.0001, "window \(window) picture \(picture): \(drawn.windowOpacity)")
                #expect(abs((drawn.pictureOpacity ?? -1) - picture) < 0.0001, "window \(window) picture \(picture): \(String(describing: drawn.pictureOpacity))")
            }
        }
        // Picture Opacity alone never lets the desktop through; Window Opacity alone never veils the picture more.
        #expect(backdrop(window: nil, picture: 0.9).windowOpacity == 1)
        #expect(backdrop(window: nil, picture: 0.2).windowOpacity == 1)
        let theme = try #require(backdrop(window: nil, picture: nil).pictureOpacity)
        #expect(abs((backdrop(window: 0.5, picture: nil).pictureOpacity ?? 0) - theme) < 0.0001)
    }

    /// A window that hides nothing still knows its picture's strength, so Settings' unset Picture
    /// Opacity slider sits where the picture is (it read 100% at Window Opacity 0).
    @Test func pictureOpacityReadsTheSameAtWindowOpacityZero() {
        #expect(abs((backdrop(window: 0, picture: 0.4).pictureOpacity ?? -1) - 0.4) < 0.0001)
        #expect(backdrop(window: 0, picture: 0.4).windowOpacity == 0)
    }

    /// Settings' unset sliders rest at a whole percent: a theme's derived tint (0.59996 over the
    /// dark default) made the unset Picture Opacity read "40.004 %" (GUI host, 2026-12-07).
    @Test func shownOpacitiesAreWholePercents() throws {
        let scope = ThemeScope(level: .room)
        scope.setBackdropSelection(art)
        scope.setWindowBackdropTint(0.59996)
        for window in [nil, 0.6, 0.333] as [Double?] {
            scope.setBackdropWindowOpacity(window)
            let picture = try #require(scope.shownPictureOpacity)
            for (name, value) in [("picture", picture), ("window", scope.shownWindowOpacity)] {
                #expect(abs(value * 100 - (value * 100).rounded()) < 1e-9, "window \(String(describing: window)): \(name) \(value)")
            }
        }
        scope.setBackdropWindowOpacity(0.6)
        #expect(scope.shownPictureOpacity == 0.4)
    }

    /// The window opacity a scope sets reaches its descendants and nothing else: a scope of its own
    /// (a test's, a room's) never changes the app's (it used to live on the shared theme store).
    @Test func windowOpacityIsTheScopesAndItsDescendants() {
        let app = ThemeScope.app.backdropWindowOpacity
        let parent = ThemeScope(level: .room), child = ThemeScope(level: .room, parent: parent), other = ThemeScope(level: .room)
        parent.setBackdropWindowOpacity(0.5)
        #expect(child.backdropWindowOpacity == 0.5)
        #expect(other.backdropWindowOpacity == app && ThemeScope.app.backdropWindowOpacity == app)
        child.setBackdropWindowOpacity(0.8)
        #expect(child.backdropWindowOpacity == 0.8 && parent.backdropWindowOpacity == 0.5)
        parent.setBackdropWindowOpacity(nil)
        #expect(parent.backdropWindowOpacity == app)
    }

    @Test func unsetBothDrawsTheWindowAsBefore() {
        let unset = backdrop(window: nil, picture: nil)
        let before = WindowBackdrop(tokens, selection: art)
        #expect(unset == before)
        #expect(unset.artOpacity == 1)
        #expect(unset.tintOpacity == tokens.wallpaperTintOpacity)
        // A full window opacity is the same window as none set: the picture covers the desktop.
        #expect(backdrop(window: 1, picture: 0.4) == backdrop(window: nil, picture: 0.4))
    }

    @Test func withoutAPictureWindowOpacityIsTheTint() {
        let plain = WindowBackdrop(backgroundOpacity: 0.7, backgroundBlur: 0, liquidGlass: false)
        #expect(plain.windowOpacity == 0.7)
        #expect(plain.pictureOpacity == nil)
    }

    @Test(arguments: [(0.3, 0.8), (1.0, 0.1), (0.0, 0.5)])
    func reduceTransparencyDrawsAnOpaqueWindowWithNoPicture(_ window: Double, _ picture: Double) {
        let drawn = backdrop(window: window, picture: picture, reduce: true)
        #expect(drawn.isOpaque)
        #expect(drawn.material == .opaque)
        #expect(drawn.windowOpacity == 1)
        #expect(drawn.pictureOpacity == 0)
        #expect(drawn.windowBlurRadius == 0 && drawn.artBlurRadius == 0)
    }

    /// The real backdrop view lays the two out on its layers: the picture (and a video over it) at
    /// the art's opacity, the theme tint over it at the tint's, and an opaque window hides the art.
    @Test func theBackdropViewDrawsBothOpacitiesOnItsLayers() throws {
        let view = WindowMaterialView(frame: NSRect(x: 0, y: 0, width: 200, height: 120), images: BackdropImageStore(maxPixelSize: 64))
        let drawn = backdrop(window: 0.5, picture: 0.6)
        view.apply(drawn, tint: .black)
        #expect(abs(Double(try #require(view.artView.layer).opacity) - drawn.artOpacity) < 0.0001)
        #expect(abs(Double(try #require(view.videoView.layer).opacity) - drawn.artOpacity) < 0.0001)
        let tint = try #require(view.shownTintLayer?.backgroundColor)
        #expect(abs(Double(tint.alpha) - drawn.tintOpacity) < 0.0001)
        #expect(drawn.artOpacity < 1 && drawn.tintOpacity < 0.5)

        view.apply(backdrop(window: 0.5, picture: 0.6, reduce: true), tint: .black)
        #expect(view.hidesArt)
        #expect(view.artView.isHidden)
        #expect(view.shownTintLayer == nil)
    }

    @Test func blurRadiusIsSetApartFromTheMaterialAndOpacity() {
        let frosted = WindowBackgroundOverride(opacity: 0.8, material: .frosted, blurRadius: 40)
        #expect(frosted.resolved(backgroundOpacity: 1, backgroundBlur: 0) == (0.8, 40))
        #expect(frosted.resolved(backgroundOpacity: 1, backgroundBlur: 12) == (0.8, 40))
        // Unset keeps the config's radius, or Frosted's own 20.
        #expect(WindowBackgroundOverride(material: .frosted).resolved(backgroundOpacity: 0.8, backgroundBlur: 12) == (0.8, 12))
        #expect(WindowBackgroundOverride(material: .frosted).resolved(backgroundOpacity: 0.8, backgroundBlur: 0) == (0.8, 20))
        // A frosted Ghostty config takes it too; glass and no blur ignore it.
        #expect(WindowBackgroundOverride(blurRadius: 30).resolved(backgroundOpacity: 0.8, backgroundBlur: 12) == (0.8, 30))
        #expect(WindowBackgroundOverride(material: .glass, blurRadius: 30).resolved(backgroundOpacity: 0.8, backgroundBlur: 0) == (0.8, -1))
        #expect(WindowBackgroundOverride(blurRadius: 30).resolved(backgroundOpacity: 0.8, backgroundBlur: 0) == (0.8, 0))
    }
}
