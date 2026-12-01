import CmuxConnectivityTelemetry
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

// The chat list's watch pauses while no screen showing it is on screen, and follows from its
// cursor when one comes back, as the Mac's web pane does for a hidden page (webviews
// `sessionPages.ts` `pause`, acpmux `server/list_reply.rs` `watch`). Paused, acpmux sends this
// connection no row changes and no new asks of chats it is not attached to; an open chat is
// attached and still streams. Leo, on a throttled cellular plan: "it's just a refreshed thing
// that doesnt even serve up the cache". Measured on his Mac the same day: the watch alone was
// about 188 KB/s raw, nearly all of it other machines' chats, while he looked at none of them.

/// `listWatchPause`: off by default until it is tried on a real phone.
enum AcpmuxListPause {
    static let enabledKey = "cmuxMobile.settings.listWatchPause"

    static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// How long a pause or a resume waits for its reply, or for a channel that is coming up.
    static let timeout: Duration = .seconds(20)
}

extension AcpmuxHub {
    /// Whether a screen that shows this Mac's chat list (its rows, asks or the counts read from
    /// them) is on screen. Off screen, with ``AcpmuxListPause`` on, the watch pauses; back on
    /// screen it reads the rows changed since its cursor before anything else, so the list shows
    /// what the Mac has now, never a blank or an old list.
    public func listShown(_ shown: Bool) {
        guard listHidden == shown else { return }
        listHidden = !shown
        queueListWatch()
    }

    /// Brings the watch to what the screens want, after any change already on its way (one at a
    /// time, in order: a pause and a resume never cross on the wire).
    func queueListWatch() {
        let previous = listWatchTask
        listWatchTask = Task { [weak self] in
            await previous?.value
            await self?.settleListWatch()
        }
    }

    private func settleListWatch() async {
        let wantsPause = listHidden && listPauseEnabled()
        if wantsPause, !listPaused {
            await pauseListWatch()
        } else if !wantsPause, listPaused {
            await resumeListWatch()
        }
    }

    /// Turns the watch off on this connection. The rows and cursor stay: the resume follows
    /// from them. A connection still coming up is waited for, since its watch turns on with its
    /// first page.
    private func pauseListWatch() async {
        guard await waitUntilReady(timeout: AcpmuxListPause.timeout, clock: steadyClock),
              listHidden, listPauseEnabled(), let connection else { return }
        listPaused = true
        do {
            _ = try await connection.request("_acpmux/watch", .object(["enabled": .bool(false)]),
                                             timeout: AcpmuxListPause.timeout)
            ConnectivityTelemetry.shared.record(.hub, "list_paused", outcome: .success)
        } catch {
            // Whether acpmux turned it off is not known: still counted paused, so the resume
            // follows from the cursor either way.
            log.error("acpmux list pause: \(String(describing: error), privacy: .public)")
        }
    }

    /// Turns the watch on again and lays the rows changed while it was off over the list: a
    /// follow from the cursor when the hub holds the whole list, else the newest page (read
    /// as a connection reads it). Asks opened while it was off are read for the chats that
    /// changed. With no ready connection there is nothing to do: the next one watches and
    /// follows on its own.
    private func resumeListWatch() async {
        listPaused = false
        guard isReady, let connection else { return }
        do {
            if let followed = try await followList(on: connection, timeout: AcpmuxListPause.timeout) {
                onWatchEvent?(.sessionsChanged(followed))
                ConnectivityTelemetry.shared.record(.hub, "list_resumed", outcome: .success, fields: [
                    "changed": .number(Double(followed.changed.count)), "gone": .number(Double(followed.gone.count)),
                ])
                await seedPending(connection, requestTimeout: AcpmuxListPause.timeout, among: Set(followed.changed.keys))
                return
            }
            guard self.connection === connection else { return }
            let page = try await connection.request("_acpmux/watch", Self.firstPageParams, timeout: AcpmuxListPause.timeout)
            guard self.connection === connection else { return }
            let rows = try AcpmuxConnection.pageRows(page)
            let cursor = try AcpmuxConnection.nextCursor(page)
            let first = applyFirstPage(rows, whole: cursor == nil)
            listCursor.listed(seq: AcpmuxListCursor.seq(page["listSeq"]), epoch: page["listEpoch"]?.stringValue)
            onWatchEvent?(.sessionsLoaded(Array(sessions.values)))
            ConnectivityTelemetry.shared.record(.hub, "list_resumed", outcome: .success, fields: [
                "page": .number(Double(first.ids.count)),
            ])
            if let cursor {
                restOfList?.cancel()
                restOfList = Task { [weak self] in
                    await self?.readRest(after: cursor, on: connection, firstPage: first.ids, timeout: AcpmuxListPause.timeout)
                }
            }
            await seedPending(connection, requestTimeout: AcpmuxListPause.timeout, among: cursor == nil ? nil : first.ids)
        } catch {
            // The rows held stay on screen; the next time the list comes back it follows again.
            if self.connection === connection { listPaused = true }
            ConnectivityTelemetry.shared.record(.hub, "list_resumed", outcome: .failure)
            log.error("acpmux list resume: \(String(describing: error), privacy: .public)")
        }
    }
}
