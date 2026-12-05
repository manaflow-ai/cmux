import AppKit
@testable import CmuxNextDesign
import Foundation
import Testing

/// The Debug menu style switch (``MenuStyle``) and the one dismiss every menu takes (``MenuDismissMotion``).
/// Lawrence, 2026-12-03: every variant switches every menu at once; menus and dropdowns "appear instantly
/// ... only on fade should it disappear with fade opacity", matched to the system menu.
@MainActor
@Suite(.serialized)
struct MenuStyleTests {
    /// Current is today's look exactly: its spec sets nothing.
    @Test func currentChangesNothing() {
        #expect(MenuStyle.current.spec == MenuStyleSpec())
        #expect(MenuStyle.current.spec.webVariables.isEmpty)
        let look = MenuLook()
        #expect(MenuStyle.current.spec.look(over: look) == look)
    }

    /// At least eight complete directions besides Current, no two alike, each with a title and a rationale.
    @Test func everyStyleIsItsOwnDirection() {
        let styles = MenuStyle.allCases.filter { $0 != .current }
        #expect(styles.count >= 8)
        for (index, style) in styles.enumerated() {
            #expect(style.spec != MenuStyleSpec(), "\(style) is Current")
            #expect(!style.title.isEmpty && !style.rationale.isEmpty)
            for other in styles[(index + 1)...] {
                #expect(style.spec != other.spec, "\(style) and \(other) are the same style")
            }
        }
    }

