import CmuxNextDesign
public import CmuxNextSettings
public import Foundation

/// What cmux says in the sidebar's notice card while a chosen sidebar helper does not draw (cmux's own sidebar
/// shows then): what happened, one way to fix it and, always, the way back to cmux's own sidebar.
public nonisolated struct RemoteLayerSidebarNotice: Equatable, Sendable {
    public nonisolated struct Action: Equatable, Sendable {
        public var id: String
        public var title: String
        public var prominent: Bool
    }

    public static let builtIn = "builtIn", reopen = "reopen", forceQuit = "forceQuit", add = "add", useBuild = "useBuild"

    /// The state it is about: a notice is shown once per state, and goes when the state does.
    public var id: String
    public var symbol: String
    public var title: String
    public var detail: String
    public var actions: [Action]
    /// The x's label.
    public var dismissLabel: String
}

/// The helper app that draws the left sidebar, for every window: which one the person chose, each window's host of
/// it, the notice while it does not draw, and the control socket's `remoteLayer.sidebar.*`.
///
/// The choice is the setting `sidebar.workspaceListApp` with the value `helper:PATH` (an extension's id there draws
/// the workspace list alone, `cmux.sidebar/1`). It is a setting, so it is kept per build channel, restored at launch,
/// and cleared from Settings, the CLI, the menu and the notice card: none of them is drawn by the helper.
@MainActor
public final class RemoteLayerSidebarHelpers {
    public nonisolated static let settingPath = ["sidebar", "workspaceListApp"]
    nonisolated static let prefix = "helper:"

    private(set) weak var panes: RemoteLayerPanes?
    /// The setting's value now (tests give their own).
    public var chosen: @MainActor @Sendable () -> String? = { DesignSettings.shared.sidebarSections.workspaceListApp }
    /// Writes the setting (nil: unset). The App's, through the settings owner; nil before it is set and in tests.
    public var write: (@MainActor (String?, SettingWriter) async throws -> Void)?
    /// Shows a notice in the sidebar's card until the person answers (the action's id; nil for the x) or the caller is
    /// cancelled, which takes the card away. The App's.
    public var ask: (@MainActor (RemoteLayerSidebarNotice) async -> String?)?
    private(set) var hosts: [String: RemoteLayerSidebarHost] = [:]
    /// The notice last shown, answered or not: the same state does not ask twice.
    private(set) var noticed: RemoteLayerSidebarNotice?
    private var asking: Task<Void, Never>?

    init(panes: RemoteLayerPanes) { self.panes = panes }

    /// Writes the setting through the app's settings owner (`settings`: nil until it is made).
    public func writes(through settings: @escaping @MainActor () -> SettingsController?) {
        write = { value, writer in
            guard let settings = settings() else { throw CancellationError() }
            try await settings.setSetting(at: Self.settingPath, to: value.map { .string($0) }, by: writer)
        }
    }

    /// The helper path a setting value names: `helper:PATH` with a path; nil for an extension's id or nothing.
    public nonisolated static func path(from setting: String?) -> String? {
        guard let setting, setting.hasPrefix(prefix) else { return nil }
        let path = setting.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return path.isEmpty ? nil : (path as NSString).expandingTildeInPath
    }

    /// The setting value that names the helper at `path`.
    public nonisolated static func setting(for path: String) -> String { prefix + path }

    /// The chosen sidebar helper's path, nil for cmux's own sidebar.
    public var chosenPath: String? { Self.path(from: chosen()) }

    /// The host of `window`'s sidebar, made once. It starts nothing while no helper is chosen.
    public func host(window: String) -> RemoteLayerSidebarHost {
        if let host = hosts[window] { return host }
        let host = RemoteLayerSidebarHost(window: window, helpers: self)
        hosts[window] = host
        return host
    }

    func released(_ host: RemoteLayerSidebarHost) {
        if hosts[host.window] === host { hosts[host.window] = nil }
        hostChanged()
    }

    /// `remoteLayer.sidebar.state`: the chosen helper and each window's session of it.
    public func state() -> [String: Any] {
        var windows: [String: Any] = [:]
        for (window, host) in hosts {
            var report: [String: Any] = host.session.flatMap { panes?.report(host.key, $0) } ?? [:]
            report["tab"] = host.key
            report["drawn"] = host.isDrawn
            windows[window] = report
        }
        return ["sidebar": chosenPath ?? NSNull(), "windows": windows]
    }

    // MARK: The notice

    /// A host's helper changed state: the card follows.
    func hostChanged() {
        let next = hosts.keys.sorted().compactMap { hosts[$0] }.compactMap { host in
            host.session.flatMap { Self.notice(for: $0.phase, name: $0.name, preview: $0.preview != nil, restarts: host.restarts) }
        }.first
        guard next != noticed else { return }
        asking?.cancel()
        asking = nil
        noticed = next
        guard let next, let ask else { return }
        // task-owner: the one open notice; a new state cancels it, which takes its card away.
        asking = Task { [weak self] in
            let chosen = await ask(next)
            guard !Task.isCancelled, let self, let chosen else { return }
            await self.answered(chosen)
        }
    }

