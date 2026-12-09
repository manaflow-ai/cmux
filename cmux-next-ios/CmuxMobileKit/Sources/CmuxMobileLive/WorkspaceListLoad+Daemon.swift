import CmuxMobileModel
import CmuxMobileTransport
import Foundation

extension WorkspaceListLoadRecorder {
    /// The setup batch's replies (identify, subscribe, agents, the list's first page): one request
    /// from the batch's write to its last reply, its bytes all of theirs. A reply that came
    /// deflated says the channel speaks `deflate-v1`.
    func setup(macID: String, sent: ContinuousClock.Instant, replies: [Result<DaemonClient.ReceivedLine, any Error>]) {
        let lines = replies.compactMap { try? $0.get() }
        guard let last = lines.map(\.receivedAt).max() else { return }
        let first = lines.compactMap(\.firstByteAt).min()
        let wire = lines.reduce(0) { $0 + $1.wireBytes }
        let bytes = lines.reduce(0) { $0 + $1.data.count + 1 }
        request(macID: macID, cmd: "setup", sent: sent, firstByte: first, lastByte: last, wireBytes: wire, bytes: bytes)
    }

    /// A `cmux.protocol/2` read whose reply size is all that is known (no channel bytes): timed
    /// from `sent` to now.
    func read(macID: String, _ cmd: String, sent: ContinuousClock.Instant, bytes: Int) {
        request(macID: macID, cmd: cmd, sent: sent, firstByte: nil, wireBytes: bytes, bytes: bytes)
    }
}
