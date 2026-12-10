#if os(iOS)
import UIKit
import XCTest
@testable import CmuxConversationUI

/// Visual-diff probe for cmux#79109 (not for merge): the video overlay and composer progress card with the
/// loading spinner showing, captured as PNG attachments.
@MainActor
final class VideoSpinnerVisualProbeTests: XCTestCase {
    func testVideoSpinnerCaptures() throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 330))
            window.overrideUserInterfaceStyle = style
            let controller = UIViewController()
            window.rootViewController = controller
            window.isHidden = false
            let root = controller.view!
            root.frame = window.bounds
            root.backgroundColor = UIColor(red: 0.30, green: 0.42, blue: 0.55, alpha: 1)
            let overlay = ConversationVideoOverlay(frame: CGRect(x: 20, y: 20, width: 200, height: 150))
            overlay.clock = "0:12"
            overlay.isLoading = true
            root.addSubview(overlay)
            let progress = ComposerVideoProgress(frame: CGRect(x: 70, y: 200, width: 100, height: 100))
            progress.fraction = -1
            root.addSubview(progress)
            root.layoutIfNeeded()
            let name = style == .dark ? "dark" : "light"
            for frame in 0..<3 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 3
                let renderer = UIGraphicsImageRenderer(bounds: root.bounds, format: format)
                let drawn = renderer.pngData { _ in _ = root.drawHierarchy(in: root.bounds, afterScreenUpdates: true) }
                attach(drawn, "video-spinner-\(name)-hierarchy-\(frame)")
                let layered = renderer.pngData { ctx in root.layer.render(in: ctx.cgContext) }
                attach(layered, "video-spinner-\(name)-layer-\(frame)")
            }
            window.isHidden = true
        }
    }

    private func attach(_ data: Data, _ name: String) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name + ".png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
