import Foundation

/// One host New Remote Group offers (remote-groups-DESIGN.md slice E): picking it makes the host a
/// remote group, connected over SSH to ``destination``.
public nonisolated struct RemoteHostChoice: Equatable, Sendable {
    /// Where the host comes from; the list shows connected hosts first, then Tailscale peers,
    /// then `~/.ssh/config` aliases.
    public enum Kind: String, Equatable, Sendable {
        /// A machine the app already has.
        case connected
        /// An online peer of this Mac's tailnet.
        case tailnet
        /// A `Host` alias of the user's OpenSSH config.
        case sshAlias
    }

    /// The SSH destination the action connects to (an alias, a MagicDNS name, `user@host`).
    public var destination: String
    /// The short name a person reads (the peer's or alias's name).
    public var name: String
    /// Where the host comes from.
    public var kind: Kind

    /// The palette row's title: the name and where the host comes from.
    public var title: String {
        let format = switch kind {
        case .connected: String(localized: "remoteGroup.host.connected", defaultValue: "%@ · Connected", table: "AddMachine", bundle: .localizedModule)
        case .tailnet: String(localized: "remoteGroup.host.tailnet", defaultValue: "%@ · Tailscale", table: "AddMachine", bundle: .localizedModule)
        case .sshAlias: String(localized: "remoteGroup.host.sshConfig", defaultValue: "%@ · SSH config", table: "AddMachine", bundle: .localizedModule)
        }
        return String(format: format, name)
    }

    /// - Parameters:
    ///   - destination: the SSH destination.
    ///   - name: the short name shown.
    ///   - kind: where the host comes from.
    public init(destination: String, name: String, kind: Kind) {
        self.destination = destination
        self.name = name
        self.kind = kind
    }

    /// The hosts to offer, each once: `connected` destinations, then online `tailnet` peers, then
    /// `sshAliases`. A host is the same one when its destination, or the first label of its name,
    /// matches case-insensitively (`mini` and `mini.tail1234.ts.net`); offline peers are left out.
    /// - Parameters:
    ///   - connected: the destinations of the app's machines.
    ///   - tailnet: Tailscale peers (`cmux-tui acp host candidates`).
    ///   - sshAliases: `~/.ssh/config` aliases (``SSHConfigHosts/aliases``).
    /// - Returns: the choices in offer order.
    public static func merge(connected: [String], tailnet: [HostCandidate], sshAliases: [String]) -> [RemoteHostChoice] {
        let total = connected.count + tailnet.count + sshAliases.count
        var choices: [RemoteHostChoice] = []
        choices.reserveCapacity(total)
        var seen: Set<String> = []
        seen.reserveCapacity(total * 2)
        func add(_ choice: RemoteHostChoice, sameName: Bool) {
            guard !choice.destination.isEmpty else { return }
            let k1 = lowercaseFast(choice.destination)
            guard !seen.contains(k1) else { return }
            let k2 = shortName(choice.destination)
            if k2 != k1, seen.contains(k2) { return }
            let k3: String?
            if sameName {
                k3 = nil
            } else {
                let nameKey = shortName(choice.name)
                if nameKey != k1, nameKey != k2, seen.contains(nameKey) { return }
                k3 = nameKey
            }
            seen.insert(k1)
            if k2 != k1 { seen.insert(k2) }
            if let k3, k3 != k1, k3 != k2 { seen.insert(k3) }
            choices.append(choice)
        }
        for destination in connected { add(RemoteHostChoice(destination: destination, name: destination, kind: .connected), sameName: true) }
        for peer in tailnet where peer.online {
            add(RemoteHostChoice(destination: peer.destination, name: peer.name, kind: .tailnet), sameName: peer.name == peer.destination)
        }
        for alias in sshAliases { add(RemoteHostChoice(destination: alias, name: alias, kind: .sshAlias), sameName: true) }
        return choices
    }
}

private nonisolated func lowercaseFast(_ text: String) -> String {
    var needsLower = false
    for b in text.utf8 {
        if b >= 0x80 { return text.lowercased() }
        if b >= 0x41 && b <= 0x5A { needsLower = true }
    }
    guard needsLower else { return text }
    var out = [UInt8](repeating: 0, count: text.utf8.count)
    var i = 0
    for b in text.utf8 { out[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b; i += 1 }
    return String(decoding: out, as: UTF8.self)
}

/// A host's first DNS label, lowercased, without a `user@`: `me@mini.tail.ts.net` is `mini`.
private nonisolated func shortName(_ host: String) -> String {
    let utf8 = host.utf8
    let start = utf8.startIndex
    var bareStart = start
    var bareEnd = utf8.endIndex
    // Match `host.split(separator: "@").last ?? host` (omitting empty subsequences).
    while bareEnd > start {
        let p = utf8.index(before: bareEnd)
        if utf8[p] == 0x40 { bareEnd = p } else { break }
    }
    if bareEnd == start {
        bareEnd = utf8.endIndex
    } else {
        var scan = bareEnd
        while scan > start {
            let p = utf8.index(before: scan)
            if utf8[p] == 0x40 { bareStart = scan; break }
            scan = p
        }
    }
    // Match `bare.split(separator: ".").first ?? bare` (omitting empty subsequences).
    var labelStart = bareStart
    while labelStart < bareEnd, utf8[labelStart] == 0x2E { labelStart = utf8.index(after: labelStart) }
    var labelEnd = bareEnd
    if labelStart == bareEnd {
        labelStart = bareStart
    } else if let dot = utf8[labelStart..<bareEnd].firstIndex(of: 0x2E) {
        labelEnd = dot
    }
    let slice = utf8[labelStart..<labelEnd]
    var needsLower = false
    for b in slice {
        if b >= 0x80 { return String(decoding: slice, as: UTF8.self).lowercased() }
        if b >= 0x41 && b <= 0x5A { needsLower = true }
    }
    if !needsLower {
        if labelStart == start && labelEnd == utf8.endIndex { return host }
        return String(decoding: slice, as: UTF8.self)
    }
    var out = [UInt8](repeating: 0, count: slice.count)
    var i = 0
    for b in slice { out[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b; i += 1 }
    return String(decoding: out, as: UTF8.self)
}
