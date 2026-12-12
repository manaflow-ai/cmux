#if os(iOS)
import CmuxConversationCore
import Testing
import UIKit
@testable import CmuxConversationUI
@testable import CmuxMobileChief

/// Aziz, 2026-12-04: New Message's list gets the top and bottom scroll edge effect through the
/// native APIs, checked with more than 20 Chiefs. The list used to stop under To: and above the
/// message bar, so nothing ever scrolled under either and UIKit drew no edge effect. It now runs
/// under both, To: and the bar are its edge elements (`UIScrollEdgeElementContainerInteraction`; on
/// iOS 26 the bar's through a shelf behind its glass, `BottomEdgeShelf`), and its insets rest the rows
/// between them.
@MainActor
@Suite struct NewMessageScrollEdgeTests {
    /// The rows start this far under To: (`ComposeListInsets.gap`).
    static let gap: CGFloat = 8

    static func sheet(chiefs count: Int) -> ConversationComposeViewController {
        let chiefs = (1...count).map { index in
            HomeRecipientEntry(
                contact: ConversationContact(id: "chief:mac:c\(index)", name: "Chief \(index)", initials: "C", colorHex: "#636366",
                                             handles: [], detail: "Chief · Mac Studio"),
                kind: .macChief(MacConversationRoute(conversationID: "c\(index)", chief: "agent_\(index)", title: "Chief \(index)")),
                activity: nil
            )
        }
        let directory = HomeNewMessageDirectory(snapshot: HomeRecipientSnapshot(
            chiefs: chiefs, team: [], agentTabs: [], teamName: nil, canCreateChief: false, canInvite: false,
            openCloudChiefAgent: nil
        ), cloud: nil, me: nil)
        return ConversationComposeViewController(directory: directory)
    }