    /// The notice for a session in `phase`; nil while it draws or is about to. `preview`: it runs a new build the person
    /// has not said to use. `restarts`: how often it ended and cmux started it again by itself; the first is not told,
    /// since the helper is back a second later.
    static func notice(for phase: RemoteLayerPaneSession.Phase, name: String, preview: Bool = false, restarts: Int = 0) -> RemoteLayerSidebarNotice? {
        typealias Notice = RemoteLayerSidebarNotice
        typealias Strings = RemoteLayerStrings
        func notice(_ kind: String, _ symbol: String, _ title: String, _ detail: String, fix: (id: String, title: String)?) -> Notice {
            let actions = (fix.map { [Notice.Action(id: $0.id, title: $0.title, prominent: true)] } ?? [])
                + [Notice.Action(id: Notice.builtIn, title: Strings.sidebarBuiltIn, prominent: false)]
            return Notice(id: "sidebar-helper." + kind, symbol: symbol, title: title, detail: detail, actions: actions,
                          dismissLabel: Strings.approvalNotNow)
        }
        switch phase {
        case .running where preview:
            return notice("preview", "eye", Strings.approvalChangedTitle(name), Strings.sidebarFallback, fix: (Notice.useBuild, Strings.approvalAllowChange))
        case .starting where restarts > 1:
            return notice("restarting", "exclamationmark.triangle", Strings.crashed(name), Strings.sidebarFallback, fix: nil)
        case .empty, .starting, .running:
            return nil
        case .paused:
            return notice("quit", "stop.circle", Strings.quit(name), Strings.sidebarFallback, fix: (Notice.reopen, Strings.reopen))
        case .notResponding:
            return notice("hang", "hourglass", Strings.notResponding(name), Strings.notRespondingDetail, fix: (Notice.forceQuit, Strings.forceQuit))
        case .ended(let reason, true):
            return notice("crashed:" + reason, "exclamationmark.triangle", Strings.crashed(name), Strings.crashedDetail(reason),
                          fix: (Notice.reopen, Strings.reopen))
        case .ended(let reason, false):
            return notice("quit:" + reason, "stop.circle", Strings.quit(name), Strings.sidebarFallback, fix: (Notice.reopen, Strings.reopen))
        case .blocked(.notAdded):
            return notice("blocked:not_added", "lock.shield", Strings.notAdded(name), Strings.notAddedDetail, fix: (Notice.add, Strings.add))
        case .blocked(.notSealed):
            return notice("blocked:not_sealed", "lock.shield", Strings.notSealed(name), Strings.notSealedDetail, fix: (Notice.add, Strings.showOnce))
        case .blocked(.notSigned):
            return notice("blocked:not_signed", "xmark.shield", Strings.notSigned(name), Strings.notSignedDetail, fix: nil)
        case .blocked(.notAllowedSource):
            return notice("blocked:not_allowed_source", "xmark.shield", Strings.notAllowedSource(name), Strings.notAllowedSourceDetail, fix: nil)
        }
    }

    /// The person's choice on the notice card, in every window's host it fits.
    func answered(_ action: String) async {
        let sessions = hosts.keys.sorted().compactMap { hosts[$0]?.session }
        switch action {
        case RemoteLayerSidebarNotice.builtIn:
            try? await write?(nil, .user)
        case RemoteLayerSidebarNotice.reopen:
            for session in sessions {
                switch session.phase {
                case .ended, .paused: session.start()
                default: break
                }
            }
        case RemoteLayerSidebarNotice.forceQuit:
            for session in sessions where session.phase == .notResponding { session.forceQuit() }
        case RemoteLayerSidebarNotice.add:
            await addBlocked(sessions)
        case RemoteLayerSidebarNotice.useBuild:
            // The click on the notice only asks: the approval card takes the person's own click.
            guard let panes, let build = sessions.compactMap(\.preview).first else { return }
            if await panes.ask(build, changed: true, requester: .person) == .added { await panes.accepted(build) }
        default: break
        }
    }

    /// Add or Show Once on the notice: cmux's approval card asks the person, once for every window, and on their Add
    /// each blocked window starts the helper with their word.
    private func addBlocked(_ sessions: [RemoteLayerPaneSession]) async {
        let blocked: [(session: RemoteLayerPaneSession, block: RemoteLayerHelperBlock)] = sessions.compactMap {
            if case .blocked(let block) = $0.phase { return ($0, block) }
            return nil
        }
        guard let panes, let first = blocked.first, let signer = first.block.signer else { return }
        let onlyThisStart = if case .notSealed = first.block { true } else { false }
        let answer = if onlyThisStart { await panes.askOnce(signer, requester: .person) } else {
            await panes.ask(signer, changed: false, requester: .person)
        }
        guard answer == .added else { return }
        for entry in blocked where entry.block.signer == signer {
            if case .blocked = entry.session.phase { entry.session.start(once: signer) }
        }
    }
}
