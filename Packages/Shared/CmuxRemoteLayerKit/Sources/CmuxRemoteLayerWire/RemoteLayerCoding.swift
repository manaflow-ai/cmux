import Foundation

extension RemoteLayerMessage: Codable {
    private enum TypeKey: String, CodingKey { case t }
    private enum SurfaceKey: String, CodingKey { case t, id, message }

    public init(from decoder: any Decoder) throws {
        let type = try decoder.container(keyedBy: TypeKey.self).decode(String.self, forKey: .t)
        switch type {
        case "hello": self = .hello(try Hello(from: decoder))
        case "geometry": self = .geometry(try Geometry(from: decoder))
        case "appearance": self = .appearance(try Appearance(from: decoder))
        case "focus": self = .focus(try Focus(from: decoder))
        case "activation": self = .activation(try Activation(from: decoder))
        case "mouse": self = .mouse(try Mouse(from: decoder))
        case "scroll": self = .scroll(try Scroll(from: decoder))
        case "gesture": self = .gesture(try Gesture(from: decoder))
        case "key": self = .key(try Key(from: decoder))
        case "text": self = .text(try TextInput(from: decoder))
        case "edit": self = .edit(try Edit(from: decoder))
        case "drag": self = .drag(try Drag(from: decoder))
        case "axAction": self = .accessibilityAction(try AccessibilityAction(from: decoder))
        case "axHost": self = .accessibilityHost(try AccessibilityHost(from: decoder))
        case "ping": self = .ping(try Ping(from: decoder))
        case "snapshot": self = .snapshot(try SnapshotRequest(from: decoder))
        case "quit": self = .quit
        case "ready": self = .ready(try Ready(from: decoder))
        case "context": self = .context(try Context(from: decoder))
        case "ack": self = .ack(try Ack(from: decoder))
        case "resized": self = .resized(try Resized(from: decoder))
        case "fenceReleased": self = .fenceReleased(try FenceReleased(from: decoder))
        case "cursor": self = .cursor(try Cursor(from: decoder))
        case "textState": self = .textState(try TextState(from: decoder))
        case "dragReply": self = .dragReply(try DragReply(from: decoder))
        case "axTree": self = .accessibilityTree(try AccessibilityTree(from: decoder))
        case "axElement": self = .accessibilityElement(try AccessibilityElement(from: decoder))
        case "axFocus": self = .accessibilityFocus
        case "title": self = .title(try Title(from: decoder))
        case "error": self = .error(try ErrorReport(from: decoder))
        case "picture": self = .picture(try Picture(from: decoder))
        case "frame": self = .frame
        case "access": self = .access(try Access(from: decoder))
        case "accessRequest": self = .accessRequest(try AccessRequest(from: decoder))
        case "badge": self = .badge(try Badge(from: decoder))
        case "notify": self = .notify(try Notify(from: decoder))
        case "link.open": self = .openLink(try OpenLink(from: decoder))
        case "surface.open": self = .surfaceOpen(try SurfaceOpen(from: decoder))
        case "surface.close": self = .surfaceClose(try SurfaceClose(from: decoder))
        case "surface": self = .surfaceState(try SurfaceState(from: decoder))
        case "surface.request": self = .surfaceRequest(try SurfaceRequest(from: decoder))
        case "surface.message":
            guard decoder.codingPath.isEmpty else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "nested surface envelope"))
            }
            let envelope = try SurfaceEnvelope(from: decoder)
            self = .surface(id: envelope.id, message: envelope.message)
        case "lifecycle": self = .lifecycle(try Lifecycle(from: decoder))
        case "tabs.check": self = .tabsCheck(try TabsCheck(from: decoder))
        case "tabs.status": self = .tabsStatus(try TabsStatus(from: decoder))
        default: self = .unknown(type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        if case .surface(let id, let message) = self {
            var surface = encoder.container(keyedBy: SurfaceKey.self)
            try surface.encode(type, forKey: .t)
            try surface.encode(id, forKey: .id)
            try surface.encode(message, forKey: .message)
            return
        }
        var container = encoder.container(keyedBy: TypeKey.self)
        try container.encode(type, forKey: .t)
        // Each payload writes its keys into the same JSON object as `t`.
        switch self {
        case .hello(let p): try p.encode(to: encoder)
        case .geometry(let p): try p.encode(to: encoder)
        case .appearance(let p): try p.encode(to: encoder)
        case .focus(let p): try p.encode(to: encoder)
        case .activation(let p): try p.encode(to: encoder)
        case .mouse(let p): try p.encode(to: encoder)
        case .scroll(let p): try p.encode(to: encoder)
        case .gesture(let p): try p.encode(to: encoder)
        case .key(let p): try p.encode(to: encoder)
        case .text(let p): try p.encode(to: encoder)
        case .edit(let p): try p.encode(to: encoder)
        case .drag(let p): try p.encode(to: encoder)
        case .accessibilityAction(let p): try p.encode(to: encoder)
        case .accessibilityHost(let p): try p.encode(to: encoder)
        case .ping(let p): try p.encode(to: encoder)
        case .snapshot(let p): try p.encode(to: encoder)
        case .ready(let p): try p.encode(to: encoder)
        case .context(let p): try p.encode(to: encoder)
        case .ack(let p): try p.encode(to: encoder)
        case .resized(let p): try p.encode(to: encoder)
        case .fenceReleased(let p): try p.encode(to: encoder)
        case .cursor(let p): try p.encode(to: encoder)
        case .textState(let p): try p.encode(to: encoder)
        case .dragReply(let p): try p.encode(to: encoder)
        case .accessibilityTree(let p): try p.encode(to: encoder)
        case .accessibilityElement(let p): try p.encode(to: encoder)
        case .title(let p): try p.encode(to: encoder)
        case .error(let p): try p.encode(to: encoder)
        case .picture(let p): try p.encode(to: encoder)
        case .access(let p): try p.encode(to: encoder)
        case .accessRequest(let p): try p.encode(to: encoder)
        case .badge(let p): try p.encode(to: encoder)
        case .notify(let p): try p.encode(to: encoder)
        case .openLink(let p): try p.encode(to: encoder)
        case .surface: break
        case .surfaceOpen(let p): try p.encode(to: encoder)
        case .surfaceClose(let p): try p.encode(to: encoder)
        case .surfaceState(let p): try p.encode(to: encoder)
        case .surfaceRequest(let p): try p.encode(to: encoder)
        case .lifecycle(let p): try p.encode(to: encoder)
        case .tabsCheck(let p): try p.encode(to: encoder)
        case .tabsStatus(let p): try p.encode(to: encoder)
        case .quit, .frame, .accessibilityFocus, .unknown: break
        }
    }
}

