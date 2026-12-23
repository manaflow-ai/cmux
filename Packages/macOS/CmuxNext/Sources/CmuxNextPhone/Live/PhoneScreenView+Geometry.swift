import AppKit

/// Where the phone's screen and its device band sit in a ``PhoneScreenView``.
extension PhoneScreenView {
    /// A phone's screen corners scale with it (about 13% of a tall phone's width, as on Face ID iPhones);
    /// a squarer screen (iPad, a phone on its side) has smaller ones.
    nonisolated static func cornerRadius(for size: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        let short = min(size.width, size.height), long = max(size.width, size.height)
        return (long / short > 1.8 ? 0.13 : 0.045) * short
    }

    /// The device band around the screen: a few points, thinner on a small screen.
    nonisolated static func bezelWidth(for size: CGSize) -> CGFloat {
        min(8, max(3, min(size.width, size.height) * 0.022))
    }

    /// An empty phone outline (19.5:9, as an iPhone) fit in `bounds`, for a tab with no screen yet.
    nonisolated static func placeholderRect(in bounds: CGRect) -> CGRect {
        let ratio: CGFloat = 9 / 19.5
        let height = min(bounds.height * 0.92, bounds.width * 0.9 / ratio)
        let size = CGSize(width: height * ratio, height: height)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }
}
