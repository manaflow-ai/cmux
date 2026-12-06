import CmuxScreenKit

/// A session's signaling with its incoming signals forwarded from another reader (the host that
/// read the viewer's first offer); sending, servers and closing go to the session's signaling.
nonisolated final class MacScreenForwardedSignaling: ScreenSignaling {
    let base: any ScreenSignaling
    private let stream: AsyncThrowingStream<ScreenSignal, any Error>

    init(base: any ScreenSignaling, stream: AsyncThrowingStream<ScreenSignal, any Error>) {
        self.base = base
        self.stream = stream
    }

    func messages() -> AsyncThrowingStream<ScreenSignal, any Error> { stream }
    func send(_ signal: ScreenSignal) async throws { try await base.send(signal) }
    func iceServers() async throws -> [ICEServerConfig] { try await base.iceServers() }
    func close() { base.close() }
    var endsSessionOnClose: Bool { base.endsSessionOnClose }
}