/// Newline-delimited JSON framing: one message per line, at most ``maxLine`` bytes. A peer that sends a longer line,
/// or a line that is not a message object, has broken the protocol and the connection ends.
public struct RemoteLayerFraming: Sendable {
    /// 8 MiB: a drop's file list or a custom cursor image fits; anything longer is refused.
    public static let maxLine = 8 * 1024 * 1024

    public enum Failure: Error, Equatable, Sendable {
        case lineTooLong
        case badMessage(String)
    }

    private var buffer = Data()
    /// Bytes of `buffer` already searched for a newline, so a long line is scanned once, not once per chunk.
    private var scanned = 0

    public init() {}

    /// One message as its wire bytes, newline included.
    public static func encode(_ message: RemoteLayerMessage) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Encoding a message cannot fail: every payload is plain values. Keep the stream valid if it ever does.
        var data = (try? encoder.encode(message)) ?? Data(#"{"t":"error","message":"unencodable","fatal":false}"#.utf8)
        data.append(0x0A)
        return data
    }

    /// Takes bytes read from the peer; returns the whole messages they finish, in order.
    public mutating func feed(_ bytes: Data) throws(Failure) -> [RemoteLayerMessage] {
        var messages: [RemoteLayerMessage] = []
        try feed(bytes, into: &messages)
        return messages
    }

    /// Takes bytes read from the peer and appends the whole messages they finish to `messages`, in order. When a line
    /// breaks the protocol it throws, and `messages` still holds every message before that line.
    public mutating func feed(_ bytes: Data, into messages: inout [RemoteLayerMessage]) throws(Failure) {
        buffer.append(bytes)
        let decoder = JSONDecoder()
        while let newline = buffer[(buffer.startIndex + scanned)...].firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            scanned = 0
            if line.isEmpty { continue }
            do {
                messages.append(try decoder.decode(RemoteLayerMessage.self, from: line))
            } catch {
                throw .badMessage(String(decoding: line.prefix(200), as: UTF8.self))
            }
        }
        scanned = buffer.count
        if buffer.count > Self.maxLine { throw .lineTooLong }
    }
}
