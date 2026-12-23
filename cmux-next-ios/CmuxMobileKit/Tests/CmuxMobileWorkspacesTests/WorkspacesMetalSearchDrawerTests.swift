#if os(iOS)
@testable import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The pull-down search drawer over the Metal list ends where it does over the UICollectionView list: tucked over any
/// list with rows, however short (the mock list at launch, 553 pt in an 874 pt screen: tucked on the UIKit list, and
/// open on Metal while its rule asked the content to fill the screen), and open over the empty Workspaces screen,
/// whose Search shows (iPhone 17 Pro, 2026-12-22).
@MainActor
@Suite(.serialized) struct WorkspacesMetalSearchDrawerTests {
    /// The search field's height in the drawer.
    static let field: CGFloat = 54

    /// The window, the list's scroll view and the controller, which the caller keeps: the drawer's registry asks it
    /// weakly whether the list has rows, and a controller gone answers "none" (a tucked list read as empty).
    private func shown(rows: Int) -> (UIWindow, UIScrollView?, WorkspacesMetalController) {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: WorkspacesApplyPerFrameTests.model(rows, version: 1), actions: actions,
                          animated: false, membershipKey: 0)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        return (window, controller.list?.scrollView, controller)
    }

    @Test func anEmptyListKeepsTheDrawerOpen() throws {
        let (window, scroll, controller) = shown(rows: 0)
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try #require(scroll)
        #expect(PullDownSearchLists.contains(list))
        #expect(PullDownSearchLists.isEmpty(list), "content \(list.contentSize.height) in \(list.bounds.height)")
    }

    /// A list with rows tucks the field, five rows (far from filling the screen) as fifty.
    @Test(arguments: [5, 50])
    func aListWithRowsTucksTheField(_ rows: Int) throws {
        let (window, scroll, controller) = shown(rows: rows)
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try #require(scroll)
        #expect(!PullDownSearchLists.isEmpty(list), "content \(list.contentSize.height) in \(list.bounds.height)")
    }

    /// The bars and the drawer arrive as insets after the list is up: a list resting at its top stays at its top,
    /// under none of them, as a UICollectionView does. Read from the old offset, it sat 170 pt under the drawer, which
    /// closed and stayed closed over the empty list.
    @Test(arguments: [0, 50])
    func aRestingListStaysAtItsTopAsTheInsetsArrive(_ rows: Int) throws {
        let (window, scroll, controller) = shown(rows: rows)
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try #require(scroll)
        #expect(abs(list.contentOffset.y + list.adjustedContentInset.top) < 0.5)
        list.contentInset.top += 170
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        #expect(abs(list.contentOffset.y + list.adjustedContentInset.top) < 0.5,
                "offset \(list.contentOffset.y), top \(list.adjustedContentInset.top)")
        list.contentInset.top -= 170
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        #expect(abs(list.contentOffset.y + list.adjustedContentInset.top) < 0.5,
                "offset \(list.contentOffset.y), top \(list.adjustedContentInset.top)")
    }

    /// The list opened with rows (the tuck hid the field), then its rows went: resting at its top, it asks the drawer
    /// open again, as the UICollectionView list's empty screen shows Search (the list bench's empty still,
    /// 2026-12-22: the Metal screen kept the drawer closed). Rows, however few, or a finger on the list leave it closed.
    @Test func aListWhoseRowsWentOpensTheTuckedDrawer() throws {
        let (window, scroll, controller) = shown(rows: 5)
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try #require(scroll)
        #expect(!PullDownSearchLists.needsReveal(Self.field, over: list, fieldHidden: true))
        let (empty, emptyScroll, emptyController) = shown(rows: 0)
        defer { empty.isHidden = true; withExtendedLifetime(emptyController) {} }
        let emptyList = try #require(emptyScroll)
        #expect(PullDownSearchLists.needsReveal(Self.field, over: emptyList, fieldHidden: true),
                "content \(emptyList.contentSize.height), offset \(emptyList.contentOffset.y)")
        #expect(PullDownSearchLists.needsReveal(Self.field, over: Self.short(), fieldHidden: true))
        #expect(!PullDownSearchLists.needsReveal(Self.field, over: Self.short(), fieldHidden: false))
        let away = Self.short()
        away.contentOffset.y += 20
        #expect(!PullDownSearchLists.needsReveal(Self.field, over: away, fieldHidden: true))
    }

    /// A list empty as the screen came up holds its tuck; its rows arriving while it rests at its top tuck it then, as
    /// a UICollectionView tucks over whatever it shows and its rows come in under the hidden field. Rows arriving
    /// while a finger moved it leave it as it is.
    @Test func rowsArrivingTuckAListThatWasEmpty() {
        let (savedField, savedTop) = (PullDownSearchLists.fieldHeight, PullDownSearchLists.openTop)
        defer { (PullDownSearchLists.fieldHeight, PullDownSearchLists.openTop) = (savedField, savedTop) }
        PullDownSearchLists.fieldHeight = Self.field
        PullDownSearchLists.openTop = 170
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.isHidden = false
        defer { window.isHidden = true }
        var empty = true
        let scroll = UIScrollView(frame: window.bounds)
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentInset = UIEdgeInsets(top: 170, left: 0, bottom: 83, right: 0)
        scroll.contentSize = CGSize(width: 402, height: 68)
        scroll.contentOffset.y = -170
        window.addSubview(scroll)
        PullDownSearchLists.register(scroll) { empty }
        PullDownSearchLists.waitForRows(scroll)

        PullDownSearchLists.contentChanged(scroll)
        #expect(scroll.contentOffset.y == -170, "still empty: the drawer stays open")
        empty = false
        scroll.contentSize.height = 400
        PullDownSearchLists.contentChanged(scroll)
        #expect(scroll.contentOffset.y == -170 + Self.field, "the rows came: the field tucks")
        scroll.contentOffset.y = -170
        PullDownSearchLists.contentChanged(scroll)
        #expect(scroll.contentOffset.y == -170, "once: a later change tucks nothing")
    }

    /// The drawer reads as tucked from the list's top inset, short of the open one by the field. The field's own
    /// bounds keep their 44 pt while it is tucked, so a reveal that read them never fired (the list bench's empty
    /// still ledger, 2026-12-22: `reveal.check:54:44:-116:116`, the drawer closed over the empty screen).
    @Test func theDrawerIsTuckedWhenTheTopInsetLostTheField() {
        let (savedField, savedTop) = (PullDownSearchLists.fieldHeight, PullDownSearchLists.openTop)
        defer { (PullDownSearchLists.fieldHeight, PullDownSearchLists.openTop) = (savedField, savedTop) }
        PullDownSearchLists.fieldHeight = Self.field
        PullDownSearchLists.openTop = 170
        #expect(PullDownSearchLists.isTucked(Self.short()))
        let open = Self.short()
        open.contentInset.top = 170
        open.contentOffset.y = -170
        #expect(!PullDownSearchLists.isTucked(open))
        PullDownSearchLists.openTop = 0
        #expect(!PullDownSearchLists.isTucked(Self.short()), "no tuck yet: nothing to reveal")
    }

    /// An empty list's scroll view at its top, under the bar with the field tucked (registered as empty).
    static func short() -> UIScrollView {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentInset = UIEdgeInsets(top: 116, left: 0, bottom: 83, right: 0)
        scroll.contentSize = CGSize(width: 402, height: 68)
        scroll.contentOffset.y = -116
        PullDownSearchLists.register(scroll) { true }
        return scroll
    }
}
#endif
