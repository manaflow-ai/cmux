import AppKit
import CmuxNextDesign
import CmuxNextHomeModel
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeRecipientAvatarViewCacheTests {
    private func render(_ view: NSView) {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(view.bounds.width)),
            pixelsHigh: max(1, Int(view.bounds.height)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func cachesShowWritesOvalPathAndTextMeasurementAcrossDraws() {
        let view = HomeRecipientAvatarView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var showWrites = 0
        var ovalBuilds = 0
        var textMeasures = 0
        view.onShowWrite = { showWrites += 1 }
        view.onBuildOvalPath = { ovalBuilds += 1 }
        view.measureTextSize = { text, font in
            textMeasures += 1
            return text.size(withAttributes: [.font: font])
        }

        view.show(.text("CH"), name: "Chief")
        view.show(.text("CH"), name: "Chief")
        #expect(showWrites == 1)

        render(view)
        #expect(ovalBuilds == 1)
        #expect(textMeasures == 1)

        // Repeat draw at identical bounds and text reuses cached oval path and text measurement.
        render(view)
        #expect(ovalBuilds == 1)
        #expect(textMeasures == 1)

        // Theme switch redraws without rebuilding oval path or re-measuring identical text/font.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        render(view)
        #expect(ovalBuilds == 1)
        #expect(textMeasures == 1)

        // Bounds resize rebuilds the oval path and re-measures scaled font.
        view.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
        render(view)
        #expect(ovalBuilds == 2)
        #expect(textMeasures == 2)

        // Switching to initials updates text and re-measures without rebuilding the oval path.
        view.show(nil, name: "Grace Hopper")
        #expect(showWrites == 2)
        render(view)
        #expect(ovalBuilds == 2)
        #expect(textMeasures == 3)
    }

    @Test func clearsLoadingOnDecodeCompletionAndFailureSoForgetPicturesAndRetriesWork() async {
        let view = HomeRecipientAvatarView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        var showWrites = 0
        view.onShowWrite = { showWrites += 1 }

        // 1. Transient missing file decode failure clears `loading`, allowing a subsequent show() retry.
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-avatar-\(UUID().uuidString).png")
        let failedResult = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            view.onLoadFinished = { ok in
                view.onLoadFinished = nil
                cont.resume(returning: ok)
            }
            view.show(.picture(missingURL), name: "Missing")
        }
        #expect(failedResult == false)
        #expect(showWrites == 1)
        view.show(.picture(missingURL), name: "Missing")
        #expect(showWrites == 2)

        // 2. Successful decode clears `loading` so `forgetPictures()` forces a reload on next show().
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("avatar-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 8,
            pixelsHigh: 8,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let png = rep.representation(using: .png, properties: [:]) else {
            return
        }
        try? png.write(to: tempURL)
        HomeRecipientAvatarView.forgetPictures()
        let loadedResult = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            view.onLoadFinished = { ok in
                view.onLoadFinished = nil
                cont.resume(returning: ok)
            }
            view.show(.picture(tempURL), name: "Ada")
        }
        #expect(loadedResult == true)
        #expect(showWrites == 3)
        // Cached hit skips rewrite.
        view.show(.picture(tempURL), name: "Ada")
        #expect(showWrites == 3)
        // After forgetPictures(), show() must NOT early-return via stale `loading == url`.
        HomeRecipientAvatarView.forgetPictures()
        view.show(.picture(tempURL), name: "Ada")
        #expect(showWrites == 4)
    }
}
