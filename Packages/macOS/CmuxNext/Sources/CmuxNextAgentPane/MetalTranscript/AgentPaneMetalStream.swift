#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscriptCore
import CmuxNextWakeups
import Foundation

/// `debug.metal_transcript` `inject` with `stream`: a prompt, then a reply that arrives as the daemon streams one, a
/// few words at a time (`agent_message_chunk` records), into a live pane's chat, so the React page and the Metal side
/// draw a reply while it streams (switching the layout mid-reply, ``AgentPaneMetalLayoutAction``) on a host with no
/// signed-in agent. The turn ends after the last chunk.
@MainActor
final class AgentPaneMetalStream {
    /// The side whose chat it streams into, which holds it (``AgentPaneMetalSide/stream``); a new one replaces it.
    private weak var side: AgentPaneMetalSide?
    private var records: AgentPaneMetalInject
    private let socket: AcpmuxPaneSocket
    private var rest: Substring
    private let chunk: Int
    private let every: Duration
    private let timer = DemandTimer(owner: "agent-pane.metal.stream")

    private init(side: AgentPaneMetalSide, records: AgentPaneMetalInject, socket: AcpmuxPaneSocket, text: String, chunk: Int, every: Duration) {
        self.side = side
        self.records = records
        self.socket = socket
        rest = Substring(text)
        self.chunk = chunk
        self.every = every
    }

    /// Streams `text` as the reply to a prompt into `session`'s live pane (else the first with a Metal side), `chunk`
    /// characters every `every`. Returns the chat's session, nil with no live pane.
    static func start(_ text: String, session: String?, chunk: Int = 12, every: Duration = .milliseconds(40)) -> String? {
        guard let pane = AgentPaneMetalSide.panes.first(where: {
            AgentPaneMetalSide.side(of: $0, create: false)?.on == true && (session == nil || $0.model.sessionId == session)
        }), let id = pane.model.sessionId, let socket = pane.model.transport.socket,
            let side = AgentPaneMetalSide.side(of: pane, create: false) else { return nil }
        side.stream?.timer.cancel()
        var records = AgentPaneMetalInject(session: id, after: side.newestSeq)
        records.add([TranscriptItem(id: "stream-prompt", role: .user, kind: .text, string: "Stream a long reply")])
        let stream = AgentPaneMetalStream(side: side, records: records, socket: socket, text: text, chunk: max(1, chunk), every: every)
        side.stream = stream
        stream.send(from: 0)
        stream.tick()
        return id
    }

    private func send(from start: Int) {
        for frame in records.frames[start...] { socket.receiveLocalReply(frame) }
    }

    private func tick() {
        let start = records.frames.count
        guard !rest.isEmpty else {
            records.finishTurn()
            send(from: start)
            if side?.stream === self { side?.stream = nil }
            return
        }
        let piece = rest.prefix(chunk)
        rest = rest.dropFirst(piece.count)
        records.add([TranscriptItem(id: "stream-reply", role: .assistant, kind: .text, string: String(piece))])
        send(from: start)
        timer.schedule(after: every) { @MainActor [weak self] in self?.tick() }
    }
}
#endif
