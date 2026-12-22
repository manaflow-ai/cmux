import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Pictures of a helper's tab (`remoteLayer.shot`, `cmux helper shot`).
extension RemoteLayerPanes {
    /// `remoteLayer.shot`: what the tab's pane shows, as its helper draws it: the `snapshot` request and `picture` answer a
    /// window screenshot uses, within their limits (a PNG of at most the pane's size in pixels and 3 MiB), encoded again
    /// by cmux, so no byte of the helper's own file reaches the caller. The reply says why when there is none.
    public func shot(tab: String) async -> [String: Any] {
        guard let named = session(named: tab) else { return ["error": "no remote layer tab \(tab)", "code": "not_found"] }
        return await Self.shot(named.session, tab: tab)
    }

    /// ``shot(tab:)`` of `session`: the picture with the pane's size in points and its scale, or why there is none.
    static func shot(_ session: RemoteLayerPaneSession, tab: String) async -> [String: Any] {
        guard session.phase == .running else { return noPicture(tab, phase: session.report["phase"] as? String ?? "") }
        // The helper's canvas is clear: its picture is what it drew, over the pane's ground, as the pane shows it.
        let ground = session.view.pictureGround
        guard let drawn = await session.picture(), let image = await composite(drawn, over: ground),
              let png = await encoded(image) else {
            return noPicture(tab, phase: session.report["phase"] as? String ?? "")
        }
        return ["tab": tab, "png_base64": png, "width": image.width, "height": image.height,
                "size": [session.view.bounds.width, session.view.bounds.height], "scale": session.view.window?.backingScaleFactor ?? 0,
                "preview": session.preview != nil]
    }

    /// Why tab `tab` gave no picture: its helper is not running (`phase`), or it sent none in time.
    nonisolated static func noPicture(_ tab: String, phase: String) -> [String: Any] {
        let why = phase == "running"
            ? "its helper sent no picture within 2 seconds (an older pane SDK, a main thread too busy to draw, or a picture that "
              + "is not a PNG within the pane's size and 3 MiB)"
            : "its helper is not running (\(phase))"
        return ["error": "tab \(tab) has no picture: \(why)", "code": "no_picture", "tab": tab, "phase": phase]
    }

    /// `image` over a fill of `ground`, the size of `image`: a helper's picture with what cmux draws under its pane. Off
    /// the main actor, as ``encoded(_:)``: a pane's picture can be megapixels.
    @concurrent nonisolated static func composite(_ image: CGImage, over ground: CGColor) async -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(ground)
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage()
    }

    /// `image` as a PNG, in base64, made off the main actor: a pane's picture can be megapixels.
    @concurrent nonisolated static func encoded(_ image: CGImage) async -> String? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? (data as Data).base64EncodedString() : nil
    }
}
