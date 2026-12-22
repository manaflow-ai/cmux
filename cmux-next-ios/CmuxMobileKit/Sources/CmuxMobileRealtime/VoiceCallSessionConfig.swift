import Foundation

/// The Realtime session a Chief call opens with: model, voice, Chief's
/// persona and briefing, turn detection, input transcription and the tools.
/// Sent as the `session` part of `POST /v1/realtime/calls`.
public struct VoiceCallSessionConfig: Sendable, Equatable {
    public var model: String
    public var voice: String
    public var instructions: String
    /// Input transcription for the captions. `gpt-live-transcribe` (July
    /// 2026) is the newest streaming model; ``fallbackTranscriptionModel``
    /// is used when a session refuses it.
    public var transcriptionModel: String
    public var tools: [VoiceCallTool]
    /// What Chief's voice is told once the call connects, so it speaks first (a person who picks up
    /// at the Lock Screen has only the sound); nil waits for the user.
    public var opening: String?

    public static let preferredTranscriptionModel = "gpt-live-transcribe"
    public static let fallbackTranscriptionModel = "gpt-4o-mini-transcribe"

    public init(model: String, voice: String, instructions: String,
                transcriptionModel: String = VoiceCallSessionConfig.preferredTranscriptionModel,
                tools: [VoiceCallTool] = VoiceCallTool.all, opening: String? = nil) {
        self.model = model
        self.voice = voice
        self.instructions = instructions
        self.transcriptionModel = transcriptionModel
        self.tools = tools
        self.opening = opening
    }

    /// Chief's first words when the user called.
    public static let greeting = "The call just connected. Say hello in a few words and ask what they'd like to know."

    /// Chief's first words when it called about `reason`.
    public static func calledAbout(_ reason: String) -> String {
        "You called the user and they just picked up. Why you called: \(reason). Say that in one short "
            + "sentence, then offer to open it on their phone. They answer it on screen; you can't answer it for them."
    }

    /// The session object (GA shape: `type: realtime`).
    public var json: Data {
        let session: [String: Any] = [
            "type": "realtime",
            "model": model,
            "instructions": instructions,
            "output_modalities": ["audio"],
            "audio": [
                "input": [
                    "transcription": ["model": transcriptionModel],
                    // Semantic VAD waits for the user to finish a thought;
                    // speaking over Chief interrupts it (barge-in).
                    "turn_detection": ["type": "semantic_vad", "create_response": true, "interrupt_response": true],
                    "noise_reduction": ["type": "near_field"],
                ] as [String: Any],
                "output": ["voice": voice],
            ],
            "tools": tools.map(\.json),
            "tool_choice": "auto",
        ]
        return (try? JSONSerialization.data(withJSONObject: session, options: [.sortedKeys])) ?? Data()
    }
}

/// What Chief's voice knows when the call starts.
public struct VoiceCallBriefing: Sendable, Equatable {
    /// Chief's name ("Chief" unless renamed on the Mac).
    public var chiefName: String
    /// The user's first name, when known.
    public var userName: String?
    /// Where Chief runs and whether it's reachable, in one line.
    public var chiefStatus: String
    /// The newest Chief conversation lines, oldest first ("You: …", "Chief: …").
    public var recentMessages: [String]
    /// One line per workspace.
    public var workspaces: [String]
    /// One line per agent waiting on the user.
    public var attention: [String]

    public init(chiefName: String, userName: String? = nil, chiefStatus: String, recentMessages: [String] = [],
                workspaces: [String] = [], attention: [String] = []) {
        self.chiefName = chiefName
        self.userName = userName
        self.chiefStatus = chiefStatus
        self.recentMessages = recentMessages
        self.workspaces = workspaces
        self.attention = attention
    }

    /// The session instructions: Chief's persona, how to use the tools, the briefing.
    public func instructions(now: Date) -> String {
        let user = userName.map { "The user's name is \($0)." } ?? ""
        let day = now.formatted(.dateTime.weekday(.wide).month(.wide).day().hour().minute())
        var text = """
        You are \(chiefName), the user's chief of staff in cmux. cmux runs the user's coding agents \
        (Claude Code, Codex and others) in workspaces on their Macs. You are on a live voice call from \
        the user's iPhone. \(user) It is \(day).
        This call is with \(chiefName) only: read_chief_messages reads \(chiefName)'s own chat. The user's \
        other Chiefs are not on this call; never speak for them.

        How to talk:
        - Speak like a sharp, warm colleague on the phone: short sentences, one idea at a time, no lists \
        read aloud, no markdown, no code. Say numbers and names naturally.
        - Keep answers brief unless asked for detail. If the user interrupts, stop and listen.
        - Never invent workspace names, agents or results. Use your tools to look things up.

        How to act:
        - On a call you look things up and open things on the user's phone. That is all you can do.
        - Use list_workspaces, list_needs_attention and read_chief_messages to answer questions about what \
        is going on, and open_workspace or open_screen to show it. A locked phone shows it once unlocked.
        - You cannot send messages, start, steer or stop agents, approve permissions, answer agents' \
        questions, or close, delete or merge anything. When asked, say so in a few words and offer to open \
        the right screen so they can do it there. Never say you did, sent or will do any of it.
        - Replies from \(chiefName)'s agent arrive as system messages starting with "Chief replied:". \
        Summarize them for the ear in a sentence or two, and offer detail.
        - When the user says goodbye or is done, say a short goodbye, then call end_call.

        \(chiefName) status: \(chiefStatus)
        """
        if !recentMessages.isEmpty {
            text += "\n\nRecent messages in \(chiefName)'s chat (oldest first):\n" + recentMessages.joined(separator: "\n")
        }
        if !workspaces.isEmpty {
            text += "\n\nWorkspaces:\n" + workspaces.joined(separator: "\n")
        }
        if !attention.isEmpty {
            text += "\n\nWaiting on the user:\n" + attention.joined(separator: "\n")
        }
        return text
    }
}
