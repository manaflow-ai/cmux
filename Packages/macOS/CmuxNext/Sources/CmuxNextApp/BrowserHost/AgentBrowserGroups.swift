import CmuxNextBrowserHost
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import CryptoKit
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
            let normalized = clean.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard !normalized.isEmpty else { return nil }
            name = normalized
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

    /// The daemon owns the group. Keep its normal tgrp_<32 hex> ID, using
    /// half for a fresh nonce and half to recognize our own creations after a
    /// restart. A delete followed by a create must never reuse a closed ID.
    /// This is a display hint only. No session name is stored in the ID.
    struct Group: Equatable {
        let id: TabGroupID
        let name: String
        let color: String?
        var customized = false

        static func makeID(owner: Owner, pane: String) -> TabGroupID {
            let nonce = String(format: "%016llx", UInt64.random(in: .min ... .max))
            return identifier(nonce: nonce, owner: owner, pane: pane, name: owner.name)
        }

        private static func identifier(nonce: String, owner: Owner, pane: String, name: String) -> TabGroupID {
            var data = Data()
            for field in ["agent-browser-v1", pane, owner.key, name, owner.color, nonce] {
                data.append(contentsOf: "\(field.utf8.count):".utf8)
                data.append(contentsOf: field.utf8)
            }
            let tag = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
            return TabGroupID(rawValue: "tgrp_" + nonce + tag)
        }

        func belongs(to owner: Owner, pane: String) -> Bool {
            guard !customized, color == owner.color, id.rawValue.hasPrefix("tgrp_"), id.rawValue.utf8.count == 37 else { return false }
            let nonce = String(id.rawValue.dropFirst(5).prefix(16))
            return id == Self.identifier(nonce: nonce, owner: owner, pane: pane, name: name)
        }
    }

    /// One queue per pane. The next write sees the previous creation's store
    /// echo. Different panes never wait for each other or share a group.
    @MainActor final class Lane {
        private var tail: Task<Void, Never>?
        private var groups: [String: Group] = [:]
        private var scope: String?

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

        func remember(_ id: TabGroupID, for owner: Owner) {
            groups[owner.key] = Group(id: id, name: owner.name, color: owner.color)
        }

        /// A new tab can inherit the group of its opening anchor. Only correct
        /// that when we have a receipt for a different automated group.
        func eligible(pinned: Bool, current: TabGroupID?, newTab: Bool, owner: Owner) -> Bool {
            guard !pinned else { return false }
            guard let current else { return true }
            return newTab && groups[owner.key]?.id != current && groups.values.contains { $0.id == current }
        }

        func destination(for owner: Owner, pane: String?, live: [Group]) -> TabGroupID? {
            if scope != pane {
                groups.removeAll()
                scope = pane
            }
            // A saved, renamed, recolored or moved group is now the person's.
            let current = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            groups = groups.filter { current[$0.value.id] == $0.value }
            if let known = groups[owner.key] { return known.id }
            guard let pane, let restored = live.first(where: { $0.belongs(to: owner, pane: pane) }) else { return nil }
            groups[owner.key] = restored
            return restored.id
        }
    }

    private let lanes = NSMapTable<PaneModel, Lane>(keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    private let handled = NSHashTable<TabModel>(options: [.weakMemory, .objectPointerPersonality])

    /// A dock or chat can briefly list the browser before a cross-pane move.
    /// When the chat itself docks, the browser stays put and has no excluded pane.
    static func isPlaced(in paneID: String?, awayFrom source: String?) -> Bool {
        guard let paneID else { return false }
        return paneID != source
    }

    /// CLI and MCP app actions can finish before the store publishes their tab.
    func opened(_ surface: SurfaceID, session: String?, services: AppServices, newTab: Bool = true,
                awayFrom source: String? = nil) {
        guard let session, !session.isEmpty, let connection = services.daemon.connection else { return }
        if let tab = services.daemon.store.tab(surface: surface), handled.contains(tab) { return }
        Task { @MainActor [weak services] in
            guard let services else { return }
            let store = services.daemon.store
            let listed = try? await ControlDeadline.shared.run(method: "agent tab group", deadline: .now + .seconds(5)) { @MainActor in
                for await visible in ObservationStream({
                    Self.isPlaced(in: store.pane(containing: surface)?.id, awayFrom: source)
                }) where visible { return true }
                return false
            }
            guard listed == true, services.daemon.connection === connection,
                  let tab = store.tab(surface: surface),
                  Self.isPlaced(in: store.pane(holding: tab)?.id, awayFrom: source) else { return }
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
            let durablePane = pane.resourceID?.rawValue
            let live = pane.tabGroups.map {
                Group(id: $0.id, name: $0.name, color: $0.color, customized: $0.isSaved || $0.savedID != nil || $0.icon != nil)
            }
            let destination = lane.destination(for: owner, pane: durablePane, live: live)
            guard tab.tabGroup == originalGroup,
                  lane.eligible(pinned: tab.pinned, current: tab.tabGroup, newTab: newTab, owner: owner) else { return }
            let writes = TabGroupWrites(pane: pane, daemon: daemon)
            do {
                if let group = destination {
                    try await writes.add([tab], to: group)(connection, .generate())
                } else {
                    let requested = durablePane.map { Group.makeID(owner: owner, pane: $0) }
                    let create = writes.createReturningID([tab], name: owner.name, color: owner.color, requestedID: requested)
                    guard let id = try await create(connection, .generate()) else { return }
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
