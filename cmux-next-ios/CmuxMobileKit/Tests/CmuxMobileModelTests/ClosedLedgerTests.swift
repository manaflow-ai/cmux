import Foundation
import Testing
@testable import CmuxMobileModel

/// T50: what the Mac said it closed (`ClosedLedger`), the line the phone says about it
/// (`CloseNotice`), and the workspace row kept until its page has left the screen.
@Suite struct ClosedLedgerTests {
    static let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func aClosedTabIsKnownByItsCause() {
        var ledger = ClosedLedger()
        ledger.note(tabs: ["s1": "w1", "s2": "w1"], workspaces: [], exited: ["s2"], at: Self.t0)
        #expect(ledger.tab("s1") == .closed)
        #expect(ledger.tab("s2") == .processExited)
        #expect(ledger.tab("s3") == nil, "a tab the Mac did not say it closed is only missing")
        #expect(ledger.workspace("w1") == nil, "closing tabs does not close their workspace")
    }

    @Test func aWorkspaceItsLastProgramTookClosedForThatReason() {
        var ledger = ClosedLedger()
        ledger.note(tabs: ["s1": "w1"], workspaces: ["w1"], exited: ["s1"], at: Self.t0)
        ledger.note(tabs: ["s9": "w2"], workspaces: ["w2"], at: Self.t0)
        #expect(ledger.workspace("w1") == .processExited)
        #expect(ledger.workspace("w2") == .closed)
    }

    @Test func aCloseIsForgottenAfterItsMemory() {
        var ledger = ClosedLedger()
        ledger.note(tabs: ["s1": "w1"], workspaces: ["w9"], at: Self.t0)
        ledger.note(tabs: ["s2": "w1"], workspaces: [], at: Self.t0.addingTimeInterval(ClosedLedger.memory + 1))
        #expect(ledger.tab("s1") == nil, "an id a restarted Mac hands out again is not taken for the closed one")
        #expect(ledger.workspace("w9") == nil)
        #expect(ledger.tab("s2") == .closed)
    }

    @Test func theLedgerStaysBounded() {
        var ledger = ClosedLedger()
        for n in 0..<(ClosedLedger.limit + 40) {
            ledger.note(tabs: ["s\(n)": "w"], workspaces: [], at: Self.t0.addingTimeInterval(Double(n) / 1_000))
        }
        #expect(ledger.tabs.count == ClosedLedger.limit)
        #expect(ledger.tab("s0") == nil, "the oldest go first")
        #expect(ledger.tab("s\(ClosedLedger.limit + 39)") == .closed)
    }

    @Test func theNoticeSaysWhatClosedAndWhere() {
        let closed = CloseNotice(subject: .tab, title: "server", macName: "Mac Studio", reason: .closed(.closed))
        #expect(closed.text == "“server” was closed on Mac Studio")
        let exited = CloseNotice(subject: .tab, title: "server", macName: "Mac Studio", reason: .closed(.processExited))
        #expect(exited.text == "“server” closed when its process exited")
        let gone = CloseNotice(subject: .workspace, title: "strip", macName: "Mac Studio", reason: .gone)
        #expect(gone.text == "“strip” is no longer on Mac Studio")
        let nameless = CloseNotice(subject: .workspace, title: "  ", macName: "Mac Studio", reason: .closed(.closed))
        #expect(nameless.text == "A workspace was closed on Mac Studio")
    }

    /// T64 (Aziz, 2026-12-07: "better off being a triangle /!\ as it's simpler and more familiar"):
    /// every close notice leads with the warning triangle, whatever closed and why.
    @Test func everyNoticeLeadsWithTheWarningTriangle() {
        for subject in [CloseNotice.Subject.tab, .workspace] {
            for reason in [CloseNotice.Reason.closed(.closed), .closed(.processExited), .gone] {
                for title in ["server", ""] {
                    for draft in [nil, "npm run deploy"] {
                        let notice = CloseNotice(subject: subject, title: title, macName: "Mac Studio", reason: reason, draft: draft)
                        #expect(notice.symbol == "exclamationmark.triangle", "\(subject) \(reason) \(title) \(draft ?? "-")")
                    }
                }
            }
        }
    }

    @Test func unsentTextIsOfferedAndKeptUntilDismissed() {
        let plain = CloseNotice(subject: .tab, title: "zsh", macName: "Mac", reason: .closed(.closed))
        #expect(plain.draft == nil && plain.actionTitle == nil && plain.detail == nil)
        #expect(plain.lifetime != nil, "a line with nothing to keep goes on its own")
        let blank = CloseNotice(subject: .tab, title: "zsh", macName: "Mac", reason: .closed(.closed), draft: " \n ")
        #expect(blank.draft == nil, "whitespace is not a draft")
        let draft = CloseNotice(subject: .tab, title: "zsh", macName: "Mac", reason: .closed(.closed), draft: "npm run deploy")
        #expect(draft.draft == "npm run deploy")
        #expect(draft.actionTitle == "Copy Text")
        #expect(draft.detail != nil)
        #expect(draft.lifetime == nil, "the only copy of the text never goes on a timer")
    }

    @MainActor @Test func theWorkspaceOnScreenKeepsItsRowUntilItsPageLeaves() {
        let store = AppStore.mock(tabMemory: .inMemory())
        store.now = { Self.t0 }
        let mac = "mac-studio"
        let others = store.workspaces.filter { $0.macID == mac && $0.id != "ws-cmux" && $0.id != "ws-web" }
        store.workspaceOnScreen = "ws-cmux"
        let revision = store.closedRevision
        store.noteClosed(macID: mac, tabs: ["t-zsh": "ws-cmux"], workspaces: ["ws-cmux", "ws-web"])
        #expect(store.closedRevision != revision, "a page on what closed hears of it")
        #expect(store.closedWorkspace("ws-cmux", macID: mac) == .closed)
        #expect(store.closedTab("t-zsh", macID: mac) == .closed)
        #expect(store.closedTab("t-zsh", macID: "another-mac") == nil, "per Mac")
        store.replaceWorkspaces(macID: mac, with: others)
        #expect(store.workspace(id: "ws-cmux") != nil, "the row on screen stays until its page has gone")
        #expect(store.workspace(id: "ws-web") == nil, "a workspace not on screen goes with the list")
        store.releaseClosedRow("ws-cmux")
        #expect(store.workspace(id: "ws-cmux") == nil)
        store.replaceWorkspaces(macID: mac, with: others)
        #expect(store.workspace(id: "ws-cmux") == nil, "released for good")
    }

    @Test func aNoticeTakingAnothersPlaceKeepsItsUnsentText() {
        let first = CloseNotice(subject: .tab, title: "zsh", macName: "Mac", reason: .closed(.closed), draft: "npm run deploy")
        let plain = CloseNotice(subject: .tab, title: "logs", macName: "Mac", reason: .closed(.closed))
        #expect(plain.replacing(first).draft == "npm run deploy", "the older text comes along")
        #expect(plain.replacing(first).lifetime == nil, "and so it waits for the person")
        let second = CloseNotice(subject: .workspace, title: "cmux", macName: "Mac", reason: .closed(.closed), draft: "git push")
        #expect(second.replacing(first).draft == "npm run deploy\n\ngit push")
        #expect(second.replacing(second).draft == "git push", "itself: nothing twice")
        #expect(second.replacing(nil) == second)
        #expect(plain.replacing(CloseNotice(subject: .tab, title: "a", macName: "Mac", reason: .gone)).draft == nil)
    }
}