    /// A switch restyles every live menu card at once, and back to Current restores each one; a card made
    /// for the gallery keeps its own style.
    @Test func aSwitchRestylesEveryLiveCard() {
        let before = DesignSettings.shared.menuStyle
        defer { DesignSettings.shared.menuStyle = before }
        DesignSettings.shared.menuStyle = .current
        let cards = (0..<3).map { _ in Glass.makeMenuPanel(content: NSView(), cornerRadius: 9) }
        let pinned = MenuStyle.rendering(.highContrast) { Glass.makeMenuPanel(content: NSView(), cornerRadius: 9) }
        #expect(DesignSettings.shared.menuSurfaces.liveCount >= cards.count)
        let original = cards.map(\.materialOverride)

        DesignSettings.shared.menuStyle = .solid
        for card in cards {
            #expect(card.materialOverride == .opaque, "a live card kept its material")
            #expect(card.cornerRadius == MenuStyle.solid.spec.cornerRadius)
        }
        DesignSettings.shared.menuStyle = .liquidGlass
        for card in cards {
            #expect(card.materialOverride == (Glass.isLiquidGlassAvailable ? .liquidGlass : .vibrancy))
            #expect(card.cornerRadius == 12)
        }
        #expect(pinned.materialOverride == .opaque, "the gallery card followed the switch")
        #expect(pinned.cornerRadius == MenuStyle.highContrast.spec.cornerRadius)

        DesignSettings.shared.menuStyle = .current
        #expect(cards.map(\.materialOverride) == original)
        for card in cards { #expect(card.cornerRadius == 9) }
        withExtendedLifetime((cards, pinned)) {}
    }

    /// The page gets the style too: its tokens ride on the theme push (a change repaints every page).
    @Test func pagesGetTheStyleTokens() {
        let vars = MenuStyle.highContrast.spec.webVariables
        #expect(vars["--menu-style-hover"] == "set")
        #expect(vars["--menu-style-border"] == "set")
        #expect(vars["--menu-style-fill"] == "set")
        #expect(MenuStyle.textOnly.spec.webVariables["--menu-style-icons"] == "none")
    }

    /// The dismiss is the measured system close: 225 ms of opacity steps from 1 to 0, falling all the way.
    @Test func dismissConstantsAreTheMeasuredOnes() {
        let steps = MenuDismissMotion.opacityKeyframes
        #expect(abs(MenuDismissMotion.duration - 0.225) < 0.0001)
        #expect(steps.first == 1 && steps.last == 0)
        #expect(steps.count == 28)
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 > $1 }, "the fade rises somewhere")
        #expect(abs(MenuDismissMotion.blinkOff - 0.070) < 0.0001)
        #expect(abs(MenuDismissMotion.blinkOn - 0.045) < 0.0001)
        let animation = MenuDismissMotion.fadeAnimation()
        #expect(animation.keyPath == "opacity")
        #expect((animation.values as? [NSNumber])?.map(\.floatValue) == steps)
    }

    /// The page's fade is the same curve and length as the App's (webviews ui/popupSurface.css).
    @Test func pageDismissMatchesTheApp() throws {
        let css = try String(contentsOf: Self.repo.appendingPathComponent("webviews/src/ui/popupSurface.css"), encoding: .utf8)
        #expect(css.contains("--menu-dismiss-duration: \(Int((MenuDismissMotion.duration * 1000).rounded()))ms;"))
        #expect(css.contains("--menu-dismiss-easing: \(MenuDismissMotion.cssEasing);"))
    }

    /// No menu surface animates in, and every one leaves by opacity alone. Fails when a page popup gains a
    /// starting style or an appear transition, when its close transitions anything but opacity, or when the
    /// native popup close animates anything but the card's opacity.
    @Test func noMenuSurfaceAnimatesInOrLeavesByMore() throws {
        let css = try String(contentsOf: Self.repo.appendingPathComponent("webviews/src/ui/popupSurface.css"), encoding: .utf8)
        for rule in Self.rules(in: css) where rule.selector.contains("ui-popup") || rule.selector.contains("ui-menu") {
            #expect(!rule.selector.contains("data-starting-style"), "a menu surface has an appear style: \(rule.selector)")
            if rule.selector.contains("data-ending-style") {
                for declaration in rule.body.split(separator: ";") where declaration.contains("transition") {
                    let value = declaration.split(separator: ":", maxSplits: 1).last.map(String.init) ?? ""
                    #expect(value.trimmingCharacters(in: .whitespaces).hasPrefix("opacity "), "a menu close transitions more than opacity: \(rule.selector)")
                }
                #expect(!rule.body.contains("scale") && !rule.body.contains("translate") && !rule.body.contains("transform"),
                        "a menu close moves or scales: \(rule.selector)")
            }
        }
        // The native popup: one frame in, opacity only out.
        let window = NSWindow(contentRect: NSRect(x: 240, y: 240, width: 300, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.resetPopupScale(); window.orderOut(nil); window.close() }
        let content = try #require(window.contentView)
        content.wantsLayer = true
        let layer = try #require(content.layer)
        window.alphaValue = 0
        window.orderFrontRegardless()
        let frame = window.frame
        window.openPopup(pivot: .zero)
        #expect(window.alphaValue == 1)
        #expect((layer.animationKeys() ?? []).isEmpty, "the popup animates in: \(layer.animationKeys() ?? [])")
        window.closePopup(pivot: .zero) {}
        #expect(Set(layer.animationKeys() ?? []).isSubset(of: ["opacity"]), "the close animates more than opacity: \(layer.animationKeys() ?? [])")
        #expect(CATransform3DIsIdentity(layer.sublayerTransform) && CATransform3DIsIdentity(layer.transform))
        #expect(window.frame == frame, "the close moved or resized the popup")
        // Every popup window cmux draws a menu in shows with no system window animation.
        #expect(NativePopupPanel(identifier: "test").animationBehavior == .none)
    }

    // MARK: Helpers

    private static var repo: URL {
        var url = URL(fileURLWithPath: #filePath)
        while url.path != "/", !FileManager.default.fileExists(atPath: url.appendingPathComponent("webviews/src/ui").path) {
            url.deleteLastPathComponent()
        }
        return url
    }

    /// Each top-level `selector { body }` of `css`, comments out, nested at-rule blocks flattened.
    private static func rules(in css: String) -> [(selector: String, body: String)] {
        var text = css
        while let start = text.range(of: "/*"), let end = text.range(of: "*/", range: start.upperBound..<text.endIndex) {
            text.removeSubrange(start.lowerBound..<end.upperBound)
        }
        var rules: [(String, String)] = []
        var selector = "", body = "", depth = 0
        for character in text {
            switch character {
            case "{":
                if depth > 0 { selector = body.split(separator: ";").last.map(String.init) ?? ""; body = "" }
                depth += 1
            case "}":
                depth -= 1
                rules.append((selector.trimmingCharacters(in: .whitespacesAndNewlines), body))
                selector = ""; body = ""
            default:
                if depth == 0 { selector.append(character) } else { body.append(character) }
            }
        }
        return rules
    }
}
