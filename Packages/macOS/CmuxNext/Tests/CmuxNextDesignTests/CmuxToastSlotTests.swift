import AppKit
@testable import CmuxNextDesign
import Testing

/// A toast a pane draws in place (``CmuxToastSlot``: the remote desktop's high latency, a page that stopped
/// answering) is the shared toast view in the picked style, as every toast (Lawrence, 2026-12-03: "we need to
/// reuse code for all the toasts/confirmation prompt type things").
@MainActor
@Suite
struct CmuxToastSlotTests {
    private static let prompt = CmuxToast(
        id: "slot.prompt", message: "Page unresponsive", detail: "Wait or exit.", action: CmuxToast.Action(title: "Wait"),
        secondaryAction: CmuxToast.Action(title: "Exit page"), duration: CmuxToast.untilClosed, tone: .warning)

    private static func press(_ button: NSControl?) throws {
        let button = try #require(button)
        #expect(button.sendAction(button.action, to: button.target))
    }

    @Test func drawsTheSharedToastInThePickedStyleAndFollowsANewPick() throws {
        let styles = CmuxToastStyleStore(defaults: nil)
        styles.pick(.capsule)
        let slot = CmuxToastSlot(styles: styles)
        #expect(slot.toastView == nil)
        #expect(slot.fittingSize == .zero)
        slot.toast = Self.prompt
        let first = try #require(slot.toastView)
        #expect(first.style == .capsule)
        #expect(first.toast == Self.prompt)
        #expect(first.superview === slot)
        #expect(slot.fittingSize.width > 0)

        styles.pick(.solid)
        let second = try #require(slot.toastView)
        #expect(second !== first)
        #expect(second.style == .solid)
        #expect(first.superview == nil)
        #expect(slot.subviews.count == 1)
    }

    @Test func theSameToastAgainKeepsItsViewAndNilRemovesIt() throws {
        let slot = CmuxToastSlot(styles: CmuxToastStyleStore(defaults: nil))
        slot.toast = Self.prompt
        let view = try #require(slot.toastView)
        slot.toast = Self.prompt
        #expect(slot.toastView === view)
        slot.toast = nil
        #expect(slot.toastView == nil)
        #expect(slot.subviews.isEmpty)
    }

    @Test func itsButtonsReachTheirHandlers() throws {
        let slot = CmuxToastSlot(styles: CmuxToastStyleStore(defaults: nil))
        var ran: [String] = []
        slot.onAction = { ran.append("action") }
        slot.onSecondaryAction = { ran.append("secondary") }
        slot.onClose = { ran.append("close") }
        var built = 0
        slot.onBuild = { _ in built += 1 }
        slot.toast = Self.prompt
        #expect(built == 1)
        let view = try #require(slot.toastView)
        try Self.press(view.actionButton)
        try Self.press(view.secondaryButton)
        try Self.press(view.closeButton)
        #expect(ran == ["action", "secondary", "close"])
    }
}
