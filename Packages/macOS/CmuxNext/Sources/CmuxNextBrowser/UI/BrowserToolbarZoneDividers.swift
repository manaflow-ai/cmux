import AppKit
import CmuxNextDesign

/// Subtle 1 px vertical zone hairlines and a bottom toolbar hairline in Divided Bare mode
/// (Shell and Connected Tab Sheet separate omnibar row).
@MainActor
final class BrowserToolbarZoneDividers {
    private let leadingDivider = NSView()
    private let trailingDivider = NSView()
    struct PaintKey: Equatable {
        let divider: CGColor
        let bottom: CGColor
    }

    private let bottomHairline = NSView()
    private var installed = false
    private(set) var appliedPaintKey: PaintKey?

    func install(in chrome: BrowserChromeView) {
        guard !installed else { return }
        installed = true
        let scale = { [weak chrome] in chrome?.resolvedBackingScale ?? 2 }
        for divider in [leadingDivider, trailingDivider] {
            divider.translatesAutoresizingMaskIntoConstraints = false
            divider.wantsLayer = true
            divider.layer?.cornerRadius = 0.5
            chrome.toolbar.addSubview(divider)
            NSLayoutConstraint.activate([
                chrome.density.bind(divider.widthAnchor.constraint(equalToConstant: 0)) {
                    Metrics.lineWidth(1 / max(scale(), 1))
                },
                chrome.density.bind(divider.heightAnchor.constraint(equalToConstant: 0)) {
                    Metrics.scale(14)
                },
                divider.centerYAnchor.constraint(equalTo: chrome.addressBar.centerYAnchor),
            ])
        }
        bottomHairline.translatesAutoresizingMaskIntoConstraints = false
        bottomHairline.wantsLayer = true
        chrome.separator.addSubview(bottomHairline)
        NSLayoutConstraint.activate([
            chrome.density.bind(leadingDivider.centerXAnchor.constraint(equalTo: chrome.addressBar.leadingAnchor)) { [weak chrome] in
                guard let chrome else { return 0 }
                return -OmnibarStyle.toolbarZoneMargin(for: chrome, scale: scale()) / 2
            },
            chrome.density.bind(trailingDivider.centerXAnchor.constraint(equalTo: chrome.addressBar.trailingAnchor)) { [weak chrome] in
                guard let chrome else { return 0 }
                return OmnibarStyle.toolbarZoneMargin(for: chrome, scale: scale()) / 2
            },
            bottomHairline.leadingAnchor.constraint(equalTo: chrome.separator.leadingAnchor),
            bottomHairline.trailingAnchor.constraint(equalTo: chrome.separator.trailingAnchor),
            bottomHairline.topAnchor.constraint(equalTo: chrome.separator.topAnchor),
            bottomHairline.bottomAnchor.constraint(equalTo: chrome.separator.bottomAnchor),
        ])
        refresh(for: chrome)
    }

    func refresh(for chrome: BrowserChromeView) {
        guard installed else { return }
        let active = OmnibarStyle.isDividedBare(chrome: chrome) && !chrome.isToolbarHidden
        let hideLeading = !(active && chrome.showsNavigation)
        if leadingDivider.isHidden != hideLeading { leadingDivider.isHidden = hideLeading }
        let hideTrailing = !(active && !chrome.hosted.rowField.fieldOnly)
        if trailingDivider.isHidden != hideTrailing { trailingDivider.isHidden = hideTrailing }
        let hideBottom = !(active && !chrome.hosted.rowField.isNewTabRow)
        if bottomHairline.isHidden != hideBottom { bottomHairline.isHidden = hideBottom }
        chrome.toolbar.performWithTheme {
            let ink = chrome.toolbar.themeTokens.textPrimary
            let dividerColor = ink.withAlpha(0.14).cgColor
            let bottomColor = ink.withAlpha(0.10).cgColor
            let key = PaintKey(divider: dividerColor, bottom: bottomColor)
            if appliedPaintKey == key,
               leadingDivider.layer?.backgroundColor == dividerColor,
               trailingDivider.layer?.backgroundColor == dividerColor,
               bottomHairline.layer?.backgroundColor == bottomColor {
                return
            }
            if leadingDivider.layer?.backgroundColor != dividerColor { leadingDivider.layer?.backgroundColor = dividerColor }
            if trailingDivider.layer?.backgroundColor != dividerColor { trailingDivider.layer?.backgroundColor = dividerColor }
            if bottomHairline.layer?.backgroundColor != bottomColor { bottomHairline.layer?.backgroundColor = bottomColor }
            appliedPaintKey = key
        }
    }
}
