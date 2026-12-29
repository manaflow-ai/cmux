import Foundation

/// `machines.hosts` in cmux-next.json: computers declared by hand (CMUX-673),
/// each a label and the ssh endpoints tried in order:
///
/// ```jsonc
/// "machines": { "hosts": [
///   { "label": "studio", "endpoints": ["studio.local", "ssh://leo@100.64.0.7:2222"], "icon": "desktopcomputer" }
/// ] }
/// ```
///
/// cmux-config `hosts.rs` owns the rule and `cmux hosts list|check` reads the list; this is the
/// Settings write check, the same rule (and webviews validate.ts `isMachineHost`).
public nonisolated struct HostsSetting: Sendable {
    public init() {}

    /// Whether `value` is a list of hosts with no label twice (ignoring case).
    public static func accepts(_ value: JSONValue) -> Bool {
        guard case .array(let items) = value else { return false }
        var labels = Set<String>()
        for item in items {
            guard let label = label(of: item) else { return false }
            guard labels.insert(label.lowercased()).inserted else { return false }
        }
        return true
    }

    /// The trimmed label of a valid host, else nil.
    private static func label(of value: JSONValue) -> String? {
        guard case .object(let members) = value, let raw = members["label"]?.stringValue else { return nil }
        let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, raw.count <= 64 else { return nil }
        let endpoints: [JSONValue]
        switch (members["endpoints"], members["endpoint"]) {
        case (.array(let list)?, nil):
            guard !list.isEmpty, list.count <= 16 else { return nil }
            endpoints = list
        case (nil, let one?):
            endpoints = [one]
        default:
            return nil
        }
        guard endpoints.allSatisfy({ $0.stringValue.map(isEndpoint) ?? false }) else { return nil }
        for key in ["icon", "id"] {
            if let member = members[key], member.stringValue == nil { return nil }
        }
        return label
    }

    /// An ssh destination: `ssh://[user@]host[:port]` or what ssh takes (`[user@]host`, an alias).
    static func isEndpoint(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard let first = utf8.first, first != 0x2D else { return false }
        var hasNonASCII = false
        var schemeEnd: String.UTF8View.Index?
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end {
            let b = utf8[idx]
            if b <= 0x20 || b == 0x7F { return false }
            if b >= 0x80 {
                hasNonASCII = true
            } else if b == 0x3A && schemeEnd == nil {
                let n1 = utf8.index(after: idx)
                if n1 < end && utf8[n1] == 0x2F {
                    let n2 = utf8.index(after: n1)
                    if n2 < end && utf8[n2] == 0x2F {
                        schemeEnd = idx
                    }
                }
            }
            utf8.formIndex(after: &idx)
        }
        if hasNonASCII {
            for scalar in text.unicodeScalars where scalar.value >= 0x80 {
                if CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar) {
                    return false
                }
            }
        }
        guard let schemeEnd else { return true }
        let scheme = utf8[utf8.startIndex..<schemeEnd]
        guard scheme.count == 3 else { return false }
        let s0 = scheme[scheme.startIndex]
        let s1 = scheme[scheme.index(after: scheme.startIndex)]
        let s2 = scheme[scheme.index(scheme.startIndex, offsetBy: 2)]
        guard (s0 | 0x20) == 0x73, (s1 | 0x20) == 0x73, (s2 | 0x20) == 0x68 else { return false } // "ssh"
        let authStart = utf8.index(schemeEnd, offsetBy: 3)
        var authEnd = end
        if authStart < authEnd {
            let lastIdx = utf8.index(before: authEnd)
            if utf8[lastIdx] == 0x2F { authEnd = lastIdx }
        }
        var lastAt: String.UTF8View.Index?
        var scan = authStart
        while scan < authEnd {
            let b = utf8[scan]
            if b == 0x2F { return false }
            if b == 0x40 { lastAt = scan }
            utf8.formIndex(after: &scan)
        }
        let hostPortStart: String.UTF8View.Index
        if let lastAt {
            guard lastAt != authStart else { return false }
            hostPortStart = utf8.index(after: lastAt)
        } else {
            hostPortStart = authStart
        }
        guard hostPortStart < authEnd else { return false }
        let hostStart: String.UTF8View.Index
        let hostEnd: String.UTF8View.Index
        var portStart: String.UTF8View.Index?
        if utf8[hostPortStart] == 0x5B { // '['
            var closeBracket: String.UTF8View.Index?
            var p = utf8.index(after: hostPortStart)
            while p < authEnd {
                if utf8[p] == 0x5D {
                    closeBracket = p
                    break
                }
                utf8.formIndex(after: &p)
            }
            guard let closeBracket else { return false }
            hostStart = utf8.index(after: hostPortStart)
            hostEnd = closeBracket
            let afterClose = utf8.index(after: closeBracket)
            if afterClose < authEnd {
                guard utf8[afterClose] == 0x3A else { return false }
                portStart = utf8.index(after: afterClose)
            }
        } else {
            var firstColon: String.UTF8View.Index?
            var lastColon: String.UTF8View.Index?
            var p = hostPortStart
            while p < authEnd {
                if utf8[p] == 0x3A {
                    if firstColon == nil { firstColon = p }
                    lastColon = p
                }
                utf8.formIndex(after: &p)
            }
            if let lastColon {
                guard firstColon == lastColon else { return false }
                hostStart = hostPortStart
                hostEnd = lastColon
                portStart = utf8.index(after: lastColon)
            } else {
                hostStart = hostPortStart
                hostEnd = authEnd
            }
        }
        if let portStart {
            guard portStart < authEnd else { return false }
            var portValue: UInt32 = 0
            var p = portStart
            while p < authEnd {
                let b = utf8[p]
                guard b >= 0x30 && b <= 0x39 else { return false }
                portValue = portValue * 10 + UInt32(b - 0x30)
                if portValue > 65535 { return false }
                utf8.formIndex(after: &p)
            }
            guard portValue > 0 else { return false }
        }
        return hostStart < hostEnd && utf8[hostStart] != 0x2D
    }
}
