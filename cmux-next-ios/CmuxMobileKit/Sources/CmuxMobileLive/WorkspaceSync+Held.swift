import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation
import os

/// The Workspaces list after the Mac's daemon restarted: the phone says which rows it holds and
/// is sent the ones that differ (`list-workspaces {have, limit}`, `list-workspaces-have-v1`), not
/// the list (`WorkspaceProjection+Held.swift` has the measurement and the merge).
extension WorkspaceSync {
    /// The client capability that asks for each `list-workspaces` row's digest (`h`), with the
    /// second slim row.
    nonisolated static let rowDigestCapability = "list-workspaces-row-digest-v1"
    /// The daemon capability: it answers `have`.
    nonisolated static let haveCapability = "list-workspaces-have-v1"

    /// Off, a place the Mac cannot answer is read as pages, as before.
    nonisolated static let saysRowsHeld = false

    /// Asks `client` for what differs from the rows `projection` holds and merges it, after the Mac
    /// could not answer the place they were read at (`since_stale`). `.stale` when the Mac's daemon
    /// does not answer `have`, this phone reads no digests, or the answer does not add up: the
    /// caller reads the list as pages, as before. Never `.unchanged`.
    func caughtUpHolding(_ client: DaemonClient, _ projection: WorkspaceProjection,
                         at point: TimelineWord) async -> WorkspaceProjection.CaughtUp {
        guard Self.saysRowsHeld, daemonCapabilities?.contains(Self.haveCapability) == true,
              Self.listCapabilities().contains(Self.rowDigestCapability),
              let have = await projection.have() else { return .stale }
        let mac: String = macID
        let asked = ContinuousClock.now
        let params: [String: Any] = ["have": have.params, "limit": Self.wholeListPageLimit]
        guard let line = try? await client.requestReceiving("list-workspaces", params: params) else { return .stale }
        let caught = await projection.caughtUp(holding: line.data, asked: have)
        let ms: Int = Self.milliseconds(since: asked)
        let state: TimelineWord
        var rows = 0
        switch caught {
        case .whole(_, let changed):
            state = "held"
            rows = changed
        case .behind(_, let changed):
            state = "held_behind"
            rows = changed
        case .stale, .unchanged: state = "held_stale"
        }
        Self.listLog.notice("workspaces list: catch-up \(state.value, privacy: .public) at=\(point.value, privacy: .public) ms=\(ms, privacy: .public) bytes=\(line.data.count, privacy: .public) rows=\(rows, privacy: .public) said=\(have.ids.count, privacy: .public)")
        if SessionTimeline.shared.isOn {
            SessionTimeline.shared.emit(.list, "delta", codes: ["mac": .hash(mac), "state": state, "rule": point],
                                        numbers: ["ms": Double(ms), "bytes": Double(line.data.count), "rows": Double(rows)])
        }
        return caught
    }
}
