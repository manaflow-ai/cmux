// DEBUG and Demo builds only: the gallery's fixtures are never compiled into Production.
#if DEBUG && os(iOS)
import Foundation

/// The Mac's display-plan transcripts (`webviews/test/fixtures/chat-display-plan/*.ndjson`; the
/// `sim-*` ones are those `ChatDisplayPlanParityTests` holds the phone to) on the real chat screen,
/// as the chat opens and with every "Worked for" open: the iPhone half of the Mac/iPhone
/// side-by-side captures (I55).
///
/// The records are acpmux's, so they need the live decoder, which this module cannot see: the app
/// hands it in (``AgentChatGalleryRoot/init(arguments:records:)``). The files are read from the
/// checkout the build came from (a simulator reads the host's disk), or from
/// `CMUX_CHAT_GALLERY_MAC_PLAN` (a directory). Without the decoder or the files, the group is empty.
@MainActor
extension AgentChatGalleryFixtures {
    /// The simulated transcripts (`sim/scenarios.ts`), then three recorded chats (Claude Code edits,
    /// Claude Code subagents and Bash, Codex commands).
    static let macPlanNames = [
        "sim-basic", "sim-codex-turn", "sim-failed-turn", "sim-long-turn-messages", "sim-parallel-tools",
        "sim-permission-wait", "sim-steer-mid-turn", "sim-stopped-turn", "sim-think-then-answer", "sim-thought-only-turn",
        "claude-code-edits", "claude-subagents-bash", "codex-commands",
    ]

    /// Turns acpmux record lines (one JSON record a line) into chat events; set by the app.
    static var macPlanRecords: (@MainActor @Sendable (String) -> [AgentSessionEvent])?

    static var macPlanDirectory: URL {
        if let dir = ProcessInfo.processInfo.environment["CMUX_CHAT_GALLERY_MAC_PLAN"], !dir.isEmpty {
            return URL(fileURLWithPath: dir)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // CmuxMobileAgentChat
            .deletingLastPathComponent()  // Sources
            .deletingLastPathComponent()  // CmuxMobileKit
            .deletingLastPathComponent()  // cmux-next-ios
            .deletingLastPathComponent()  // repo
            .appending(path: "webviews/test/fixtures/chat-display-plan")
    }

    static var macPlan: [AgentChatGalleryScenario] {
        let g = "Mac display plan (I55)"
        guard let decode = macPlanRecords else { return [] }
        return macPlanNames.flatMap { name -> [AgentChatGalleryScenario] in
            let file = macPlanDirectory.appending(path: "\(name).ndjson")
            guard FileManager.default.fileExists(atPath: file.path) else { return [] }
            let load: @MainActor () -> [AgentSessionEvent] = { decode((try? String(contentsOf: file, encoding: .utf8)) ?? "") }
            let harness: GalleryHarness = name.contains("codex") ? .codex : .claude
            return [
                .init(id: "mac-\(name)", group: g, title: "\(name), as the chat opens", harness: harness, load: load),
                .init(id: "mac-\(name)-open", group: g, title: "\(name), every Worked for open", harness: harness,
                      load: load, open: [.worked]),
            ]
        }
    }
}
#endif
