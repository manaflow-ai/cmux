import AppKit
import CmuxNextDesign
@testable import CmuxNextOnboarding
import Testing

/// The Make cmux Yours window exposes its page's content (Continue, Skip) to accessibility clients,
/// not only its Close button: the fleet's onboarding walk finds Continue by its AX label
/// (onboarding_golden_path_probe `_meet_chief_button`), and a VoiceOver user presses it the same way.
/// Since the page runs in WebKit for its first click (cmux#66788) the walk read only AXWindow + Close.
@MainActor @Suite struct OnboardingPageAccessibilityTests {
    @Test func thePageContentIsInTheWindowsAccessibilityTree() async throws {
        let controller = OnboardingWindowController(model: OnboardingModel(services: MockOnboardingServices(), step: .makeItYours), activeLook: nil)
        defer { controller.close() }
        let window = try #require(controller.window)
        controller.present()
        let deadline = ContinuousClock.now + .seconds(10)
        var roles: [String] = []
        while ContinuousClock.now < deadline {
            roles = Self.roles(of: window)
            if roles.contains("AXWebArea") { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        #expect(roles.contains("AXWebArea"),
                "the page's web area is in the window's tree; roles: \(roles); alpha \(window.alphaValue), visible \(window.isVisible); views: \(Self.views(of: window))")
    }

    /// Every role under the window, breadth first, bounded.
    static func roles(of window: NSWindow) -> [String] {
        var out: [String] = []
        var queue: [Any] = window.accessibilityChildren() ?? []
        var seen = 0
        while !queue.isEmpty, seen < 4000 {
            let next = queue.removeFirst()
            seen += 1
            // WebKit's remote AX elements are private NSObjects: ask by selector, as an AX client would.
            guard let element = next as? NSObject else { continue }
            if element.responds(to: #selector(NSView.accessibilityRole)),
               let role = element.perform(#selector(NSView.accessibilityRole))?.takeUnretainedValue() as? String {
                out.append(role)
            }
            if element.responds(to: #selector(NSView.accessibilityChildren)),
               let children = element.perform(#selector(NSView.accessibilityChildren))?.takeUnretainedValue() as? [Any] {
                queue.append(contentsOf: children)
            }
        }
        return out
    }

    /// The view tree under the content view, each with whether it is hidden, an AX element, and its AX children count.
    static func views(of window: NSWindow) -> String {
        var lines: [String] = []
        func walk(_ view: NSView, _ depth: Int) {
            guard depth < 12 else { return }
            lines.append("\(String(repeating: ".", count: depth))\(type(of: view)) hidden=\(view.isHidden) ax=\(view.isAccessibilityElement()) kids=\(view.accessibilityChildren()?.count ?? -1)")
            for sub in view.subviews { walk(sub, depth + 1) }
        }
        if let content = window.contentView { walk(content, 0) }
        return lines.joined(separator: " | ")
    }
}
