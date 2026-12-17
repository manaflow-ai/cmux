#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Workspaces says why a Mac is offline when the Mac said (PROTOCOL.md "Why a Mac is offline";
/// Aziz, 2026-12-04): each offline Mac's fold line and glyph, the tap on one of its workspaces, the
/// header filtered to it, its empty state, and the all-offline note, which with one Mac that said why
/// says that Mac's own words and with several keeps "Your Macs are offline" (each fold its own reason).
@MainActor @Suite struct WorkspacesOfflineReasonTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var fiveMinutesAgo: Date { now.addingTimeInterval(-300) }

    func mac(_ id: String, _ name: String, _ reason: MacOfflineReason?) -> MacDevice {
        MacDevice(id: id, name: name, isOnline: false, lastSeenAt: fiveMinutesAgo, offlineReason: reason)
    }

    func ws(_ id: String, _ macID: String) -> Workspace {
        Workspace(id: id, macID: macID, title: id, directory: "~/x", tabs: [], lastActivityAt: now)
    }

    // MARK: Fold lines

    @Test func eachFoldLineSaysItsMacsReasonAndGlyph() throws {
        let expected: [(MacOfflineReason?, String, String)] = [
            (.quit, "cmux isn't open · Last seen 5m ago", "app.dashed"),
            (.sleep, "Asleep · Last seen 5m ago", "moon.zzz"),
            (.connectionsOff, "iPhone connections off · Last seen 5m ago", "iphone.slash"),
            (.signedOut, "Signed out · Last seen 5m ago", "person.crop.circle.badge.xmark"),
            // No reason: as before, and the generic glyph.
            (nil, "Last seen 5m ago", MacOfflineCopy.symbol),
        ]
        for (reason, text, symbol) in expected {
            let inbox = WorkspaceInbox(scope: .all, macs: [MacDevice(id: "on", name: "On", isOnline: true), mac("m", "Studio", reason)],
                                       workspaces: [ws("w", "m")])
            let fold = try #require(inbox.folds.first { $0.mac.id == "m" })
            let detail = WorkspacesList.foldDetail(fold, now: now)
            #expect(detail.text == text, "\(String(describing: reason))")
            #expect(detail.symbol == symbol, "\(String(describing: reason))")
        }
    }

    // MARK: The all-offline note

    /// One Mac, offline for a reason it gave: the note (over its kept rows, or the page's empty
    /// state) says that Mac's words, not "Your Macs are offline".
    @Test func oneMacSaysItsOwnReason() throws {
        for reason in MacOfflineReason.allCases {
            let studio = mac("m", "Studio", reason)
            let kept = WorkspaceInbox(scope: .all, macs: [studio], workspaces: [ws("w", "m")])
            #expect(kept.asleepNote == .overRows)
            #expect(kept.onlyOfflineMac == studio)
            let copy = MacOfflineCopy(macName: "Studio", shows: .workspaces, reason: reason)
            let over = WorkspacesList.allOfflineNote(only: kept.onlyOfflineMac, name: "Studio", overRows: true, now: now)
            #expect(over == .init(symbol: reason.symbol, title: copy.title, message: copy.message))
            let empty = WorkspaceInbox(scope: .all, macs: [studio], workspaces: [])
            #expect(empty.asleepNote == .emptyPage)
            let page = WorkspacesList.allOfflineNote(only: empty.onlyOfflineMac, name: "Studio", overRows: false, now: now)
            // The page's empty state also says when the Mac was last seen (no fold line says it there).
            let seen = MacOfflineCopy(macName: "Studio", shows: .workspaces, lastSeen: "Last seen 5m ago", reason: reason)
            #expect(page == .init(symbol: reason.symbol, title: seen.title, message: seen.message))
        }
        let asleep = WorkspacesList.allOfflineNote(only: mac("m", "Studio", .sleep), name: "Studio", overRows: true, now: now)
        #expect(asleep.title == "Studio is asleep")
        #expect(asleep.message == "Wake it to use it.")
    }

    /// Several Macs (or one that went without saying): "Your Macs are offline", never a guess.
    @Test func severalMacsOrNoReasonKeepTheGenericNote() {
        let both = WorkspaceInbox(scope: .all, macs: [mac("m1", "Studio", .quit), mac("m2", "Laptop", .sleep)],
                                  workspaces: [ws("w1", "m1"), ws("w2", "m2")])
        #expect(both.asleepNote == .overRows)
        #expect(both.onlyOfflineMac == nil)
        let several = WorkspacesList.allOfflineNote(only: both.onlyOfflineMac, name: nil, overRows: true, now: now)
        #expect(several.title == "Your Macs are offline")
        #expect(several.symbol == MacOfflineCopy.symbol)
        // Each fold says its own reason.
        #expect(both.folds.map { WorkspacesList.foldDetail($0, now: now).text }.sorted()
                == ["Asleep · Last seen 5m ago", "cmux isn't open · Last seen 5m ago"])
        let unsaid = WorkspaceInbox(scope: .all, macs: [mac("m", "Studio", nil)], workspaces: [])
        let note = WorkspacesList.allOfflineNote(only: unsaid.onlyOfflineMac, name: "Studio", overRows: false, now: now)
        #expect(note.title == "Your Macs are offline")
        #expect(!note.message.contains("asleep"))
        // A Mac online: no note, so no Mac to speak for.
        let online = WorkspaceInbox(scope: .all, macs: [MacDevice(id: "on", name: "On", isOnline: true), mac("m", "Studio", .quit)],
                                    workspaces: [ws("w", "m")])
        #expect(online.asleepNote == nil && online.onlyOfflineMac == nil)
    }

    // MARK: Tap, header, empty state

    @Test func tappingAWorkspaceOfAMacThatSaidWhySaysWhy() {
        let studio = mac("m", "Studio", .connectionsOff)
        let alert = WorkspacesList.unavailableAlert(studio, name: "Studio", workspace: ws("cmux", "m"), now: now)
        #expect(alert.title == "iPhone connections are off on Studio")
        #expect(alert.message == "Last seen 5m ago. Turn on Settings > Mobile > Allow iPhone Connections on Studio.")
        // No reason: unchanged.
        let plain = WorkspacesList.unavailableAlert(mac("m", "Studio", nil), name: "Studio", workspace: ws("cmux", "m"), now: now)
        #expect(plain.title == "Studio is offline")
        #expect(plain.message == "Last seen 5m ago. \u{201C}cmux\u{201D} opens when the Mac is awake with cmux running.")
    }

    @Test func theHeaderFilteredToTheMacSaysWhy() {
        #expect(WorkspacesList.scopedSubtitle(mac("m", "Studio", .signedOut), name: "Studio", now: now)
                == "Studio · Signed out · Last seen 5m ago")
        #expect(WorkspacesList.scopedSubtitle(mac("m", "Studio", nil), name: "Studio", now: now) == "Studio · Last seen 5m ago")
        #expect(WorkspacesList.scopedSubtitle(MacDevice(id: "m", name: "Studio", isOnline: true), name: "Studio", now: now)
                == "Studio · Online")
    }

    @Test func theMacsEmptyStateSaysWhy() {
        let copy = WorkspacesList.offlineCopy(mac("m", "Studio", .quit), name: "Studio", now: now)
        #expect(copy.title == "cmux isn't open on Studio")
        #expect(copy.message == "Last seen 5m ago. Open cmux on Studio to use it from here.")
        #expect(copy.symbol == "app.dashed")
        // An asleep Mac listed online carries no last-seen time: the reason alone.
        let asleep = MacDevice(id: "m", name: "Studio", isOnline: false, offlineReason: .sleep)
        #expect(WorkspacesList.offlineCopy(asleep, name: "Studio", now: now).message == "Wake it to use it.")
    }
}
#endif
