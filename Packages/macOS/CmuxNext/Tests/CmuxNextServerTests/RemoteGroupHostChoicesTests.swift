import CmuxNextServer
import Foundation
import Testing

/// New Remote Group lists the hosts a person can pick (remote-groups-DESIGN.md slice E): the
/// machines already connected, online Tailscale peers, then the `Host` aliases of `~/.ssh/config`,
/// each host once.
struct RemoteGroupHostChoicesTests {
    @Test func sshConfigAliasesSkipPatternsCommentsAndMatchBlocks() {
        let text = """
        # fleet
        Host mini cmux-mini
          HostName 100.1.2.3
        Host *.internal !bad
        host=box\tlinux-vm
        Host *
          ServerAliveInterval 30
        Match host foo
        Host Mini
        Include ~/.ssh/cloud-mac/config other.d/*
        """
        let config = SSHConfigHosts(text: text)
        #expect(config.aliases == ["mini", "cmux-mini", "box", "linux-vm"])
        #expect(config.includes == ["~/.ssh/cloud-mac/config", "other.d/*"])
    }

    @Test func connectedHostsComeFirstThenOnlinePeersThenAliasesEachOnce() {
        let peers = [
            HostCandidate(name: "studio", dnsName: "studio.tail1234.ts.net.", ip: "100.2.2.2", os: "macOS", online: true, alreadyPeer: false),
            HostCandidate(name: "old-box", dnsName: "old-box.tail1234.ts.net.", ip: "100.3.3.3", os: "linux", online: false, alreadyPeer: false),
            HostCandidate(name: "mini", dnsName: "mini.tail1234.ts.net.", ip: "100.1.1.1", os: "macOS", online: true, alreadyPeer: false),
        ]
        let choices = RemoteHostChoice.merge(connected: ["mini"], tailnet: peers, sshAliases: ["studio", "linux-vm", "Linux-VM"])
        #expect(choices.map(\.destination) == ["mini", "studio.tail1234.ts.net", "linux-vm"])
        #expect(choices.map(\.kind) == [.connected, .tailnet, .sshAlias])
        #expect(choices.map(\.name) == ["mini", "studio", "linux-vm"])
    }

    /// The palette asks synchronously: the catalog answers from its cache and refreshes it once a minute.
    @MainActor @Test func theCatalogListsPeersAndAliasesAfterItsRefresh() async {
        let peer = HostCandidate(name: "studio", dnsName: "studio.ts.net.", ip: "100.2.2.2", os: "macOS", online: true, alreadyPeer: false)
        let catalog = RemoteHostCatalog(connected: { ["mini"] }, peers: { [peer] }, aliases: { ["linux-vm"] })
        await catalog.reload()
        #expect(catalog.choices().map(\.destination) == ["mini", "studio.ts.net", "linux-vm"])
        #expect(catalog.choices().map(\.title).allSatisfy { !$0.isEmpty })
    }

    @Test func aliasesAreReadFromConfigAndItsIncludes() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "config.d"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "Include config.d/*\nHost mini\n".write(to: root.appending(path: "config"), atomically: true, encoding: .utf8)
        try "Host linux-vm\n".write(to: root.appending(path: "config.d/work"), atomically: true, encoding: .utf8)
        let read = { (path: String) in try? String(contentsOfFile: path, encoding: .utf8) }
        #expect(SSHConfigHosts.aliases(in: root, home: root, read: read) == ["mini", "linux-vm"])
        #expect(SSHConfigHosts.aliases(in: root.appending(path: "none"), home: root, read: read).isEmpty)
    }

    @Test func noHostsIsAnEmptyList() {
        #expect(RemoteHostChoice.merge(connected: [], tailnet: [], sshAliases: []).isEmpty)
    }
}

