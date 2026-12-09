#if canImport(UIKit) && DEBUG
import CmuxMobileSupport
import SwiftUI
import UIKit

// Lab (not for merge): what the message box could be over a conversation background on iOS 26,
// where the system glass draws a shape by its own height. `-cmux-composer-backdrop-option OPTION`:
//   drawn  the one-line look drawn opaque (`ComposerFieldLook.current`) for the color behind the
//          one-line field, sampled from the background: no glass, so nothing shows through it;
//   blur   the pre-iOS 26 field (a chrome material blur, which does not change with size) with the
//          one-line glass's outer ring as its edge: the background still shows through, blurred.
// A light background keeps the glass in both (iOS 26's light glass barely moves with size), and
// iOS 27 keeps the system glass.
extension ConversationComposerView {
    static let labBackdropOption: String? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-cmux-composer-backdrop-option"), flag + 1 < arguments.count else { return nil }
        return arguments[flag + 1]
    }()

    /// True when the lab option drew the field (the caller skips its own surface update).
    func applyLabBackdropOption() -> Bool {
        guard let option = Self.labBackdropOption, traitCollection.isOverConversationBackdrop else { return false }
        if #available(iOS 27.0, *) { return false }
        guard #available(iOS 26.0, *) else { return false }
        let sample = labBackdropSample()
        let reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
        let increasedContrast = traitCollection.accessibilityContrast == .high
        let look = sample.flatMap {
            ComposerFieldLook.current(over: $0, reduceTransparency: reduceTransparency, increasedContrast: increasedContrast)
        }
        switch option {
        case "drawn":
            fieldSurface.look = look
            fieldGlass.layer.borderWidth = 0
            if look != nil {
                if fieldGlass.effect != nil { fieldGlass.effect = nil }
            } else if !(fieldGlass.effect is UIGlassEffect) {
                fieldGlass.effect = makeGlassEffect(interactive: false)
            }
        case "blur":
            fieldSurface.look = nil
            if let look {
                if !(fieldGlass.effect is UIBlurEffect) { fieldGlass.effect = UIBlurEffect(style: .systemChromeMaterial) }
                fieldGlass.layer.borderWidth = ComposerFieldLook.rimWidth
                fieldGlass.layer.borderColor = UIColor(look.rim[0]).cgColor
            } else {
                fieldGlass.layer.borderWidth = 0
                if !(fieldGlass.effect is UIGlassEffect) { fieldGlass.effect = makeGlassEffect(interactive: false) }
            }
        default:
            return false
        }
        return true
    }

    /// The mean color of the conversation background under the one-line field (40 pt from the
    /// field's bottom), read from the background's own layer.
    private func labBackdropSample() -> UIColor? {
        var ancestor = superview
        var backdrop: ConversationBackdropView?
        while let view = ancestor, backdrop == nil {
            // Not always the first subview: the translation host goes in at index 0 after it.
            backdrop = view.subviews.lazy.compactMap { $0 as? ConversationBackdropView }.first
            ancestor = view.superview
        }
        guard let backdrop, backdrop.bounds.width > 0 else { return nil }
        let field = fieldGlass.frame
        let oneLine = CGRect(x: field.minX, y: field.maxY - 40, width: field.width, height: 40)
        let rect = backdrop.convert(oneLine, from: self)
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.translateBy(x: 0, y: CGFloat(side))
            context.scaleBy(x: CGFloat(side) / rect.width, y: -CGFloat(side) / rect.height)
            context.translateBy(x: -rect.minX, y: -rect.minY)
            backdrop.layer.render(in: context)
            return true
        }
        guard drawn else { return nil }
        var sum = [0.0, 0.0, 0.0]
        for index in stride(from: 0, to: pixels.count, by: 4) {
            for channel in 0..<3 { sum[channel] += Double(pixels[index + channel]) }
        }
        let count = Double(side * side) * 255
        return UIColor(red: sum[0] / count, green: sum[1] / count, blue: sum[2] / count, alpha: 1)
    }
}
#endif
