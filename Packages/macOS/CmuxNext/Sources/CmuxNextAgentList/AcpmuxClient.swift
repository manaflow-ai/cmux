public import Foundation

/// Retired native acpmux v2 client handle; superseded by `AgentServerHost` HTTP/WebSocket APIs.
/// Preserved as an unavailable stub so callers cleanly fall back or remain inactive while
/// `CAcpmuxClientFFI` is removed from `CCmuxAppFFI`.
public nonisolated final class AcpmuxClient: Sendable {
    public struct ReceivedResult: Sendable {
        public let code: Int32
        public let consumed: Int

        public var isSuccess: Bool { code == 0 }
    }

    public static let expectedABIVersion: UInt32 = 0
    public static let refusedCode: Int32 = -2
    public let isAvailable: Bool = false

    public init(surfaces: [String] = ["list"]) {}

    @discardableResult public func connected() -> Int32 { -3 }
    @discardableResult public func disconnected() -> Int32 { -3 }
    public func received(_ data: Data) -> ReceivedResult { ReceivedResult(code: -3, consumed: 0) }
    public func takeSend() -> Data? { nil }
    public func nextChange() -> Data? { nil }
    public func setSendHandler(_ handler: (@Sendable (Data) -> Void)?) {}
    public func subscribe(_ request: Data) -> Data? { nil }
    public func subscribeMirror(_ request: Data) -> Data? { nil }
    @discardableResult public func want(_ request: Data) -> Int32 { -3 }
    @discardableResult public func unwant(_ request: Data) -> Int32 { -3 }
    @discardableResult public func unsubscribe(_ request: Data) -> Int32 { -3 }
    @discardableResult public func page(_ request: Data) -> Int32 { -3 }
    public func subscribeChatCode(_ request: Data) -> Int32 { -3 }
    @discardableResult public func chatPage(_ request: Data) -> Int32 { -3 }
    public func chatBlob(_ request: Data) -> Data? { nil }
}
