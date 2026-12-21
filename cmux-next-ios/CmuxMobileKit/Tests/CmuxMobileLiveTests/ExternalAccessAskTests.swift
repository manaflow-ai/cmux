import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// An agent's read macOS blocked on the Mac (acpmux `hub/permissions/external.rs`) reaches the phone
/// as an ordinary ask with `_meta.acpmux.externalAccess`. The phone decodes it as strictly as the
/// Mac's agent pane (webviews `permissions/externalAccess.ts`) and says which setting on which Mac
/// opens it, while its Allow once and Skip still answer from the phone.
@Suite struct ExternalAccessAskTests {
    let records = AcpmuxRecords(sessionID: "s1")

    func json(_ string: String) -> JSONValue { try! JSONDecoder().decode(JSONValue.self, from: Data(string.utf8)) }

    /// The ask exactly as acpmux's `request()` builds it.
    func ask(_ marker: String) -> JSONValue {
        json(#"{"seq":9,"dir":"mux","kind":"permission_request","msg":{"permissionId":"p9","request":{"sessionId":"s1","toolCall":{"toolCallId":"c9","kind":"read","status":"pending","title":"Read /Users/you/Documents/plan.md","rawInput":{"path":"/Users/you/Documents/plan.md"},"locations":[{"path":"/Users/you/Documents/plan.md"}],"_meta":{"acpmux":{"externalAccess":"#
             + marker + #"}}},"options":[{"optionId":"allow_once","name":"Allow once","kind":"allow_once"},{"optionId":"reject_once","name":"Skip","kind":"reject_once"}]}}}"#)
    }

    func permission(_ record: JSONValue) -> ACPPermissionRequest? {
        guard case .permissionRequest(let request)? = records.map(record).first else { return nil }
        return request
    }

    @Test func theMarkerDecodesAndKeepsTheAnswers() throws {
        let request = try #require(permission(ask(
            #"{"kind":"files_and_folders","target":"/Users/you/Documents/plan.md","operation":"read_text_file","platform":"macos"}"#)))
        let external = try #require(request.externalAccess)
        #expect(external.kind == .filesAndFolders)
        #expect(external.target == "/Users/you/Documents/plan.md")
        #expect(external.access == .filesAndFolders(kind: "documents"))
        #expect(external.title == "cmux needs access to /Users/you/Documents/plan.md")
        #expect(external.explanation(macName: "Studio").prefix(2) == [
            "Allow cmux to access Documents on Studio",
            "On the Mac: System Settings > Privacy & Security > Files & Folders",
        ])
        #expect(external.explanation(macName: nil).first == "Allow cmux to access Documents on your Mac")
        #expect(request.options.map(\.id) == ["allow_once", "reject_once"], "answered from the phone as any ask")

        let fullDisk = try #require(permission(ask(
            #"{"kind":"full_disk_access","target":"/Users/you/Library/Mail/x","operation":"read_text_file","platform":"macos"}"#))?.externalAccess)
        #expect(fullDisk.access == .fullDisk)
        #expect(fullDisk.explanation(macName: "Studio").prefix(2) == [
            "Give cmux Full Disk Access on Studio",
            "On the Mac: System Settings > Privacy & Security > Full Disk Access",
        ])
    }

    /// Any other shape is no marker (as the TS decoder): a relative target, another operation or
    /// platform, an unknown kind, or a non-object.
    @Test func aMalformedMarkerIsAPlainAsk() {
        for marker in [
            #"{"kind":"files_and_folders","target":"Documents/plan.md","operation":"read_text_file","platform":"macos"}"#,
            #"{"kind":"files_and_folders","target":"/a","operation":"write_text_file","platform":"macos"}"#,
            #"{"kind":"files_and_folders","target":"/a","operation":"read_text_file","platform":"linux"}"#,
            #"{"kind":"camera","target":"/a","operation":"read_text_file","platform":"macos"}"#,
            #""files_and_folders""#,
        ] {
            let request = permission(ask(marker))
            #expect(request != nil)
            #expect(request?.externalAccess == nil, "\(marker)")
        }
    }

    @Test func anOrdinaryAskHasNoMarker() {
        let plain = json(#"{"seq":6,"dir":"mux","kind":"permission_request","msg":{"permissionId":"p1","request":{"toolCall":{"toolCallId":"c1","title":"rm -rf build","kind":"execute"},"options":[]}}}"#)
        #expect(permission(plain)?.externalAccess == nil)
    }

    @MainActor @Test func theFeedRowSaysWhatAndWhere() throws {
        let request = try #require(permission(ask(
            #"{"kind":"files_and_folders","target":"/Users/you/Documents/plan.md","operation":"read_text_file","platform":"macos"}"#)))
        let markdown = LiveFeed.markdown(request, macName: "Studio")
        #expect(markdown.contains("Allow cmux to access Documents on Studio"))
        #expect(markdown.contains("Files & Folders"))
        let plain = ACPPermissionRequest(id: "p", toolCall: ACPToolCall(id: "c", title: "ls", kind: .execute), options: [])
        #expect(LiveFeed.markdown(plain, macName: "Studio") == "**Permission:** ls")
    }
}
