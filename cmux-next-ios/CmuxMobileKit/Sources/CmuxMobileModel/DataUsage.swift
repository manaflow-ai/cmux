import Foundation

/// Bytes this phone moved over its Mac links since launch (or the last Reset), split by network cost and by
/// channel, so a person can see what cmux spends of their cellular plan (Settings > Transport >
/// Data Use). Leo, 2026-11-30: "i saw that my cellular data had like 40gb of the cmux internal thing...".
public struct DataUsage: Equatable, Sendable {
    /// Sent and received bytes for one slice.
    public struct Bytes: Equatable, Sendable {
        public var sent: UInt64
        public var received: UInt64
        public init(sent: UInt64 = 0, received: UInt64 = 0) {
            self.sent = sent
            self.received = received
        }
        public var total: UInt64 { sent &+ received }
        /// What moved since `baseline`; a counter that went backwards (a restarted source) reads as zero.
        public func since(_ baseline: Bytes) -> Bytes {
            Bytes(sent: sent >= baseline.sent ? sent - baseline.sent : 0,
                  received: received >= baseline.received ? received - baseline.received : 0)
        }
        public static func + (lhs: Bytes, rhs: Bytes) -> Bytes {
            Bytes(sent: lhs.sent &+ rhs.sent, received: lhs.received &+ rhs.received)
        }
    }

    /// Bytes on an expensive path (cellular, a personal hotspot).
    public var cellular: Bytes
    /// Bytes on any other path (Wi-Fi, Ethernet).
    public var wifi: Bytes
    /// Both paths together, per channel name ("terminal", "chat", "screen", ...).
    public var channels: [String: Bytes]

    public init(cellular: Bytes = Bytes(), wifi: Bytes = Bytes(), channels: [String: Bytes] = [:]) {
        self.cellular = cellular
        self.wifi = wifi
        self.channels = channels
    }

    public static let empty = DataUsage()

    public var total: Bytes { cellular + wifi }

    /// What moved since `baseline` (the snapshot taken at the last Reset).
    public func since(_ baseline: DataUsage) -> DataUsage {
        var channels: [String: Bytes] = [:]
        for (name, bytes) in self.channels {
            channels[name] = bytes.since(baseline.channels[name] ?? Bytes())
        }
        return DataUsage(cellular: cellular.since(baseline.cellular), wifi: wifi.since(baseline.wifi),
                         channels: channels)
    }

    /// Channels with any traffic, largest first.
    public var rankedChannels: [(name: String, bytes: Bytes)] {
        channels.filter { $0.value.total > 0 }
            .sorted { $0.value.total == $1.value.total ? $0.key < $1.key : $0.value.total > $1.value.total }
            .map { (name: $0.key, bytes: $0.value) }
    }
}
