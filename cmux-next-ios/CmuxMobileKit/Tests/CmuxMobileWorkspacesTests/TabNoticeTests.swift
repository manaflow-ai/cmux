import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The workspace toast says what happened in one plain line, never the Mac's internal reason.
@Suite struct TabNoticeTests {
    let mac = "Aziz's MacBook Pro"

    @Test func aRefusedFolderIsPlainLanguage() {
        let notice = TabNotice(action: .open(.agentChat), macName: mac,
                               reason: "cwd is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder")
        // T45: the Mac's refusal in plain words, never a phone rule ("from your iPhone").
        #expect(notice.text == "Aziz's MacBook Pro didn't open an agent chat in this folder.")
        #expect(notice.detail.contains("webRoots"))
        let terminal = TabNotice(action: .open(.terminal), macName: mac, reason: "cwd is refused")
        #expect(terminal.text == "Aziz's MacBook Pro didn't open a terminal in this folder.")
    }

    @Test func offlineAsksToConnect() {
        #expect(TabNotice(action: .open(.agentChat), macName: mac, reason: "The request timed out.").text
            == "Connect to Aziz's MacBook Pro first.")
        #expect(TabNotice(action: .close(title: "zsh"), macName: mac, reason: "link is down").text == "Connect to Aziz's MacBook Pro first.")
    }

    @Test func otherRefusals() {
        #expect(TabNotice(action: .open(.browser), macName: mac, reason: "workspace not found").text
            == "This workspace is no longer on Aziz's MacBook Pro.")
        #expect(TabNotice(action: .open(.agentChat), macName: mac, reason: "not_admitted").text
            == "Aziz's MacBook Pro didn't open an agent chat.")
        #expect(TabNotice(action: .open(.agentChat), macName: mac, reason: "no pane").text
            == "Couldn't open an agent chat on Aziz's MacBook Pro.")
        #expect(TabNotice(action: .open(.terminal), macName: mac, reason: "no pane").text
            == "Couldn't open a terminal on Aziz's MacBook Pro.")
        #expect(TabNotice(action: .close(title: "zsh"), macName: mac, reason: "tab is busy").text == "Couldn't close zsh.")
    }

    /// The model-agnostic entry (the Mac's New Agent Chat) reads as "an agent chat".
    @Test func theAgentEntryReadsPlainly() {
        let notice = TabNotice(action: .open(.agentChat), macName: mac, reason: "cwd is refused: webRoots")
        #expect(notice.text == "Aziz's MacBook Pro didn't open an agent chat in this folder.")
        #expect(TabNotice(action: .open(.agentChat), macName: mac, reason: "forbidden").text
            == "Aziz's MacBook Pro didn't open an agent chat.")
    }

    @Test func noToastCarriesTheRawReason() {
        let reasons = ["cwd is refused: webRoots", "tab is busy", "no pane", "unauthorized 401", "socket closed"]
        for reason in reasons {
            for action in [TabNotice.Action.open(.agentChat), .close(title: "zsh")] {
                let text = TabNotice(action: action, macName: mac, reason: reason).text
                #expect(!text.contains(reason))
                #expect(!text.contains(":"))
                #expect(!text.contains("iPhone"), "no phone-only refusal: \(text)")
            }
        }
    }

    /// Each refusal is one catalog sentence (before: "Couldn't \(verb) \(title)." from English pieces,
    /// and "an agent chat" parsed out of the menu's English title).
    @Test func everyVerbIsAWholeSentence() {
        #expect(TabNotice(action: .other(verb: .fork, title: "Claude"), macName: mac, reason: "busy").text == "Couldn't fork Claude.")
        #expect(TabNotice(action: .other(verb: .openTerminalFor, title: "Teams"), macName: mac, reason: "busy").text
            == "Couldn't open a terminal for Teams.")
        #expect(TabNotice(action: .other(verb: .switchTo, title: "Screen 2"), macName: mac, reason: "busy").text == "Couldn't switch to Screen 2.")
        #expect(TabNotice(action: .other(verb: .unzoom, title: "Pane 2"), macName: mac, reason: "busy").text == "Couldn't unzoom Pane 2.")
        #expect(TabNotice(action: .fixed(.equalizeSplits), macName: mac, reason: "busy").text == "Couldn't equalize the splits.")
        #expect(TabNotice(action: .fixed(.openNewScreen), macName: mac, reason: "busy").text == "Couldn't open a new screen.")
        #expect(TabNotice(action: .fixed(.openTabInGroup), macName: mac, reason: "busy").text == "Couldn't open a tab in the group.")
        #expect(TabNotice(action: .group("Rename Tab Group…"), macName: mac, reason: "busy").text
            == "Rename Tab Group didn't work on Aziz's MacBook Pro.")
        #expect(TabNotice(action: .open(.browser), macName: mac, reason: "cwd is refused").text
            == "Aziz's MacBook Pro didn't open a browser in this folder.")
        for verb in TabNotice.Verb.allCases {
            let text = TabNotice(action: .other(verb: verb, title: "X"), macName: mac, reason: "busy").text
            #expect(text.hasPrefix("Couldn't ") && text.hasSuffix(" X."), "\(verb): \(text)")
        }
    }

    /// Callers pass a typed verb; a free English verb string can't come back.
    @Test func noCallerPassesAnEnglishVerb() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CmuxMobileWorkspaces")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            // Any quote inside the verb argument, a ternary of two strings included (`pinned ? "pin" : "unpin"`).
            #expect(text.range(of: #"doing: [^,]*""#, options: .regularExpression) == nil, "\(file.lastPathComponent)")
            #expect(!text.contains("onMac(\""), "\(file.lastPathComponent)")
            #expect(!text.contains("verb: \""), "\(file.lastPathComponent)")
        }
    }

    #if os(iOS)
    /// The same lookups TabNotice makes, read in German (WorkspacesPlainCopyTests' pattern).
    @Test func germanComesFromTheCatalog() {
        let german = Locale(identifier: "de")
        #expect(PlainCopy.text("mobile.tabs.notice.couldnt.fork", "Couldn't fork \("Claude").", german)
            == "Claude konnte nicht geforkt werden.")
        #expect(PlainCopy.text("mobile.tabs.notice.couldnt.equalizeSplits", "Couldn't equalize the splits.", german)
            == "Die Teilungen konnten nicht angeglichen werden.")
    }
    #endif
}
