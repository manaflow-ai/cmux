import AppKit
@testable import CmuxNextHome
import Testing

@MainActor
@Suite struct HomeChiefOnboardingBubbleCacheTests {
    @Test func onboardingBubbleCachesStyleMeasurementAndPathAndInvalidatesOnMutations() {
        _ = NSApplication.shared
        let bubble = HomeChiefOnboardingBubble(outgoing: false)
        bubble.appearance = NSAppearance(named: .aqua)

        var styleBuilds = 0
        bubble.makeAttributed = { text, scale, font, color in
            styleBuilds += 1
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = HomeChiefOnboardingBubble.lineHeight * scale
            paragraph.maximumLineHeight = HomeChiefOnboardingBubble.lineHeight * scale
            let immutable = (paragraph.copy() as? NSParagraphStyle) ?? paragraph
            return NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: immutable, .kern: HomeChiefOnboardingBubble.kern * scale,
            ])
        }
        var sizeMeasures = 0
        bubble.measureTextSize = { attributed, width in
            sizeMeasures += 1
            let rect = attributed.boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin]
            )
            return CGSize(width: ceil(rect.width), height: ceil(rect.height))
        }
        var pathBuilds = 0
        bubble.buildPath = { body, outgoing, tail, scale in
            pathBuilds += 1
            return HomeChiefOnboardingBubble.path(body: body, outgoing: outgoing, tail: tail, scale: scale)
        }

        bubble.text = "Hello Chief"
        bubble.applyColors(fill: .controlBackgroundColor, text: .labelColor)
        let afterInitialStyle = styleBuilds
        #expect(afterInitialStyle >= 1)

        // Repeat applyColors with identical dynamic colors & appearance hits style cache.
        bubble.applyColors(fill: .controlBackgroundColor, text: .labelColor)
        bubble.viewDidChangeEffectiveAppearance()
        #expect(styleBuilds == afterInitialStyle)

        // Repeated size(maxWidth:) at same width hits measurement cache.
        let s1 = bubble.size(maxWidth: 240)
        let s2 = bubble.size(maxWidth: 240)
        #expect(sizeMeasures == 1)
        #expect(s1 == s2)

        // Different width misses measurement cache; scale change invalidates both style and size.
        _ = bubble.size(maxWidth: 180)
        #expect(sizeMeasures == 2)
        bubble.applyScale(1.25)
        #expect(styleBuilds == afterInitialStyle + 1)
        _ = bubble.size(maxWidth: 180)
        #expect(sizeMeasures == 3)

        // Appearance change invalidates dynamic text color in style cache.
        bubble.appearance = NSAppearance(named: .darkAqua)
        bubble.viewDidChangeEffectiveAppearance()
        #expect(styleBuilds == afterInitialStyle + 2)

        // Repeated layout() at unchanged bounds/tail/scale reuses cached CGPath.
        bubble.frame = NSRect(x: 0, y: 0, width: 200, height: 48)
        bubble.layout()
        bubble.layout()
        #expect(pathBuilds == 1)

        // Toggling tail or resizing bounds rebuilds CGPath.
        bubble.hasTail = false
        bubble.layout()
        #expect(pathBuilds == 2)
        bubble.frame = NSRect(x: 0, y: 0, width: 240, height: 48)
        bubble.layout()
        #expect(pathBuilds == 3)
    }
}