    /// The sheet on an iPhone 17 Pro sized window, laid out.
    static func show(_ compose: ConversationComposeViewController) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = compose.makeSheet()
        window.isHidden = false
        window.layoutIfNeeded()
        compose.view.layoutIfNeeded()
        return window
    }

    static func bar(_ compose: ConversationComposeViewController) throws -> UIView {
        try #require(compose.composer.superview)
    }

    @Test func theListRunsUnderToAndTheMessageBar() throws {
        let compose = Self.sheet(chiefs: 24)
        let window = Self.show(compose)
        defer { window.isHidden = true }
        let list = compose.suggestionsTable
        #expect(compose.session.rows.filter(\.isSelectable).count == 24)
        #expect(!list.isHidden)
        let field = compose.recipientField.frame
        let bar = try Self.bar(compose).frame
        #expect(list.frame.minY == 0, "the list starts at the sheet's top, under the title and To:")
        #expect(list.frame.maxY > bar.maxY, "the list runs on under the message bar")
        #expect(list.contentSize.height > list.bounds.height, "24 Chiefs scroll")
        // At rest the rows sit between the bars.
        #expect(list.contentInset.top == field.maxY + Self.gap)
        #expect(list.contentInset.bottom == list.frame.maxY - bar.minY)
        #expect(list.contentOffset.y == -list.contentInset.top)
        let first = list.convert(list.rectForRow(at: IndexPath(row: 0, section: 0)), to: compose.view)
        #expect(first.minY >= field.maxY, "the first row (Chiefs) starts under To:")
        // The navigation bar's own edge effect follows the list too.
        #expect(compose.contentScrollView(for: .top) === list)
    }

    @Test func toAndTheMessageBarAreTheListsEdgeElements() throws {
        guard #available(iOS 26.0, *) else { return }
        let compose = Self.sheet(chiefs: 24)
        let window = Self.show(compose)
        defer { window.isHidden = true }
        let list = compose.suggestionsTable
        let top = compose.recipientField.interactions.compactMap { $0 as? UIScrollEdgeElementContainerInteraction }
        #expect(top.count == 1)
        #expect(top.first?.scrollView === list)
        #expect(top.first?.edge == .top)
        // iOS 26: a shelf behind the bar's glass, never the bar: glass in a container takes the edge's
        // glass style (ComposerGlassScrollEdgeTests). iOS 27: the bar (BottomEdgeShelf.isNeeded).
        let containers = ComposerGlassScrollEdgeTests.bottomContainers(in: window, serving: list)
        #expect(containers.count == 1)
        let container = try #require(containers.first)
        if #available(iOS 27.0, *) {
            #expect(try container === Self.bar(compose))
        } else {
            #expect(try Self.bar(compose).interactions.isEmpty)
            #expect(NSStringFromClass(type(of: container)).hasSuffix(".BottomEdgeShelf"))
            #expect(!compose.composer.isDescendant(of: container))
        }
        #expect(!list.topEdgeEffect.isHidden)
        #expect(!list.bottomEdgeEffect.isHidden)
        // iOS 27: the automatic style, a navigation bar's, which fades the rows under To: and the
        // bar further than the soft one (ConversationComposeViewController.edgeStyle).
        if #available(iOS 27.0, *) {
            #expect(list.topEdgeEffect.style == .automatic)
            #expect(list.bottomEdgeEffect.style == .automatic)
        }
    }

    /// The refusal line under To: joins it as a top edge element while it shows, and the rows
    /// start under it; once it goes, To: is the only one again.
    @Test func theRefusalLineJoinsTheTopEdge() throws {
        guard #available(iOS 26.0, *) else { return }
        let compose = Self.sheet(chiefs: 24)
        let window = Self.show(compose)
        defer { window.isHidden = true }
        let list = compose.suggestionsTable
        compose.say("Add someone in To: first.")
        compose.view.layoutIfNeeded()
        let notice = compose.notice
        let edges = notice.interactions.compactMap { $0 as? UIScrollEdgeElementContainerInteraction }
        #expect(edges.count == 1)
        #expect(edges.first?.scrollView === list)
        #expect(list.contentInset.top == notice.frame.maxY + Self.gap)
        compose.say(nil)
        compose.view.layoutIfNeeded()
        #expect(notice.interactions.isEmpty)
        #expect(list.contentInset.top == compose.recipientField.frame.maxY + Self.gap)
        #expect(compose.recipientField.interactions.compactMap { $0 as? UIScrollEdgeElementContainerInteraction }.count == 1)
    }

    /// Typed text that matches keeps the message bar on the keyboard (Aziz, 2026-12-10: "in New
    /// Message the keyboard overtakes the composer"; the bar used to hide here): the rows rest above
    /// the bar and scroll under it, into its bottom edge.
    @Test func typedMatchesKeepTheMessageBarAndItsBottomEdge() async throws {
        guard #available(iOS 26.0, *) else { return }
        let compose = Self.sheet(chiefs: 24)
        let window = Self.show(compose)
        defer { window.isHidden = true }
        let list = compose.suggestionsTable
        let bar = try Self.bar(compose)
        _ = compose.labCommand("to Chief 2")
        // The search answers on the main actor after the text changes.
        func matches() -> Int { compose.session.rows.filter(\.isSelectable).count }
        for _ in 0..<2000 where !(1..<24).contains(matches()) { await Task.yield() }
        compose.view.layoutIfNeeded()
        #expect(matches() > 0 && matches() < 24, "the typed name narrows the list to its matches")
        #expect(!bar.isHidden, "matches keep the message bar")
        #expect(!list.isHidden)
        #expect(list.contentInset.bottom == list.frame.maxY - bar.frame.minY, "the last match rests above the bar")
        #expect(!list.bottomEdgeEffect.isHidden)
    }
    /// A Chief picked: its conversation shows under To: (a stand-in controller here), with no list.
    static func underAConversation() async throws -> (ConversationComposeViewController, UIWindow, UIView) {
        let compose = Self.sheet(chiefs: 24)
        compose.existingConversation = { _, _ in UIViewController() }
        let window = Self.show(compose)
        _ = compose.labCommand("pick 1")
        for _ in 0..<2000 where compose.existingController == nil { await Task.yield() }
        compose.view.layoutIfNeeded()
        #expect(compose.existingController != nil, "the picked Chief's conversation under To:")
        #expect(compose.session.rows.isEmpty)
        return (compose, window, try Self.bar(compose))
    }

    /// The bar's last attachment removed over a conversation under To:: nothing is left in it, so it
    /// goes and the conversation's own box takes its place (it used to stay up, empty).
    @Test func removingTheLastAttachmentHidesTheBarOverAConversation() async throws {
        let (compose, window, bar) = try await Self.underAConversation()
        defer { window.isHidden = true }
        #expect(bar.isHidden, "no draft: the conversation's own box rides the keyboard")
        let photo = ComposerAttachment(image: UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in },
                                       data: Data([0]), mimeType: "image/png")
        compose.composer.addAttachment(photo)
        #expect(!bar.isHidden, "an attachment keeps the bar up")
        compose.composer.removeAttachment(id: photo.id)
        #expect(bar.isHidden, "the last attachment gone: the bar goes")
    }

    /// The bar's last character deleted while its field has the keyboard: the bar stays (the next
    /// key would go into a hidden field) and goes once the field gives the keyboard up.
    @Test func theFocusedBarStaysUntilItsFieldLetsGo() async throws {
        let (compose, window, bar) = try await Self.underAConversation()
        defer { window.isHidden = true }
        window.makeKey()
        let field = compose.composer.textView
        #expect(field.becomeFirstResponder(), "the bar's field takes the keyboard")
        field.insertText("x")
        #expect(!bar.isHidden, "a draft keeps the bar up")
        field.deleteBackward()
        #expect(compose.composer.text.isEmpty)
        #expect(!bar.isHidden, "the focused bar stays with its field empty")
        _ = field.resignFirstResponder()
        #expect(bar.isHidden, "the field let go: the bar goes")
    }
}
#endif
