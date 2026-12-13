public import Foundation

/// A phone usbmuxd sees: its connection id (for ``UsbmuxClient/connect(deviceID:port:)``), UDID and link.
public struct UsbmuxDevice: Sendable, Hashable {
    public var deviceID: Int
    public var udid: String
    /// "USB" or "Network" (a phone paired for Wi-Fi sync).
    public var connectionType: String

    public init(deviceID: Int, udid: String, connectionType: String) {
        self.deviceID = deviceID
        self.udid = udid
        self.connectionType = connectionType
    }

    /// Whether this is the phone `udid` names (usbmuxd writes some UDIDs without their dash).
    public func matches(_ udid: String) -> Bool {
        Self.normalized(self.udid) == Self.normalized(udid)
    }

    static func normalized(_ udid: String) -> String { udid.replacingOccurrences(of: "-", with: "").uppercased() }
}

/// usbmuxd's wire format (the plist protocol, version 1): a 16-byte little-endian header
/// (length including the header, version 1, message type 8 = plist, tag) and an XML plist body.
public struct UsbmuxPacket {
    public init() {}
    public static let headerSize = 16

    public static func encode(_ message: [String: Any], tag: UInt32) throws -> Data {
        let body = try PropertyListSerialization.data(fromPropertyList: message, format: .xml, options: 0)
        var data = Data(capacity: headerSize + body.count)
        for field in [UInt32(headerSize + body.count), 1, 8, tag] {
            withUnsafeBytes(of: field.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(body)
        return data
    }

    /// The total packet length a header announces, or nil when it is not a plist packet.
    public static func length(ofHeader header: Data) -> Int? {
        guard header.count >= headerSize else { return nil }
        let bytes = [UInt8](header.prefix(headerSize))
        // Four little-endian UInt32 fields: length, version, type, tag.
        var fields = [UInt32](repeating: 0, count: 4)
        for index in 0..<4 {
            var value: UInt32 = 0
            for byte in 0..<4 {
                let part = UInt32(bytes[index * 4 + byte])
                value |= part << UInt32(8 * byte)
            }
            fields[index] = value
        }
        guard fields[2] == 8, fields[0] >= UInt32(headerSize), fields[0] < 64 << 20 else { return nil }
        return Int(fields[0])
    }

    public static func decodeBody(_ body: Data) throws -> [String: Any] {
        guard let message = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else {
            throw PhoneError.unreadable(what: "usbmuxd's answer")
        }
        return message
    }

    public static func devices(in message: [String: Any]) -> [UsbmuxDevice] {
        (message["DeviceList"] as? [[String: Any]] ?? []).compactMap { entry in
            let properties = entry["Properties"] as? [String: Any] ?? [:]
            guard let id = (entry["DeviceID"] as? NSNumber)?.intValue ?? (properties["DeviceID"] as? NSNumber)?.intValue,
                  let udid = properties["SerialNumber"] as? String ?? properties["UDID"] as? String else { return nil }
            return UsbmuxDevice(deviceID: id, udid: udid, connectionType: properties["ConnectionType"] as? String ?? "")
        }
    }

    /// The request that turns a usbmuxd connection into a byte pipe to `port` on the phone (port in network order).
    public static func connectMessage(deviceID: Int, port: UInt16) -> [String: Any] {
        message("Connect", ["DeviceID": deviceID, "PortNumber": Int(port.bigEndian)])
    }

    public static func listMessage() -> [String: Any] { message("ListDevices", [:]) }

    private static func message(_ type: String, _ fields: [String: Any]) -> [String: Any] {
        var message: [String: Any] = ["MessageType": type, "ClientVersionString": "cmux", "ProgName": "cmux"]
        message.merge(fields) { $1 }
        return message
    }
}

/// A small client for the Mac's usbmuxd socket: lists phones and opens a TCP pipe to a port on one of them over
/// the USB cable. Blocking calls; run them off the main thread.
public struct UsbmuxClient: Sendable {
    public let socketPath: String

    public init(socketPath: String = "/var/run/usbmuxd") {
        self.socketPath = socketPath
    }

    public func devices() throws -> [UsbmuxDevice] {
        let socket = try PhoneSocket.unix(socketPath)
        defer { socket.close() }
        return UsbmuxPacket.devices(in: try exchange(socket, UsbmuxPacket.listMessage()))
    }

    /// A socket that now carries bytes to and from `port` on the phone.
    public func connect(deviceID: Int, port: UInt16) throws -> PhoneSocket {
        let socket = try PhoneSocket.unix(socketPath)
        do {
            let reply = try exchange(socket, UsbmuxPacket.connectMessage(deviceID: deviceID, port: port))
            let result = (reply["Number"] as? NSNumber)?.intValue ?? -1
            guard result == 0 else { throw UsbmuxError.refused(result) }
            return socket
        } catch {
            socket.close()
            throw error
        }
    }

    private func exchange(_ socket: PhoneSocket, _ message: [String: Any]) throws -> [String: Any] {
        try socket.write(try UsbmuxPacket.encode(message, tag: 1))
        let header = try socket.read(exactly: UsbmuxPacket.headerSize)
        guard let length = UsbmuxPacket.length(ofHeader: header) else { throw PhoneError.unreadable(what: "usbmuxd's answer") }
        return try UsbmuxPacket.decodeBody(try socket.read(exactly: length - UsbmuxPacket.headerSize))
    }
}

public enum UsbmuxError: Error, Sendable, Hashable, CustomStringConvertible {
    /// usbmuxd's result code: 2 the phone is not connected, 3 nothing listens on that port.
    case refused(Int)

    public var description: String {
        switch self {
        case .refused(2): "usbmuxd: the phone is not connected"
        case .refused(3): "usbmuxd: nothing on the phone listens on that port"
        case .refused(let code): "usbmuxd refused the connection (\(code))"
        }
    }
}
