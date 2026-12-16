import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A long body (acpmux's background-command notice with its output) opens folded to a short preview and
/// opens a chunk at a time, so no tap lays out more than a chunk (Aziz, 2026-12-14).
@Suite struct ChatLongFoldTests {
    func notice(lines: Int) -> String {
        var text = "[notice from acpmux] Background command finished: cargo test (exit 0). Last \(lines) lines of its output:\n"
        for index in 0..<lines { text += "test bench::row_\(index) ... ok (\(index * 7 % 900) ms) $PWD/target/debug\n" }
        return text
    }

    @Test func shortBodiesDoNotFold() {
        #expect(!ChatLongFold.folds("Done. The bench passed."))
        #expect(!ChatLongFold.folds(Array(repeating: "line", count: 16).joined(separator: "\n")))
    }

    @Test func longOrManyLinedBodiesFold() {
        #expect(ChatLongFold.folds(String(repeating: "word ", count: 400)))
        #expect(ChatLongFold.folds(Array(repeating: "l", count: 17).joined(separator: "\n")))
        #expect(ChatLongFold.folds(notice(lines: 20)))
    }

    @Test func previewIsTheHeadCutAtALine() {
        let text = notice(lines: 2_000)
        let shown = ChatLongFold.shown(text, level: 0)
        #expect(text.hasPrefix(shown.text))
        #expect(shown.text.utf8.count <= ChatLongFold.previewBytes)
        #expect(shown.text.split(separator: "\n").count <= ChatLongFold.previewLines)
        #expect(!shown.isWhole)
        #expect(shown.restLines > 1_900)
        // Lines of a paragraph are not what the reader sees as lines: no count.
        #expect(ChatLongFold.moreDetail(shown) == nil)
    }

    /// acpmux's notice as the app draws it (`AgentIncoming.fencingOutput`): the preview is its head, cut to
    /// about three lines, and the output's first lines as a whole code block, with how many are left.
    @Test func aNoticePreviewShowsTheFirstLinesOfItsOutput() {
        let head = "[notice from acpmux] Background command finished: " + String(repeating: "cd ~/Development/cmux-wt && ", count: 20)
        let output = (0..<20).map { "test bench::row_\($0) ... ok" }.joined(separator: "\n")
        let text = head + "Last 20 lines of its output:\n\n```text\n" + output + "\n```"
        let shown = ChatLongFold.shown(text, level: 0)
        #expect(shown.endsInCode)
        #expect(shown.text.hasSuffix("```text\ntest bench::row_0 ... ok\ntest bench::row_1 ... ok\ntest bench::row_2 ... ok\ntest bench::row_3 ... ok\n```"))
        #expect(shown.text.contains("…"))
        #expect(shown.text.utf8.count < ChatLongFold.headBytes + 180)
        #expect(shown.restLines == 16)
        #expect(ChatLongFold.moreDetail(shown) == "16 more lines")
        #expect(!shown.isWhole)
        // Open, the whole body.
        #expect(ChatLongFold.shown(text, level: 1).text == text)
    }

    @Test func aShortOutputIsNotPreviewedAsOutput() {
        let text = String(repeating: "word ", count: 400) + "\n```text\nok\n```"
        #expect(ChatLongFold.outputPreview(text) == nil)
    }

    @Test func eachLevelShowsAChunkMoreUntilWhole() {
        let text = notice(lines: 600)
        var previous = ChatLongFold.shown(text, level: 0).text.utf8.count
        var level = 1
        while true {
            let shown = ChatLongFold.shown(text, level: level)
            #expect(text.hasPrefix(shown.text))
            #expect(shown.text.utf8.count > previous)
            #expect(shown.text.utf8.count <= level * ChatLongFold.chunkBytes)
            previous = shown.text.utf8.count
            if shown.isWhole { break }
            level += 1
            #expect(level < 50)
            if level >= 50 { break }
        }
        #expect(ChatLongFold.shown(text, level: level).text == text)
    }

    @Test func neverCutsInsideACharacter() {
        let text = String(repeating: "é🙂中", count: 1_000)
        let shown = ChatLongFold.shown(text, level: 0)
        #expect(text.hasPrefix(shown.text))
        #expect(!shown.text.isEmpty)
    }

    @Test func anOpenCodeFenceIsClosed() {
        let text = "Output:\n```\n" + Array(repeating: "x = 1", count: 400).joined(separator: "\n") + "\n```\n"
        let shown = ChatLongFold.shown(text, level: 0)
        #expect(shown.text.hasSuffix("\n```"))
    }

    @MainActor @Test func levelCountsOpenChunks() {
        let disclosures = ChatDisclosures()
        #expect(ChatLongFold.level(rowID: "r", in: disclosures) == 0)
        disclosures.set(ChatLongFold.key(rowID: "r"), true)
        #expect(ChatLongFold.level(rowID: "r", in: disclosures) == 1)
        disclosures.set(ChatLongFold.chunkKey(rowID: "r", 1), true)
        disclosures.set(ChatLongFold.chunkKey(rowID: "r", 2), true)
        #expect(ChatLongFold.level(rowID: "r", in: disclosures) == 3)
        #expect(ChatLongFold.level(rowID: "r", in: nil) == 0)
    }

    @Test func noticeOutputDrawsAsCode() {
        let text = "[notice from acpmux] Background command finished: bench (exit 0)\nLast 2 lines of its output:\nW=$PWD; F=$(mktemp)\nmed 9.38 p50 151"
        let fenced = AgentIncoming.fencingOutput(text)
        #expect(fenced.hasSuffix("```text\nW=$PWD; F=$(mktemp)\nmed 9.38 p50 151\n```"))
        #expect(fenced.contains("Last 2 lines of its output:\n\n```"))
        #expect(AgentIncoming.fencingOutput("no output here") == "no output here")
        let ticks = AgentIncoming.fencingOutput("Last 1 lines of its output:\n```x```")
        #expect(ticks.hasSuffix("\n````"))
    }

    /// Only a notice folds: an agent's long message is the agent's work and draws whole (Aziz, 2026-12-15).
    @Test func onlyANoticeFolds() throws {
        func json(_ string: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(string.utf8)) }
        let long = notice(lines: 80)
        let notice = try json(#"{"kind":"notice","from":"acpmux","fromName":"acpmux","notice":{"sender":"acpmux","severity":"info"}}"#)
        #expect(AgentIncoming.parse(text: long, provenance: notice)?.isNotice == true)
        let agent = try json(#"{"kind":"agent_message","from":"acp:s-1","fromName":"lane-wg"}"#)
        let message = AgentIncoming.parse(text: long, provenance: agent)
        #expect(message != nil)
        #expect(message?.isNotice == false)
        // An older payload, decoded without the field, is not a notice.
        var old = try #require(message)
        old.notice = nil
        let decoded = try JSONDecoder().decode(AgentIncoming.self, from: JSONEncoder().encode(old))
        #expect(!decoded.isNotice)
    }

    /// Folded, a long notice is one line: its title without the `[notice from …]` head or the output,
    /// how many lines it holds, and a nonzero exit as a failure (Aziz, 2026-12-15: "the most minimal
    /// presentation, like the CLI and apps do").
    @Test func foldedNoticeIsOneLine() {
        let raw = ChatLongFold.summary(notice(lines: 2_000))
        #expect(raw.title == "Background command finished: cargo test (exit 0).")
        #expect(raw.lines == 2_001)
        #expect(!raw.failed)

        let fenced = AgentIncoming.fencingOutput(notice(lines: 20).replacingOccurrences(of: "(exit 0)", with: "(exit 101)"))
        let failed = ChatLongFold.summary(fenced)
        #expect(failed.title == "Background command finished: cargo test (exit 101).")
        #expect(failed.lines == 21)
        #expect(failed.failed)

        let titled = ChatLongFold.summary("**Background command finished: make (exit 0; this command's exit may not be its own)**\n\nLast 3 lines of its output:")
        #expect(titled.title == "Background command finished: make (exit 0; this command's exit may not be its own)")
        #expect(!titled.failed)
    }
}