struct ServerRuntimeParityTests {
    @Test func sshConfigAndMergeEdgeCaseParity() {
        let cfg = """
        # comment café
        \tHOST   Alpha beta *bad ?q !neg  \r
        HostName 10.0.0.1\r
          host=GAMMA\tdelta\talpha
        Include ~/.ssh/conf.d/*  extra/cfg
        include=more.conf
        Host café CAFÉ
        """
        let parsed = SSHConfigHosts(text: cfg)
        #expect(parsed.aliases == ["Alpha", "beta", "GAMMA", "delta", "café"])
        #expect(parsed.includes == ["~/.ssh/conf.d/*", "extra/cfg", "more.conf"])

        // Edge cases for shortName: user@host.domain, trailing @, leading .
        let peers = [
            HostCandidate(name: "Box", dnsName: "box.tail.ts.net.", ip: "100.1.1.1", os: "linux", online: true, alreadyPeer: false),
            HostCandidate(name: "dup", dnsName: "me@ALPHA.tail.ts.net.", ip: "100.1.1.2", os: "macOS", online: true, alreadyPeer: false),
        ]
        let merged = RemoteHostChoice.merge(connected: ["user@alpha.example.com", "", "foo@", ".leading.dot"],
                                            tailnet: peers,
                                            sshAliases: ["BOX", "foo", "leading", "fresh"])
        #expect(merged.map(\.destination) == ["user@alpha.example.com", "foo@", ".leading.dot", "box.tail.ts.net", "fresh"])
    }

    @Test func joinedMachineAndViewedMachineParity() {
        let now = Date(timeIntervalSince1970: 1_700_000_100)
        let m1 = JoinedMachine(id: "m1", name: "Studio", state: .online, platform: "macOS", hostname: "studio.local",
                               meshPeerId: "peer-1", heartbeatAt: now.addingTimeInterval(-10))
        let m2 = JoinedMachine(id: "m2", name: "Box", state: .online, platform: "Linux", hostname: "box.local",
                               meshPeerId: nil, heartbeatAt: now.addingTimeInterval(-20))
        let m3 = JoinedMachine(id: "m3", name: "Box", state: .revoked, platform: "DARWIN", hostname: "box-old",
                               meshPeerId: nil, heartbeatAt: now.addingTimeInterval(-5))
        #expect(m1.isMac && !m2.isMac && m3.isMac)
        #expect(JoinedDialAnswer(refusal: "consent_required", platform: "macOS") == .consentRequired)
        #expect(JoinedDialAnswer(refusal: "consent_required", platform: "linux") == .unavailable(JoinedDialAnswer.outdated))
        #expect(JoinedMachine.nextExpiry([m1, m2, m3]) == now.addingTimeInterval(10))
        #expect(JoinedMachine.linkedMachine("joined:m1", in: [m1, m2]) == "peer-1")
        #expect(JoinedMachine.linkedMachine("joined:m2", in: [m1, m2]) == "joined:m2")
        #expect(JoinedMachine.linkedMachine("other", in: [m1, m2]) == "other")

        let routes: [[String: Any]] = [["daemonId": "peer-1", "host": "studio.local"], ["daemonId": "p2", "host": "BOX.LOCAL"]]
        #expect(m1.route(in: routes)?["daemonId"] as? String == "peer-1")
        #expect(m2.route(in: routes)?["daemonId"] as? String == "p2")
        let dupRoutes: [[String: Any]] = [["daemonId": "p2", "host": "BOX.LOCAL"], ["daemonId": "p3", "host": "box"]]
        #expect(m2.route(in: dupRoutes) == nil)

        #expect(ViewedMachine.match(name: "BOX", machineID: nil, joined: [m1, m2, m3], connected: []) == .joined(m2))
        #expect(ViewedMachine.match(name: "Studio", machineID: "m1", joined: [m1, m2], connected: [("s1", "Studio")], joinedByMachine: ["s1": "m1"]) == .connected("s1"))
        #expect(ViewedMachine.match(name: "web", machineID: nil, joined: [m1], connected: [("s1", "Web"), ("s2", "WEB")]) == .unknown)
        #expect(ViewedMachine.match(name: "web", machineID: nil, joined: [m1], connected: [("s1", "Web")]) == .connected("s1"))
    }
}
