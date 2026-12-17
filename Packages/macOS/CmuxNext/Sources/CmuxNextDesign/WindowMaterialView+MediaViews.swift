public import AppKit
import AVFoundation
import CoreImage
public import CmuxNextDesignTokens

/// Lazy video, live, and living-shader backdrop layers: created only when a wallpaper actually uses
/// them (or a caller asks for the view directly), avoiding eager `AVPlayerLayer`, `CAMetalLayer`,
/// and Metal device setup during launch and window creation for solid/still/glass backdrops.
extension WindowMaterialView {
    /// A video wallpaper over the art (its poster), playing while seen (``BackdropVideoView``).
    public var videoView: BackdropVideoView {
        if let existing = _videoView { return existing }
        let view = BackdropVideoView(frame: liveMediaFrame(), players: videos)
        _videoView = view
        mountMediaView(view, below: _liveView ?? _shaderView)
        if let fill = desktopFillColor, view.layer?.backgroundColor != fill { view.layer?.backgroundColor = fill }
        view.playerLayer.videoGravity = Self.videoGravity(for: artFit)
        if let placement, !placement.isCenteredFill { view.place(placement, posterSize: artImage?.size ?? .zero) }
        if let shader = _shaderView { wireShaderSight(shader: shader, video: view) }
        return view
    }

    /// A live wallpaper (`live:<id>`) runs in place of the art (``BackdropLiveView``).
    public var liveView: BackdropLiveView {
        if let existing = _liveView { return existing }
        let view = BackdropLiveView(frame: liveMediaFrame(), programs: images.livePrograms)
        _liveView = view
        if let liveBadgeIdentity { view.badgeIdentity = liveBadgeIdentity }
        mountMediaView(view, below: _shaderView)
        return view
    }

    /// A living wallpaper over the art (its still), drawn every frame while seen (``BackdropShaderView``).
    public var shaderView: BackdropShaderView {
        if let existing = _shaderView { return existing }
        let view = BackdropShaderView(frame: liveMediaFrame(), renderer: images.shaders)
        _shaderView = view
        mountMediaView(view, below: nil)
        // The living wallpaper moves on the video wallpaper's terms, through its observers.
        wireShaderSight(shader: view, video: videoView)
        return view
    }

    /// Whether each media layer has been materialized.
    public var hasMaterializedVideoView: Bool { _videoView != nil }
    public var hasMaterializedLiveView: Bool { _liveView != nil }
    public var hasMaterializedShaderView: Bool { _shaderView != nil }

    /// Records the badge identity for live-wallpaper scenes without materializing ``liveView`` early.
    public func setLiveBadgeIdentity(_ identity: LiveWallpaperBadgeIdentity) {
        liveBadgeIdentity = identity
        _liveView?.badgeIdentity = identity
    }

    /// Debug telemetry for the live wallpaper without forcing ``liveView`` creation.
    var liveDebugState: [String: String] { _liveView?.debugState ?? [:] }

    var materializedMediaViews: [NSView] {
        [_videoView, _liveView, _shaderView].compactMap { $0 }
    }

    func applyLiveBlur(to view: NSView, radius: Int, reach: CGFloat) {
        if radius > 0 { view.layerUsesCoreImageFilters = true }
        view.frame = liveArtClip.bounds.insetBy(dx: -reach, dy: -reach)
        view.layer?.filters = radius > 0
            ? [CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])].compactMap { $0 } : nil
    }

    static func videoGravity(for fit: BackdropArtFit) -> AVLayerVideoGravity {
        switch fit {
        case .fill: .resizeAspectFill
        case .fit, .center: .resizeAspect
        case .stretch: .resize
        }
    }

    private func liveMediaFrame() -> NSRect {
        let reach = Self.liveBlurReach(artBlurRadius)
        return liveArtClip.bounds.insetBy(dx: -reach, dy: -reach)
    }

    private func mountMediaView(_ view: NSView, below upper: NSView?) {
        view.autoresizingMask = [.width, .height]
        if let upper {
            liveArtClip.addSubview(view, positioned: .below, relativeTo: upper)
        } else {
            liveArtClip.addSubview(view)
        }
        if artBlurRadius > 0 {
            applyLiveBlur(to: view, radius: artBlurRadius, reach: Self.liveBlurReach(artBlurRadius))
        }
        if view.layer?.opacity != artOpacity { view.layer?.opacity = artOpacity }
    }

    private func wireShaderSight(shader: BackdropShaderView, video: BackdropVideoView) {
        shader.sight = { [weak video] in (video?.screensAsleep ?? false, video?.sessionInactive ?? false) }
        video.onSightChange = { [weak shader] closing in shader?.sightChanged(closing: closing) }
    }
}
