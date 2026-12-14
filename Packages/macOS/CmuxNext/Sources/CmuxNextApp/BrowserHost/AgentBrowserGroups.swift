import CmuxNextBrowserHost
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import os

/// Presentation only. A group records who opened or first drove a tab. The live
/// lease badge remains the authority on who is driving it now.
@MainActor
final class AgentBrowserGroups {
    struct Owner: Equatable {
        let key: String
        let name: String

        init?(source: String, session: String, label: String?) {
            guard !session.isEmpty else { return nil }
            key = source + ":" + session
            let text = label.flatMap { $0.isEmpty ? nil : $0 } ?? session
            let line = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            var clean = ""
            for scalar in line.unicodeScalars {
                guard clean.unicodeScalars.count < 48, clean.utf8.count + scalar.utf8.count <= 128 else { break }
                if scalar.properties.generalCategory != .control && scalar.properties.generalCategory != .format {
                    clean.unicodeScalars.append(scalar)
                }
            }
            guard !clean.isEmpty else { return nil }
            name = clean
        }

        var color: String {
            let hash = key.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
            let palette = TabGroupWrites.defaultNewGroupColorOrder
            return palette.isEmpty ? "blue" : palette[Int(hash % UInt64(palette.count))]
        }

        static func driving(_ lease: ProviderLease?) -> Owner? {
            guard let lease, lease.state == "driving", lease.origin != "user" else { return nil }
            return Owner(source: "repl", session: lease.session, label: lease.label)
        }
    }

    /// One queue per pane. The next write sees the previous creation's store
    /// echo. Different panes never wait for each other or share a group.
    @MainActor final class Lane {
        private var tail: Task<Void, Never>?
        private var groups: [String: TabGroupID] = [:]

        @discardableResult
        func enqueue(_ write: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
            let previous = tail
            let task = Task { @MainActor in
                await previous?.value
                await DaemonCommandScope.$current.withValue(nil) { await write() }
            }
            tail = task
            return task
        }

        func remember(_ id: TabGroupID, for owner: Owner) { groups[owner.key] = id }

        /// A new tab can inherit the group of its opening anchor. Only correct
        /// that when we have a receipt for a different automated group.
        func eligible(pinned: Bool, current: TabGroupID?, newTab: Bool, owner: Owner) -> Bool {
            guard !pinned else { return false }
            guard let current else { return true }
            return newTab && groups[owner.key] != current && groups.values.contains(current)
        }

        func destination(for owner: Owner, live: Set<TabGroupID>) -> TabGroupID? {
            groups = groups.filter { live.contains($0.value) }
            return groups[owner.key]
        }
    }

    private let lanes = NSMapTable<PaneModel, Lane>(keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    private let handled = NSHashTable<TabModel>(options: [.weakMemory, .objectPointerPersonality])

    /// CLI and MCP app actions can finish before the store publishes their tab.
    func opened(_ surface: SurfaceID, session: String?, services: AppServices, newTab: Bool = true) {
        guard let session, !session.isEmpty, let connection = services.daemon.connection else { return }
        if let tab = services.daemon.store.tab(surface: surface), handled.contains(tab) { return }
        Task { @MainActor [weak services] in
            guard let services else { return }
            let store = services.daemon.store
            let listed = try? await ControlDeadline.shared.run(method: "agent tab group", deadline: .now + .seconds(5)) { @MainActor in
                for await visible in ObservationStream({ store.pane(containing: surface) != nil }) where visible { return true }
                return false
            }
            guard listed == true, services.daemon.connection === connection,
                  let tab = store.tab(surface: surface) else { return }
            let label = AgentSessionTab.liveTab(showing: session, host: nil, services: services)?.tab.name
            if let owner = Owner(source: "chat", session: session, label: label) {
                offer(tab, to: owner, services: services, newTab: newTab)
            }
        }
    }

    /// Never infer ownership from a visible name. A user can name a group
    /// after an agent, rename one we made, or take a tab out of it.
    func offer(_ tab: TabModel, to owner: Owner, services: AppServices, newTab: Bool,
               stillValid: @escaping @MainActor () -> Bool = { true }) {
        let daemon = services.daemon
        guard tab.kind == .browser, !handled.contains(tab), let pane = daemon.store.pane(holding: tab),
              !services.cache.browserTabs.isIncognitoPane(pane), daemon.supports(DaemonCapability.tabGroups.rawValue),
              let connection = daemon.connection else { return }
        let originalGroup = tab.tabGroup
        let lane = lanes.object(forKey: pane) ?? Lane()
        lanes.setObject(lane, forKey: pane)
        lane.enqueue { [weak services, weak pane, weak tab] in
            guard let services, let pane, let tab, stillValid(), daemon.connection === connection,
                  daemon.store.pane(holding: tab) === pane, !self.handled.contains(tab),
                  !services.cache.browserTabs.isIncognitoPane(pane) else { return }
            self.handled.add(tab)
            guard tab.tabGroup == originalGroup,
                  lane.eligible(pinned: tab.pinned, current: tab.tabGroup, newTab: newTab, owner: owner) else { return }
            let writes = TabGroupWrites(pane: pane, daemon: daemon)
            let live = Set(pane.tabGroups.map(\.id))
            do {
                if let group = lane.destination(for: owner, live: live) {
                    try await writes.add([tab], to: group)(connection, .generate())
                } else {
                    guard let id = try await writes.createReturningID([tab], name: owner.name, color: owner.color)(connection, .generate()) else { return }
                    lane.remember(id, for: owner)
                    _ = try? await ControlDeadline.shared.run(method: "agent group echo", deadline: .now + .seconds(3)) { @MainActor in
                        for await ready in ObservationStream({ pane.tabGroups.contains { $0.id == id } || daemon.store.pane(holding: tab) !== pane }) where ready { return true }
                        return false
                    }
                }
            } catch {
                self.handled.remove(tab)
                daemon.logger.error("Agent tab grouping failed: \(String(describing: error), privacy: .private)")
            }
        }
    }
}
