public import Foundation

/// Starting cmux from a phone (cmux-next-ios PROTOCOL.md and SECURITY.md "Starting cmux from a phone",
/// `mobile.startFromPhone`): what hostd reports in `standby_state`, and where the files live. hostd
/// makes the standby key and `standby.json`; the login item runs `cmux-mobile-host standby`, which
/// judges each wake and records it in `wakes.jsonl`. Nothing here decides a wake.
public struct MobileHostStandby: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case on, off, failed
    }

    /// One judged wake (a line of `wakes.jsonl`, hostd's `last_wake`).
    public struct Wake: Sendable, Equatable, Decodable {
        public enum Result: String, Sendable, Equatable, Decodable {
            case starting, running, refused
        }

        public var atMs: Int64
        public var phoneDeviceId: String
        public var name: String
        public var result: Result
        /// Why a wake was refused (`not_paired`, `bad_signature`, `stale`, `replayed`, `rate_limited`,
        /// `app_missing`, `launch_failed`).
        public var reason: String?

        public init(atMs: Int64, phoneDeviceId: String, name: String, result: Result, reason: String? = nil) {
            self.atMs = atMs
            self.phoneDeviceId = phoneDeviceId
            self.name = name
            self.result = result
            self.reason = reason
        }

        public var at: Date { Date(timeIntervalSince1970: TimeInterval(atMs) / 1000) }
    }

    public var state: State
    /// `failed`'s reason word: `no_standby_dir`, `no_app`, `key_failed`, `register_failed`, `write_failed`.
    public var reason: String?
    public var lastWake: Wake?

    public init(state: State, reason: String? = nil, lastWake: Wake? = nil) {
        self.state = state
        self.reason = reason
        self.lastWake = lastWake
    }

    /// The folder for the app with `bundleID`: `<home>/Library/Application Support/cmux-mobile-standby/<bundle id>`,
    /// the folder `cmux-mobile-host standby --bundle-id` reads (`standby.rs` `default_dir`).
    public static func directory(home: URL, bundleID: String) -> URL {
        home.appendingPathComponent("Library/Application Support/cmux-mobile-standby", isDirectory: true)
            .appendingPathComponent(bundleID, isDirectory: true)
    }

    /// The setting is off, or no longer applies (iPhone connections off, signed out) while hostd is not
    /// running to do it: the standby key and `standby.json` go, so the helper holds no socket. The wake
    /// record stays.
    public static func clear(directory: URL, fileManager: FileManager = .default) {
        for name in ["standby-key", "standby.json"] {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name, isDirectory: false))
        }
    }
}
