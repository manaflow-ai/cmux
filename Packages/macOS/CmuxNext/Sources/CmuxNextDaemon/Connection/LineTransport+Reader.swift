import CmuxNextCompat
import Foundation

extension LineTransport {
    /// Stops reading the socket after the lines already read, from the event handler or any thread: the
    /// socket stops draining, so a daemon that keeps writing drops this connection's slow reader. Replaces a
    /// handler that blocked its reader thread, which a pooled reader shares with other sockets.
    func pauseReading() { reading.withLock { $0 }?.pause() }

    /// Reads the socket again after ``pauseReading()``.
    func resumeReading() { reading.withLock { $0 }?.resume() }

    /// The socket's reader on the pool: splits and routes its bytes on the pool's loop thread.
    final class SocketReader: PooledSocketReader {
        private struct State {
            var decoder = JSONDecoder()
            var lines = LineSplitter()
            var closeDetail = "EOF"
        }

        private let transport: LineTransport
        private let onEvent: EventHandler
        private let onClose: CloseHandler
        /// Only the pool's loop thread takes it: never contended.
        private let state = Mutex(State())

        init(transport: LineTransport, onEvent: @escaping EventHandler, onClose: @escaping CloseHandler) {
            (self.transport, self.onEvent, self.onClose) = (transport, onEvent, onClose)
        }

        func consume(_ bytes: UnsafeRawBufferPointer) -> Bool {
            let (transport, onEvent) = (transport, onEvent)
            return state.withLock { state in
                let decoder = state.decoder
                state.lines.append(bytes, line: { transport.route($0, decoder: decoder, onEvent: onEvent) },
                                   frame: { transport.routeFrame($0, onEvent: onEvent) })
                // Part of a line is still on its way: a reply arriving is progress for the requests waiting on it.
                if !state.lines.pending.isEmpty { transport.progress.note() }
                guard state.lines.pending.count <= LineTransport.maxLineBytes else {
                    state.closeDetail = "line exceeds \(LineTransport.maxLineBytes) bytes"
                    return false
                }
                return true
            }
        }

        func finish(detail: String?) {
            let closeDetail = state.withLock { $0.closeDetail }
            transport.readerEnded(detail: detail ?? closeDetail, onClose: onClose)
        }
    }

    /// The reader is paused (tests).
    var isReaderPausedForTests: Bool { reading.withLock { $0 }?.isPaused ?? false }
}
