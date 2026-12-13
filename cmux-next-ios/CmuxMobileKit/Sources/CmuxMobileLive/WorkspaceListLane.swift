import CmuxMobileTransport
import Foundation
import OSLog

/// The channel a Mac's Workspaces list is read on: a `daemon` channel of its own on the link's
/// input lane (PROTOCOL.md "Lanes"), used for the list's pages and nothing else.
///
/// The list's pages used to be asked on the channel that subscribed, on the link's main stream,
/// where every channel's bytes share one TCP stream in the order they were queued. A chat that
/// streams, a browser's frames or a terminal's output queue up to 256 KiB each there, ahead of a
/// page's reply: over a relayed link of about 100 KB/s each page waited seconds, and with nothing
/// of it arriving for 15 s the phone gave the whole bind up, opened a new channel and asked again
/// behind the same queue (cellular, 2026-12-09: a new `daemon` channel every 20 to 35 s for ten
/// minutes while chat ran at 38 to 120 KB/s and the list got 3 to 15 KB/s). On the input lane the
/// pages have a stream and send buffers of their own, served before the main stream's.
///
/// What goes here: every `list-workspaces` request for a page of a list being read (``isPage(_:)``).
/// The Mac's daemon names a snapshot by its id whichever connection asks, and a page of the live
/// list by its position, so the channel that asks need not be the one that subscribed. The rest
/// (the first request with `known`, the catch-up `since`, every other command) stays on the bound
/// channel, whose events they are ordered with.
///
/// The channel opens at the first such request and declares the phone as the bound channel did
/// (`set-client-info`: the daemon cuts rows in the shape a connection declared), in the same write
/// as that request. A Mac that knows no lanes serves it as an ordinary channel. A link that cannot
/// open it, or a Mac that refuses it before answering anything, leaves the pages on the bound
/// channel, as before.
actor WorkspaceListLane {
    private let link: (any MacLink)?
    private let bound: DaemonClient
    private let deviceID: String
    private let deviceName: String
    private let liveness: (@Sendable () async -> Bool)?
    /// The pages go on the list's own lane (``LaneRouting``); off, on the input lane.
    private let ownLane: Bool
    private var client: DaemonClient?
    private var unavailable = false
    /// Channels opened for the pages (tests).
    private(set) var opened = 0

    init(link: (any MacLink)?, bound: DaemonClient, deviceID: String, deviceName: String,
         liveness: (@Sendable () async -> Bool)?, ownLane: Bool = LaneRouting.isOn) {
        self.link = link
        self.ownLane = ownLane
        self.bound = bound
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.liveness = liveness
    }

    /// Whether `params` asks for a page of a list being read: a page past the first (`after`), a
    /// page of a snapshot (its id), or a new snapshot's first page from a phone that holds no
    /// tree to compare (`known` absent or empty). A first request that says what the phone holds
    /// (`known` with a revision) is most often answered `unchanged` in a few hundred bytes, on the
    /// bound channel: no channel is opened for it.
    nonisolated static func isPage(_ params: [String: Any]) -> Bool {
        if params["after"] != nil || params["snapshot"] is String { return true }
        guard params["snapshot"] as? Bool == true else { return false }
        return (params["known"] as? [String: Any])?.isEmpty ?? true
    }

    /// `list-workspaces` with `json` (its params): on the list's channel when it names a page or a
    /// snapshot and the channel is there, else on the bound channel.
    nonisolated func request(_ json: Data) async throws -> Data {
        try await received(json).data
    }

    /// `request`, with when the reply came and its bytes on the wire (the list load's timing).
    nonisolated func received(_ json: Data) async throws -> DaemonClient.ReceivedLine {
        let params: [String: Any] = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
        guard Self.isPage(params), let lane = await channel() else {
            return try await bound.requestReceiving("list-workspaces", params: params)
        }
        do {
            return try await lane.requestReceiving("list-workspaces", params: params)
        } catch let error as LinkError where error.code != DaemonClient.replyTimeout {
            // The Mac refused the channel, or closed it, before it answered anything: the pages are
            // read on the bound channel, as before there was a list channel. One that answered and
            // then went is a lost channel like any other: the caller's bind ends and the next goes on.
            guard await lane.replyBytes == 0 else { throw error }
            await giveUp(lane)
            let again: [String: Any] = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            return try await bound.requestReceiving("list-workspaces", params: again)
        }
    }

    /// A setup's first page, on the list's channel alone: nil when the link gives none or the read
    /// fails there. The caller then asks it on the bound channel itself, after its own requests:
    /// asked there from here it could pass the setup's `set-client-info`, and the daemon cuts rows
    /// in the shape a connection declared.
    nonisolated func firstPage(_ json: Data) async -> DaemonClient.ReceivedLine? {
        let params: [String: Any] = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
        guard let lane = await channel() else { return nil }
        do {
            return try await lane.requestReceiving("list-workspaces", params: params)
        } catch let error as LinkError where error.code != DaemonClient.replyTimeout {
            // Refused or closed before it answered anything: the pages after it stay off it too.
            if await lane.replyBytes == 0 { await giveUp(lane) }
            return nil
        } catch {
            return nil
        }
    }

    /// The list's channel, opened at its first use; nil when the link has none to give.
    private func channel() async -> DaemonClient? {
        if let client { return client }
        guard !unavailable, let link, link.hasInputLane else { return nil }
        let began = ContinuousClock.now
        do {
            // Opened as the bound channel is: deflated unless `workspaces.deflate` is off.
            let args: [String: String] = WorkspaceSync.channelArgs()
            // The list's lane when routing is on; the link opens the input lane's channel itself
            // when the Mac or the carrier has no list lane.
            let channel = ownLane
                ? try await link.openListChannel(service: "daemon", args: args)
                : try await link.openInputChannel(service: "daemon", args: args)
            // Opened by another call meanwhile (the actor was free while this one opened).
            if let client {
                await channel.close(code: "eof", reason: "list channel open twice")
                return client
            }
            let opened = DaemonClient(channel: channel, compressed: !args.isEmpty)
            await opened.start()
            await opened.setLiveness(liveness)
            // Not waited for: the daemon answers a connection's lines in order, so the page that
            // follows is cut in the shape this declares.
            _ = try await opened.submit("set-client-info", params: WorkspaceSync.clientInfo(deviceID: deviceID, deviceName: deviceName))
            client = opened
            self.opened += 1
            WorkspaceSync.listLog.notice("workspaces list: list channel open ms=\(WorkspaceSync.milliseconds(since: began), privacy: .public) channel=\(channel.id, privacy: .public)")
            return opened
        } catch {
            unavailable = true
            WorkspaceSync.listLog.notice("workspaces list: no list channel (\(String(describing: error), privacy: .public)); pages stay on the bound channel")
            return nil
        }
    }

    private func giveUp(_ lane: DaemonClient) async {
        guard client === lane else { return }
        client = nil
        unavailable = true
        await lane.close()
        WorkspaceSync.listLog.notice("workspaces list: the Mac closed the list channel before answering; pages stay on the bound channel")
    }

    /// Bytes of replies the list's channel delivered (0 when it never opened).
    var replyBytes: UInt64 {
        get async { await client?.replyBytes ?? 0 }
    }

    /// Closes the list's channel: the read is whole, or its bind ended.
    func close() async {
        guard let client else { return }
        self.client = nil
        await client.close()
    }
}
