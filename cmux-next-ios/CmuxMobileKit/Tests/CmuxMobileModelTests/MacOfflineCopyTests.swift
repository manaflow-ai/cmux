import CmuxMobileModel
import Foundation
import Testing

/// I37 (2026-12-03): Home and Workspaces say an offline Mac in one set of words
/// (``MacOfflineCopy``). These fail if either tab writes its own copy again.
@Suite struct MacOfflineCopyTests {
    @Test func homeAndWorkspacesSayTheSameThing() {
        let home = MacOfflineCopy(macName: "Studio", shows: .conversations)
        let workspaces = MacOfflineCopy(macName: "Studio", shows: .workspaces)
        #expect(home.title == "Studio is offline")
        #expect(workspaces.title == home.title)
        #expect(home.message == "Open cmux on it to see its conversations.")
        #expect(workspaces.message == "Open cmux on it to see its workspaces.")
        #expect(MacOfflineCopy.symbol == "moon.zzz")
    }

    @Test func aLastSeenLineComesFirst() {
        let copy = MacOfflineCopy(macName: "Studio", shows: .workspaces, lastSeen: "Last seen 5m ago")
        #expect(copy.message == "Last seen 5m ago. Open cmux on it to see its workspaces.")
    }

    /// A Mac that said why it went says exactly that, the same on both tabs (Aziz, 2026-12-04: the
    /// phone says exactly why a Mac is unreachable).
    @Test func eachReasonSaysWhyAndWhatToDo() {
        let expected: [(MacOfflineReason, String, String, String)] = [
            (.quit, "cmux isn't open on Studio", "Open cmux on Studio to use it from here.", "app.dashed"),
            (.sleep, "Studio is asleep", "Wake it to use it.", "moon.zzz"),
            (.connectionsOff, "iPhone connections are off on Studio",
             "Turn on Settings > Mobile > Allow iPhone Connections on Studio.", "iphone.slash"),
            (.signedOut, "Studio is signed out of cmux", "Sign in on Studio.", "person.crop.circle.badge.xmark"),
        ]
        for (reason, title, message, symbol) in expected {
            let home = MacOfflineCopy(macName: "Studio", shows: .conversations, reason: reason)
            let workspaces = MacOfflineCopy(macName: "Studio", shows: .workspaces, reason: reason)
            #expect(home.title == title)
            #expect(home.message == message)
            #expect(home.symbol == symbol)
            #expect(workspaces == home, "\(reason): both tabs say it alike")
            #expect(MacOfflineCopy(macName: "Studio", shows: .workspaces, lastSeen: "Last seen 5m ago", reason: reason).message
                    == "Last seen 5m ago. \(message)")
        }
    }

    /// Without a reason the words are unchanged, and they never claim the Mac sleeps (Aziz,
    /// 2026-11-25: "it says mac is asleep incorrect").
    @Test func noReasonSaysOnlyOffline() {
        let copy = MacOfflineCopy(macName: "Studio", shows: .workspaces, lastSeen: "Last seen 5m ago")
        #expect(copy.title == "Studio is offline")
        #expect(copy.message == "Last seen 5m ago. Open cmux on it to see its workspaces.")
        #expect(copy.symbol == MacOfflineCopy.symbol)
        #expect(!copy.title.contains("asleep") && !copy.message.contains("asleep"))
    }

    /// The empty state's words live only in ``MacOfflineCopy``: neither tab spells them itself.
    /// (Other surfaces' "… is offline" lines, a terminal's or a screen share's, are their own.)
    @Test func noTabWritesItsOwnOfflineCopy() throws {
        let kit = NoRawTimeoutCopyTests.sources
        let enumerator = try #require(FileManager.default.enumerator(at: kit, includingPropertiesForKeys: nil))
        var hits: [String] = []
        for case let file as URL in enumerator where file.pathExtension == "swift" && file.lastPathComponent != "MacOfflineCopy.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                for literal in NoRawTimeoutCopyTests.literals(in: String(line))
                where Self.offlineWords.contains(where: literal.contains) {
                    hits.append("\(file.lastPathComponent):\(number + 1): \"\(literal)\"")
                }
            }
        }
        #expect(hits.isEmpty, "an offline Mac's words outside MacOfflineCopy:\n\(hits.joined(separator: "\n"))")
        let workspaces = try String(contentsOf: kit.appendingPathComponent("CmuxMobileWorkspaces/WorkspacesList.swift"), encoding: .utf8)
        #expect(workspaces.contains("MacOfflineCopy(macName:"))
        // Workspaces passes the Mac's reason on.
        #expect(workspaces.contains("reason: mac.offlineReason"))
        // The Chief tab (Home until 2026-12-06) has no list note of its own: its top toast is the
        // app's link banner, which says why the Mac went (`LiveCoordinator.offlineWhy`).
        let chief = try String(contentsOf: kit.appendingPathComponent("CmuxMobileShell/Screens.swift"), encoding: .utf8)
        #expect(chief.contains("linkNotice: { shell.banner"))
        let links = try String(contentsOf: kit.appendingPathComponent("CmuxMobileLive/LiveCoordinator+Links.swift"), encoding: .utf8)
        #expect(links.contains("func offlineWhy("))
    }

    /// Words only ``MacOfflineCopy`` (and the reasons' short words, ``MacOfflineReason``) spell.
    static let offlineWords = [
        "Open cmux on it to see its", "to use it from here", "Wake it to use it", "is signed out of cmux",
        "iPhone connections are off on", "Allow iPhone Connections on",
    ]
}
