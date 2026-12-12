@testable import CmuxNextAgentPane
import CmuxNextSettings
import Testing

/// A viewer's annotation change reaches a chat only when it is about what the viewer shows (a file,
/// a repository's diff) and bounded (ViewerAnnotationRelay.checkedId).
@MainActor
struct ViewerAnnotationRelayTests {
    private func put(path: String, text: String = "words", id: String = "a1", op: String = "put") -> JSONValue {
        ["op": .string(op), "annotation": [
            "id": .string(id), "text": .string(text),
            "source": ["messageId": .string("file:\(path)"), "startOffset": 0, "endOffset": 5],
            "where": ["kind": "file", "path": .string(path)],
        ]]
    }

    @Test func aPutOrSendOfThisFileIsTaken() {
        #expect(ViewerAnnotationRelay.checkedId(of: put(path: "/repo/README.md"), scope: .file(path: "/repo/README.md")) == "a1")
        #expect(ViewerAnnotationRelay.checkedId(of: put(path: "/repo/docs/../README.md", op: "send"), scope: .file(path: "/repo/README.md")) == "a1")
    }

    @Test func anAnnotationOfAnotherFileIsRefused() {
        #expect(ViewerAnnotationRelay.checkedId(of: put(path: "/repo/other.md"), scope: .file(path: "/repo/README.md")) == nil)
    }

    @Test func anUnknownOpOrAnUnboundedChangeIsRefused() {
        #expect(ViewerAnnotationRelay.checkedId(of: put(path: "/r.md", op: "drop"), scope: .file(path: "/r.md")) == nil)
        #expect(ViewerAnnotationRelay.checkedId(of: put(path: "/r.md", text: ""), scope: .file(path: "/r.md")) == nil)
        let long = String(repeating: "x", count: ViewerAnnotationRelay.maximumText + 1)
        #expect(ViewerAnnotationRelay.checkedId(of: put(path: "/r.md", text: long), scope: .file(path: "/r.md")) == nil)
        let longId = String(repeating: "i", count: ViewerAnnotationRelay.maximumId + 1)
        #expect(ViewerAnnotationRelay.checkedId(of: put(path: "/r.md", id: longId), scope: .file(path: "/r.md")) == nil)
    }

    private func diffPut(root: String, path: String) -> JSONValue {
        ["op": "put", "annotation": [
            "id": "d1", "text": "let x = 1",
            "where": ["kind": "diff", "root": .string(root), "path": .string(path), "side": "additions", "startLine": 4, "endLine": 4],
        ]]
    }

    /// A diff page's annotation names its repository and a file inside it.
    @Test func aDiffAnnotationNeedsAFileOfItsRepository() {
        #expect(ViewerAnnotationRelay.checkedId(of: diffPut(root: "/repo", path: "/repo/a.swift"), scope: .diff(root: "/repo")) == "d1")
        #expect(ViewerAnnotationRelay.checkedId(of: diffPut(root: "/repo", path: "/repo/a.swift"), scope: .diff(root: "/other")) == nil)
        #expect(ViewerAnnotationRelay.checkedId(of: diffPut(root: "/repo", path: "/repository/a.swift"), scope: .diff(root: "/repo")) == nil)
        #expect(ViewerAnnotationRelay.checkedId(of: diffPut(root: "/repo", path: "/repo/../etc/hosts"), scope: .diff(root: "/repo")) == nil)
        // A file annotation is never a diff page's, nor the reverse.
        #expect(ViewerAnnotationRelay.checkedId(of: put(path: "/repo/a.swift"), scope: .diff(root: "/repo")) == nil)
        #expect(ViewerAnnotationRelay.checkedId(of: diffPut(root: "/repo", path: "/repo/a.swift"), scope: .file(path: "/repo/a.swift")) == nil)
    }

    @Test func aRemoveNeedsOnlyItsId() {
        #expect(ViewerAnnotationRelay.checkedId(of: ["op": "remove", "id": "a1"], scope: .file(path: "/r.md")) == "a1")
        #expect(ViewerAnnotationRelay.checkedId(of: ["op": "remove"], scope: .file(path: "/r.md")) == nil)
    }

