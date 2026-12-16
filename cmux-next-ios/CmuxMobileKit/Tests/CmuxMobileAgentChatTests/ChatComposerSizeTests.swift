#if DEBUG && os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Render the shipping card inside the same height proposal as the transcript
/// dock. A screenshot alone misses the field running past a card's corners.
@MainActor
@Suite(.serialized) struct ChatComposerSizeTests {
    // Include a narrow split, compact phones, the Duo cover and both inner orientations.
    private static let widths: [CGFloat] = [320, 375, 390, 393, 402, 414, 428, 430, 440, 466, 669, 951]
    private static let categories: [UIContentSizeCategory] = [
        .extraSmall, .small, .medium, .large, .extraLarge, .extraExtraLarge, .extraExtraExtraLarge,
        .accessibilityMedium, .accessibilityLarge, .accessibilityExtraLarge,
        .accessibilityExtraExtraLarge, .accessibilityExtraExtraExtraLarge,
    ]

    @Test func draftFitsEveryPhoneWidthAndBothDuoLayouts() throws {
        for width in Self.widths {
            for scenario in ["composer-collapsed", "composer-draft", "composer-plan-mode", "composer-codex",
                             "composer-attachments", "context-full", "working", "queue-draft"] {
                try capture(scenario, width: width)
            }
        }
    }

    @Test func dynamicTypeAndRightToLeft() throws {
        for size in Self.categories {
            for scenario in ["composer-draft", "composer-attachments"] {
                try capture(scenario, width: 375, category: size)
            }
        }
        for width in [CGFloat(320), 466, 669] {
            for size in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
                try capture("composer-codex", width: width, category: size, rtl: true)
            }
        }
    }

    @Test func longDraftScrollsInsideShortCard() throws {
        for width in [CGFloat(320), 375, 466, 669, 951] {
            for category in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
                try capture("composer-draft", width: width, category: category, long: true)
            }
        }
    }

    private func capture(_ id: String, width: CGFloat, category: UIContentSizeCategory = .large,
                         rtl: Bool = false, long: Bool = false) throws {
        let scene = try #require(AgentChatGalleryScenario.named(id))
        let store = AgentChatStore(source: GallerySession(scenario: scene))
        store.nextFrame = nil
        store.apply(.batch(scene.harness.setup(usage: scene.usage) + scene.events))
        let message = long ? String(repeating: "Keep this line.\n", count: 12) : (rtl ? "راجع هذه التغييرات." : scene.draft ?? "")
        let room: CGFloat = long ? 240 : 720
        let column = BottomStackColumn(room: room, spacing: 12) {
            ChatComposer(store: store, text: .constant(message), attachments: .constant(scene.attachments),
                         focus: .constant(false), collapsible: true)
                .layoutValue(key: TakesStackRoom.self, value: true)
        }
        .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
        .padding(.vertical, 12)
        .background(Color(uiColor: .systemBackground))

        let host = UIHostingController(rootView: column)
        host.safeAreaRegions = []
        host.traitOverrides.preferredContentSizeCategory = category
        // UIKit sizes a root controller to the simulator screen. Give the
        // child the width under test independently of that screen.
        let parent = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: room + 24))
        window.rootViewController = parent
        parent.addChild(host)
        parent.view.addSubview(host.view)
        host.didMove(toParent: parent)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for style in [UIUserInterfaceStyle.light, .dark] {
            window.overrideUserInterfaceStyle = style
            host.overrideUserInterfaceStyle = style
            host.view.setNeedsLayout()
            var size = CGSize.zero
            host.traitCollection.performAsCurrent {
                size = host.sizeThatFits(in: CGSize(width: width, height: room + 24))
            }
            host.view.frame = CGRect(x: 0, y: 0, width: width, height: size.height)
            host.view.layoutIfNeeded()
            CATransaction.flush()
            #expect(size.width <= width + 1, "\(id) used \(size.width) of \(width)")
            let look = style == .light ? "light" : "dark"
            let suffix = rtl ? "-rtl" : (long ? "-long" : "")
            let name = "\(id)-w\(Int(width))-s\(Self.categories.firstIndex(of: category) ?? 3)\(suffix)-\(look)"
            let field = editor(in: host.view)
            if !message.isEmpty {
                let editor = try #require(field)
                let traits = UITraitCollection(preferredContentSizeCategory: category)
                let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
                #expect(editor.font?.pointSize == body.pointSize, "\(name) body text size")
                let frame = editor.convert(editor.bounds, to: host.view)
                #expect(abs(frame.width - (width - 24)) <= 1, "\(name) field \(frame)")
                #expect(frame.height >= 44 - 0.01)
                #expect(frame.minY >= 0, "\(name) field \(frame)")
                if long { #expect(editor.textOverflows, "\(name) should scroll") }
            }
            let rect = host.view.bounds
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            format.opaque = true
            let shot = UIGraphicsImageRenderer(bounds: rect, format: format).image { context in
                host.traitCollection.performAsCurrent { host.view.layer.render(in: context.cgContext) }
            }
            let data = try #require(shot.pngData())
            #expect(data.count > 1_000, "Empty render for \(name)")
            Attachment.record(data, named: name + ".png")
        }
    }

    private func editor(in view: UIView) -> ChatComposerTextView? {
        if let editor = view as? ChatComposerTextView { return editor }
        for child in view.subviews {
            if let editor = editor(in: child) { return editor }
        }
        return nil
    }
}
#endif
