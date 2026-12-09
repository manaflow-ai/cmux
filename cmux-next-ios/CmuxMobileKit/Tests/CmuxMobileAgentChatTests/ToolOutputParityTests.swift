import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A tool call shows what the Mac's opened row shows (webviews direct/toolItems.ts `mergeToolItem`,
/// toolImages.ts): the images it returned, and its output where Codex and pi put it when there is
/// no content text. Before, the phone said "No output." for each of these.
struct ToolOutputParityTests {
    static func update(_ json: String) throws -> ACPSessionUpdate {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)).decoded(as: ACPSessionUpdate.self)
    }

    /// The calls a run of records folds to, as the store folds them (`tool_call` starts one, each
    /// `tool_call_update` applies to it).
    static func fold(_ records: [String]) throws -> ACPToolCall {
        var call: ACPToolCall?
        for record in records {
            switch try update(record) {
            case .toolCall(let started): call = started
            case .toolCallUpdate(let update): call?.apply(update)
            default: Issue.record("not a tool record: \(record)")
            }
        }
        return try #require(call)
    }

    static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    // MARK: Output where Codex and pi put it

    /// Codex's command that failed before it printed: its update carries no content, only
    /// `rawOutput.formatted_output` (the Mac's acpmux-preview fixture, seq 30).
    @Test func codexFormattedOutputIsTheOutput() throws {
        let call = try Self.fold([
            #"{"sessionUpdate":"tool_call","toolCallId":"call_read_0001","title":"sed -n 1,80p src/net/fetch.ts","kind":"execute","status":"in_progress","rawInput":{"command":["bash","-lc","sed -n 1,80p src/net/fetch.ts"]}}"#,
            #"{"rawOutput":{"exit_code":1,"formatted_output":"sed: src/net/fetch.ts: No such file or directory"},"status":"failed","toolCallId":"call_read_0001","sessionUpdate":"tool_call_update"}"#,
        ])
        #expect(call.outputText == "sed: src/net/fetch.ts: No such file or directory")
        #expect(call.exitCode == 1)
    }

    /// Content text wins over `formatted_output`, as on the Mac (Codex sends both while a command runs).
    @Test func contentTextWinsOverFormattedOutput() throws {
        let call = try Self.fold([
            #"{"sessionUpdate":"tool_call","toolCallId":"c1","title":"rg fetchJson","kind":"execute","status":"in_progress"}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"src/lib/http.ts:12"}}],"rawOutput":{"exit_code":0,"formatted_output":"stale"}}"#,
        ])
        #expect(call.outputText == "src/lib/http.ts:12")
    }

    /// pi's bash call prints only in `_meta.terminal_output.data`, each update the part printed since
    /// the last (acpmux hub/tool_shell.rs): the parts add up, and the exit comes in `rawOutput`.
    @Test func piTerminalOutputAddsUp() throws {
        let call = try Self.fold([
            #"{"sessionUpdate":"tool_call","toolCallId":"toolu_1","title":"cargo test -p demo","kind":"execute","status":"in_progress","rawInput":{"command":"cargo test -p demo","cwd":"/work/demo"},"_meta":{"terminal_info":{"terminal_id":"toolu_1","cwd":"/work/demo"}}}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_1","_meta":{"terminal_output":{"terminal_id":"toolu_1","data":"running 2 tests\n"}}}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_1","_meta":{"terminal_output":{"terminal_id":"toolu_1","data":"test greet ... FAILED\n"}}}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"toolu_1","status":"failed","rawOutput":{"exit_code":101},"_meta":{"terminal_output":{"terminal_id":"toolu_1","data":"test result: FAILED\n"},"terminal_exit":{"terminal_id":"toolu_1","exit_code":101,"signal":null}}}"#,
        ])
        #expect(call.outputText == "running 2 tests\ntest greet ... FAILED\ntest result: FAILED\n")
        #expect(call.exitCode == 101)
        #expect(!call.isRunning)
    }

    /// Codex's `terminal_output_delta` is not pi's `terminal_output`: its content already holds the
    /// whole output, so the delta is never added again.
    @Test func codexOutputDeltaIsNotAddedAgain() throws {
        let call = try Self.fold([
            #"{"sessionUpdate":"tool_call","toolCallId":"c1","title":"ls","kind":"execute","status":"in_progress"}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"c1","content":[{"type":"content","content":{"type":"text","text":"a\nb\n"}}],"_meta":{"terminal_output_delta":{"terminal_id":"c1","data":"b\n"}}}"#,
        ])
        #expect(call.outputText == "a\nb\n")
        #expect(call.terminalOutput == nil)
    }

    /// A transcript that spills to disk keeps what a terminal printed.
    @Test func terminalOutputSurvivesASpill() throws {
        var call = ACPToolCall(id: "t1", title: "make", kind: .execute)
        call.apply(ACPToolCallUpdate(toolCallId: "t1", terminalOutput: "built\n"))
        let back = try JSONDecoder().decode(ACPToolCall.self, from: JSONEncoder().encode(call))
        #expect(back.outputText == "built\n")
    }

    // MARK: Images

    /// Claude Code's Read of a PNG: text, then the image in a `content` wrapper.
    @Test func wrappedImageIsShown() throws {
        let call = try Self.fold([
            #"{"sessionUpdate":"tool_call","toolCallId":"r1","title":"Read /tmp/shot.png","kind":"read","status":"in_progress","locations":[{"path":"/tmp/shot.png"}]}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"r1","status":"completed","content":[{"type":"content","content":{"type":"text","text":""}},{"type":"content","content":{"type":"image","mimeType":"image/png","data":"\#(Self.png)"}}]}"#,
        ])
        #expect(call.images.map(\.mimeType) == ["image/png"])
        #expect(call.images.first?.base64 == Self.png)
        #expect(call.hasImages)
        #expect(Data(base64Encoded: try #require(call.images.first).base64) != nil)
    }

    /// A bare image block (no `content` wrapper) is read too, as the Mac's `imagesFromContent` does;
    /// before, it failed the update's decode and the call never finished on the phone.
    @Test func bareImageBlockIsShownAndTheUpdateApplies() throws {
        let call = try Self.fold([
            #"{"sessionUpdate":"tool_call","toolCallId":"m1","title":"mcp__playwright__browser_take_screenshot","kind":"other","status":"in_progress"}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"m1","status":"completed","content":[{"type":"image","mimeType":"image/jpeg","data":"\#(Self.png)"}]}"#,
        ])
        #expect(call.status == .completed)
        #expect(call.images.map(\.mimeType) == ["image/jpeg"])
    }

    /// An image block without its bytes (a `uri` only) leaves the update whole and shows nothing.
    @Test func imageWithoutBytesKeepsTheUpdate() throws {
        let call = try Self.fold([
            #"{"sessionUpdate":"tool_call","toolCallId":"m1","title":"render","kind":"other","status":"in_progress"}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"m1","status":"completed","content":[{"type":"content","content":{"type":"image","uri":"file:///tmp/a.png"}},{"type":"content","content":{"type":"text","text":"rendered"}}]}"#,
        ])
        #expect(call.status == .completed)
        #expect(call.images.isEmpty)
        #expect(!call.hasImages)
        #expect(call.outputText == "rendered")
    }

    /// Only the types the Mac draws, each once, at most four, none over 8 MiB of base64.
    @Test func imagesFollowTheMacsRules() {
        let image = { (type: String, data: String) in ACPToolCall.Content.content(.image(mimeType: type, data: data)) }
        let call = ACPToolCall(id: "c", title: "shots", kind: .other, status: .completed, content: [
            image("image/svg+xml", "PHN2Zz4="),
            image("image/png", "AAAA"),
            image("image/png", "AAAA"),
            image("image/gif", "BBBB"),
            image("image/webp", "CCCC"),
            image("image/png", String(repeating: "A", count: ACPToolImage.maxBase64Length + 4)),
            image("image/jpeg", "DDDD"),
            image("image/png", "EEEE"),
        ])
        #expect(call.images.map(\.base64) == ["AAAA", "BBBB", "CCCC", "DDDD"])
        #expect(call.images.map(\.index) == [0, 1, 2, 3])
        #expect(call.images.map(\.fileName) == ["image-1.png", "image-2.gif", "image-3.webp", "image-4.jpg"])
        #expect(Set(call.images.map(\.id)).count == 4)
        #expect(call.images.allSatisfy { !$0.id.contains("/") })
    }

    #if os(iOS)
    /// A row with images draws its SwiftUI view (the image at its edge), never the native layout
    /// that has no image; a row without stays native.
    @Test func aRowWithImagesIsNotDrawnNatively() {
        let plain = ACPToolCall(id: "a", title: "ls", kind: .execute, status: .completed, content: [.content(.text("x"))])
        var pictured = plain
        pictured.id = "b"
        pictured.content.append(.content(.image(mimeType: "image/png", data: Self.png)))
        let row = { (call: ACPToolCall) in ChatRow(id: call.id, turnID: "t", kind: .tool(call), gap: 0) }
        #expect(ChatNativeEligibility.drawsNatively(row(plain), accessibilitySize: false, isOpen: { _ in nil }))
        #expect(!ChatNativeEligibility.drawsNatively(row(pictured), accessibilitySize: false, isOpen: { _ in nil }))
    }
    #endif
}