    /// A file no live chat opened still takes "Add to chat": the put and a comment are kept by the
    /// viewer (taken, so its comment editor stays open), and the send goes to the fallback path (Chief's
    /// quote) with its comment.
    @Test func withNoChatTheViewerKeepsItAndTheSendGoesToTheUnownedPath() {
        var sent: [JSONValue] = []
        let relay = ViewerAnnotationRelay(chat: { _ in nil }, fallback: { sent.append($0); return true })
        let scope = ViewerAnnotationScope.file(path: "/r.md")
        #expect(relay.annotate(put(path: "/r.md"), scope: scope, owner: .opener(path: "/r.md")))
        #expect(relay.annotate(put(path: "/r.md"), scope: scope, owner: nil))
        #expect(relay.annotate(["op": "remove", "id": "a1"], scope: scope, owner: nil))
        #expect(sent.isEmpty)
        var send = put(path: "/r.md", op: "send")
        if case .object(var change) = send, case .object(var annotation)? = change["annotation"] {
            annotation["annotation"] = "tighten this"
            change["annotation"] = .object(annotation)
            send = .object(change)
        }
        #expect(relay.annotate(send, scope: scope, owner: nil))
        #expect(sent.count == 1 && sent.first?["annotation"] == "tighten this" && sent.first?["text"] == "words")
    }

    /// Without a fallback path, a send no chat can take is refused, so the viewer keeps it.
    @Test func withNoChatAndNoUnownedPathASendIsRefused() {
        let relay = ViewerAnnotationRelay { _ in nil }
        #expect(!relay.annotate(put(path: "/r.md", op: "send"), scope: .file(path: "/r.md"), owner: nil))
    }

    /// A viewer gets its file's list when it subscribes and after each chat report; another file's
    /// viewer gets nothing.
    @Test func aChatReportReachesTheViewersOfItsFile() {
        let relay = ViewerAnnotationRelay { _ in nil }
        var shown: [JSONValue] = [], other: [JSONValue] = []
        let stop = relay.listen(scope: { .file(path: "/r.md") }) { shown.append($0) }
        _ = relay.listen(scope: { .file(path: "/o.md") }) { other.append($0) }
        #expect(shown.count == 1 && other.count == 1)
        guard let annotation = put(path: "/r.md")["annotation"] else { return }
        relay.report(session: "s1", list: [annotation])
        #expect(shown.count == 2 && other.count == 1)
        #expect(shown.last?["annotations"]?.arrayValue?.first?["id"] == "a1")
        stop()
        relay.report(session: "s1", list: [])
        #expect(shown.count == 2)
    }

    /// A browser pick names its tab: only that tab's page takes it, and each pick's chat number comes
    /// back by its selector (BrowserPickAnnotations).
    @Test func aBrowserPickBelongsToItsTabAndKeepsTheChatNumber() {
        let pick: JSONValue = ["op": "put", "annotation": [
            "id": "design-1", "text": "Sign in",
            "where": ["kind": "browser", "tab": "tab-a", "url": "https://example.com", "selector": "#login"],
        ]]
        #expect(ViewerAnnotationRelay.checkedId(of: pick, scope: .browser(tab: "tab-a")) == "design-1")
        #expect(ViewerAnnotationRelay.checkedId(of: pick, scope: .browser(tab: "tab-b")) == nil)
        let reported: JSONValue = ["id": "design-1", "number": 3, "where": ["kind": "browser", "tab": "tab-a", "selector": "#login"]]
        #expect(BrowserPickAnnotations.numbers(in: [reported]) == ["#login": 3])
    }

    /// A pick a chat held and then let go of (removed or sent) is released; one no chat echoed yet is not.
    @Test func aPickTheChatLetGoOfIsReleased() {
        let relay = ViewerAnnotationRelay { _ in nil }
        let picks = BrowserPickAnnotations(relay: relay)
        var released: [[String]] = [], numbers: [[String: Int]] = []
        picks.follow(tab: "tab-a", numbers: { numbers.append($0) }, released: { released.append($0) })
        let item: JSONValue = ["id": "design-1", "text": "Sign in", "number": 1,
                               "where": ["kind": "browser", "tab": "tab-a", "url": "https://example.com", "selector": "#login"]]
        relay.report(session: "s1", list: [item])
        #expect(numbers.last == ["#login": 1] && released.isEmpty)
        relay.report(session: "s1", list: [])
        #expect(released == [["design-1"]])
        picks.stop(tab: "tab-a")
        relay.report(session: "s1", list: [item])
        #expect(numbers.count == 3)
    }

    /// A pick with no text (an icon, an image) reads as its selector, never as its chip name, which
    /// repeats the pin number and the comment.
    @Test func aPickWithNoTextReadsAsItsSelector() {
        #expect(BrowserPickAnnotations.text(quote: "Sign in", selector: "#login", name: "1 · bigger") == "Sign in")
        #expect(BrowserPickAnnotations.text(quote: " ", selector: "body > div > svg", name: "2 · bigger icon") == "body > div > svg")
        #expect(BrowserPickAnnotations.text(quote: "", selector: "", name: "3 · region · example.com") == "3 · region · example.com")
    }
}
