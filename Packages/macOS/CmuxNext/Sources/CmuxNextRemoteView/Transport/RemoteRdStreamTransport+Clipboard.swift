public import Foundation

nonisolated extension RemoteRdHello {
    /// The rd cap for clipboard text sync (host and viewer apply each other's text while the
    /// viewer holds control).
    public static let clipboardTextCap = "clipboard.text"
    /// With `clipboard.text`: PNG images and files too, under the same control-only rule.
    public static let clipboardMediaCap = "clipboard.media"
}

extension RemoteRdStreamTransport: RemoteClipboardChannel {
    /// The host's clipboard items, each complete, in order; one call per session (a new call
    /// finishes the previous stream). Items that arrive with no subscriber are dropped.
    public func clipboardItems() -> AsyncStream<RemoteClipboardItem> {
        // concurrency-allow: a clipboard item is whole and rare; the bridge writes each to the pasteboard at once, and the newest wins
        let (stream, continuation) = AsyncStream.makeStream(of: RemoteClipboardItem.self, bufferingPolicy: .bufferingNewest(4))
        let previous = state.withLock { state in
            defer { state.clipboardItems = continuation }
            return state.clipboardItems
        }
        previous?.finish()
        return stream
    }

    /// Whether this session's host takes images and files (welcome listed `clipboard.media`).
    public var clipboardCarriesMedia: Bool { state.withLock { $0.clipboardMedia } }

    /// Queues the viewer's clipboard item for the host. Nothing happens unless this session
    /// offered the clipboard and the host listed it; the core drops an item the host has, and an
    /// image or files when the host does not take them.
    public func offerClipboard(_ item: RemoteClipboardItem) {
        queue.async { [self] in
            guard !engine.handshake.isEnded, let clipboard = engine.clipboard else { return }
            _ = try? clipboard.offer(item)
            pump()
        }
    }
}
