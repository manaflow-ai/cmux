/// One cmux-tui session the app federates (plans/cmux-next/data-model.md
/// 1.1): the home session (the local daemon) or a remote one (SSH, Cloud).
public struct ControlSessionInfo: Sendable, Hashable {
    /// Stable key: the session's `registry_id` (lowercase UUID), or
    /// `machine:<machineID>` for a daemon that has not reported one yet.
    public var id: String
    /// The unique name that qualifies this session's object ids
    /// (`build-box` in `build-box:workspace:3`; data-model.md 1.3). The home
    /// session's ids omit it.
    public var qualifier: String
    /// The App's machine id (`local`, a Cloud machine id, an SSH machine id).
    public var machineID: String
    /// The host name the daemon reports (`identify.machine_name`), else the
    /// App's name for the machine.
    public var machineName: String?
    /// The daemon's session name (`identify.session`).
    public var sessionName: String?
    public var isHome: Bool
    /// `connecting`, `connected`, `disconnected`, or `failed`.
    public var state: String
    /// `local`, `ssh`, or `cloud`.
    public var transport: String

    public init(id: String, qualifier: String, machineID: String, machineName: String? = nil, sessionName: String? = nil,
                isHome: Bool = false, state: String = "connected", transport: String = "local") {
        self.id = id
        self.qualifier = qualifier
        self.machineID = machineID
        self.machineName = machineName
        self.sessionName = sessionName
        self.isHome = isHome
        self.state = state
        self.transport = transport
    }
}

/// Unique session qualifiers (data-model.md 1.3): a session's name when no
/// other session shares it, else its name plus a `registry_id` prefix.
public struct ControlSessionNaming: Sendable {
    public static let shared = Self()
    public struct Candidate: Sendable, Hashable {
        public var id: String
        public var name: String?

        public init(id: String, name: String?) {
            self.id = id
            self.name = name
        }
    }

    /// Qualifier per candidate id. Names become one token: lowercase ASCII
    /// letters, digits, `.`, `_` and `-`, every other run replaced by `-`, so
    /// a qualifier never contains the `:` that separates it from the ref.
    public func qualifiers(_ candidates: [Candidate]) -> [String: String] {
        let bases = candidates.map { candidate in (candidate.id, token(candidate.name) ?? idPrefix(candidate.id)) }
        var counts: [String: Int] = [:]
        for (_, base) in bases { counts[base, default: 0] += 1 }
        var result: [String: String] = [:]
        for (id, base) in bases {
            result[id] = counts[base, default: 0] > 1 || reserved.contains(base) ? "\(base)-\(idPrefix(id))" : base
        }
        return result
    }

    /// Names a qualifier may never take: they already mean something in a ref.
    let reserved: Set<String> = ["window", "workspace", "pane", "surface", "tab", "home", "local", "handle", "terminal"]

    /// A host's first non-empty dot label (`box.example.internal` is `box`), read only up to its end: the control
    /// snapshot publish asks for every session (cmuxterm-hq hang-watch 7b82781818). A name of only dots stays whole.
    public static func firstLabel(_ name: String) -> String {
        let label = name.drop { $0 == "." }.prefix { $0 != "." }
        return label.isEmpty ? name : String(label)
    }

    /// The longest qualifier a name yields.
    static let maxTokenLength = 48

    /// Reads only as much of `name` as the token keeps (at most ``maxTokenLength`` kept characters): it runs
    /// for every session in every control snapshot publish, and a session or machine name is whatever a
    /// daemon or a machine title reports (cmuxterm-hq hang-watch 7b82781818: 5-7 s on the main thread in
    /// the old whole-name `lowercased()` and per-scalar `String` appends). ASCII is lowered in place; any
    /// other scalar takes its own lowercase mapping, so the token is the one the whole-name lowering gave.
    func token(_ name: String?) -> String? {
        guard let name else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(Self.maxTokenLength + 4)
        var pendingDash = false
        func take(_ byte: UInt8) {
            let lower = (65...90).contains(byte) ? byte + 32 : byte
            let keep = (97...122).contains(lower) || (48...57).contains(lower) || lower == 46 || lower == 95 || lower == 45
            if keep {
                if pendingDash, !out.isEmpty { out.append(45) }
                pendingDash = false
                out.append(lower)
            } else {
                pendingDash = true
            }
        }
        for scalar in name.unicodeScalars {
            if scalar.isASCII {
                take(UInt8(truncatingIfNeeded: scalar.value))
            } else {
                // Rare: a non-ASCII scalar is a separator unless it lowers to ASCII (`İ` to `i` and a combining dot, `K` to `k`).
                for byte in scalar.properties.lowercaseMapping.utf8 { take(byte >= 0x80 ? 0 : byte) }
            }
            if out.count >= Self.maxTokenLength { break }
        }
        if out.count > Self.maxTokenLength { out.removeLast(out.count - Self.maxTokenLength) }
        while let last = out.last, last == 45 || last == 46 { out.removeLast() }
        let token = String(decoding: out, as: UTF8.self)
        return token.isEmpty || Int(token, radix: 10) != nil ? nil : token
    }

    /// The first 8 hex digits of a session id (`machine:` ids hash to hex).
    func idPrefix(_ id: String) -> String {
        let hex = id.lowercased().filter(\.isHexDigit)
        if id.hasPrefix("machine:") || hex.count < 8 {
            var hash: UInt32 = 2_166_136_261
            for byte in id.utf8 { hash = (hash ^ UInt32(clamping: byte)) &* 16_777_619 }
            let hex = String(hash, radix: 16)
            return String(repeating: "0", count: 8 - hex.count) + hex
        }
        return String(hex.prefix(8))
    }
}
