import AppKit
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBrowserCore
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextSidebarActions

// New Space from the sidebar (the pull past the last space, the strip's +) makes the space at once, shows it, and
// opens the Create a Space page over its empty list (Lucas 2026-12-07, after Arc's). The palette, menus, keys and
// CLI keep making a space directly.
extension SidebarBridge {
    func beginSpaceComposer() {
        let context = AppActionContext(services: services)
        guard let state, (try? context.requireRooms()) != nil else {
            return SidebarIntentActions(registry: services.registry, remoteRuns: services.cmuxRemote.started).handle(.newProfile, sections: model.sections)
        }
        // A page already up keeps its space: New Space again goes back to its name field.
        if let composer = spaceComposer {
            composer.view.focusName()
            return
        }
        let previous = state.profileID, windowID = state.id, windows = services.windows
        do {
            try RoomHandlers.create(invocation: ActionInvocation(origin: .user), context) { [weak self] id, entered in
                windows.switchProfile(id, in: entered, opensNewTabPage: true)
                // A switch the window refused (an incognito window, another instance's space) shows no page.
                guard let self, entered.id == windowID, entered.profileID == id else { return }
                self.showSpaceComposer(for: id, previous: previous)
            }
        } catch {
            SidebarIntentActions(registry: services.registry, remoteRuns: services.cmuxRemote.started).handle(.newProfile, sections: model.sections)
        }
    }

    private func showSpaceComposer(for space: ProfileID, previous: ProfileID) {
        let composer = SpaceComposerController(space: space, previous: previous, services: services, bridge: self)
        spaceComposer = composer
        container.sidebarView.spaceComposer = composer.view
        container.sidebarView.layoutSubtreeIfNeeded()
        composer.view.focusName()
    }
}

/// One window's Create a Space page: the space it sets up and every choice's action.
final class SpaceComposerController {
    let space: ProfileID
    let previous: ProfileID
    let view = SpaceComposerView()
    private unowned let services: AppServices
    private weak var bridge: SidebarBridge?
    private var observation: Task<Void, Never>?
    /// The computer chosen in the Create a Space page: This Mac, a discovered host, or a custom SSH host.
    private enum ComputerPick: Equatable {
        case local
        case host(destination: String, name: String)
        case customRemote
    }
    private var computerPick: ComputerPick = .local
    /// The browser profiles before New Profile ran: the first one past them becomes the space's.
    private var profilesBeforeNew: Set<String>?
    /// The page took the keyboard back once from the new space's first page.
    private var refocused = false
    /// The window's workspace when the page opened: the switch keeps it until the new space's first page shows.
    private var openedOn: String?
    private var sawFirst = false

    init(space: ProfileID, previous: ProfileID, services: AppServices, bridge: SidebarBridge) {
        self.space = space
        self.previous = previous
        self.services = services
        self.bridge = bridge
        wire()
        observe()
    }

    private var context: AppActionContext { AppActionContext(services: services) }
    private var room: ProfileModel? { services.machines.local.store.profile(space) }

    private func wire() {
        view.color = GroupColor(stored: room?.color)
        view.onCreate = { [weak self] name, color in self?.create(name: name, color: color) }
        view.onCancel = { [weak self] in self?.cancel() }
        view.onSwipeBack = { [weak self] in self?.cancel() }
        view.onPickIcon = { [weak self] slot in self?.pickIcon(at: slot) }
        view.computerMenu = { [weak self] in self?.computerMenu() }
        view.onPickTheme = { [weak self] _ in self?.pickTheme() }
        view.browserProfileMenu = { [weak self] in self?.browserProfileMenu() }
        view.onPickBackground = { [weak self] _ in self?.pickBackground() }
    }

    // MARK: State

    private func shown() -> SpaceComposerShown {
        let room = room
        return SpaceComposerShown(exists: room != nil, shownSpace: bridge?.state?.profileID.rawValue, workspace: bridge?.state?.workspaceID, icon: room?.icon,
                     theme: room?.theme, browserProfile: room?.browserProfileID?.rawValue, background: services.themes.ownValue(.background, of: .window(space)),
                     profileIDs: services.browserProfiles.ordered.map(\.id))
    }

    private func observe() {
        // task-owner: the controller (cancelled in `dismiss`); event-driven (Observation)
        observation = Task { [weak self] in
            guard let first = self?.shown() else { return }
            self?.apply(first, created: false)
            for await next in ObservationStream({ [weak self] in self?.shown() ?? first }) {
                self?.apply(next, created: true)
            }
        }
    }

    private func apply(_ state: SpaceComposerShown, created: Bool) {
        // The space went (deleted elsewhere), or the window moved to another space (a swipe): the page goes, the
        // space stays as it is.
        if created, !state.exists || state.shownSpace != space.rawValue { return dismiss() }
        view.icon = SpaceComposerView.iconImage(state.icon)
        view.themeTitle = state.theme
        view.backgroundTitle = SpaceComposerBackgroundStep.title(state.background)
        view.browserProfileTitle = services.browserProfiles.displayName(state.browserProfile)
        // The new space's first page takes the keyboard when it opens; the name field takes it back once.
        if !sawFirst {
            sawFirst = true
            openedOn = state.workspace
        }
        if created, !refocused, let workspace = state.workspace, workspace != openedOn {
            refocused = true
            view.focusName()
        }
        if let before = profilesBeforeNew, let made = state.profileIDs.first(where: { !before.contains($0) }) {
            profilesBeforeNew = nil
            setBrowserProfile(made)
        }
    }

    // MARK: Choices

    private func pickIcon(at slot: NSView) {
        let history = IconHistory.space(context), id = space.rawValue, current = room?.icon
        let assets = IconAssetStore.owner(services.machines.local)
        services.iconPicker.pick(current: current, target: "space:\(id)", at: IconPickerService.Anchor(view: slot, rect: slot.bounds), assets: assets) { result in
            switch result {
            case .set(let icon): try? history.change(id, from: current, to: icon, origin: .user)
            case .clear: try? history.change(id, from: current, to: nil, origin: .user)
            case .cancel: break
            }
        }
    }

    /// The palette's theme step for this space, with its live preview (`space.setTheme`).
    private func pickTheme() {
        let invocation = ActionInvocation(target: ActionTargetRef(kind: .profile, id: space.rawValue), origin: .user)
        _ = services.registry.ask("space.setTheme", invocation, ActionArgumentAsk(argument: "theme", initialText: nil))
    }

    private func computerMenu() -> NSMenu {
        let choices = services.remoteSpaces.hosts.choices()
        let selected: String? = if case .host(let destination, _) = computerPick { destination } else { nil }
        return computerMenuOwner.menu(
            isLocal: computerPick == .local,
            hosts: choices.map { SpaceComposerComputerMenu.Host(destination: $0.destination, title: $0.title, isCurrent: selected == $0.destination) },
            isAddingRemote: computerPick == .customRemote
        )
    }

    private lazy var computerMenuOwner = SpaceComposerComputerMenu(
        pickLocal: { [weak self] in self?.pickComputer(.local) },
        pickHost: { [weak self] destination in
            let name = self?.services.remoteSpaces.hosts.choices().first { $0.destination == destination }?.name ?? destination
            self?.pickComputer(.host(destination: destination, name: name))
        },
        addRemote: { [weak self] in self?.pickComputer(.customRemote) }
    )

    private func pickComputer(_ pick: ComputerPick) {
        computerPick = pick
        switch pick {
        case .local:
            view.computerTitle = nil
            view.showsRemoteHostField = false
        case .host(_, let name):
            view.computerTitle = name
            view.showsRemoteHostField = false
            view.setNameIfEmpty(name)
        case .customRemote:
            view.computerTitle = SpaceComposerComputerMenu.remoteHostTitle
            view.showsRemoteHostField = true
            view.focusRemoteHost()
        }
    }

    private func browserProfileMenu() -> NSMenu {
        let current = room?.browserProfileID?.rawValue
        return profileMenu.menu(services.browserProfiles.ordered.map { record in
            SpaceComposerProfileMenu.Profile(id: record.id, name: record.name, isCurrent: current.map { $0 == record.id } ?? record.isDefault)
        })
    }

    /// Set Space Background: the space's own window background, previewed live on its window.
    private func pickBackground() {
        let space = space, themes = services.themes, window = services.windows.controllers.first { $0.state.profileID == space }
        services.palette.show(page: SpaceComposerBackgroundStep.page(catalog: services.backdropCatalog.catalog.choices, current: themes.ownValue(.background, of: .window(space)),
            choose: { themes.setOwnValue($0, .background, of: .window(space)) }, preview: { [weak window] in if let window { themes.applyWindowBackground(window, preview: $0) } }), relativeTo: window?.window)
    }

    private lazy var profileMenu = SpaceComposerProfileMenu(
        pick: { [weak self] id in self?.setBrowserProfile(id) },
        makeNew: { [weak self] in self?.makeBrowserProfile() })

    private func setBrowserProfile(_ id: String) {
        let isDefault = services.browserProfiles.record(id)?.isDefault ?? false
        let key = BrowserProfileKey(rawValue: id)
        RoomHandlers.update(space, context) { try await $0.updateProfile($1, browserProfileID: isDefault ? .clear : .set(key)) }
    }

    private func makeBrowserProfile() {
        profilesBeforeNew = Set(services.browserProfiles.ordered.map(\.id))
        _ = services.registry.perform("browserProfile.new", invocation: ActionInvocation(origin: .user))
    }

    // MARK: Create, cancel

    private func create(name: String, color: GroupColor?) {
        let destination: String? = switch computerPick {
        case .local: nil
        case .host(let destination, _): destination
        case .customRemote: view.remoteHostText.isEmpty ? nil : view.remoteHostText
        }
        if let destination {
            let tempWorkspace = bridge?.state?.workspaceID.flatMap { id in id != openedOn ? id : nil }
            do {
                try services.remoteSpaces.coordinator.bind(space: space, destination: destination, windowID: bridge?.state?.id,
                                               temporaryLocalWorkspace: tempWorkspace, offerInstall: true)
            } catch {
                CloudPresenter.failure(error, in: bridge?.state.flatMap { services.windows.controller(for: $0.id)?.window })
                return
            }
        }
        let update: FieldUpdate<String> = color.map { .set($0.rawValue) } ?? .unchanged
        RoomHandlers.update(space, context) { try await $0.updateProfile($1, name: name, color: update) }
        dismiss(.created)
    }

    /// Removes the space this page made and shows the space the window had before.
    private func cancel() {
        services.remoteSpaces.coordinator.forget(space: space)
        let state = bridge?.state, id = space, registry = services.registry
        // The space goes once the page has slid away: removed under the slide, its rows and dots reload mid-motion.
        // Through Delete Space, as a person's delete: it asks while a program runs in the space (work started in
        // it while the page showed) and offers the space back in its toast.
        dismiss(.cancelled) {
            _ = registry.perform("space.delete", invocation: ActionInvocation(target: ActionTargetRef(kind: .profile, id: id.rawValue), origin: .user))
        }
        if let state, state.profileID == id, services.machines.local.store.profile(previous) != nil {
            services.windows.switchProfile(previous, in: state, opensNewTabPage: false)
        }
    }

    /// Takes the page away: at once (`exit` nil: the space went elsewhere, or the window moved to another space),
    /// or with the exit's motion (``SidebarView/closeSpaceComposer(_:completion:)``). `completion` runs once the
    /// page is off screen.
    func dismiss(_ exit: SidebarView.SpaceComposerExit? = nil, completion: (() -> Void)? = nil) {
        observation?.cancel()
        observation = nil
        guard let bridge, bridge.spaceComposer === self else {
            completion?()
            return
        }
        bridge.spaceComposer = nil
        let sidebar = bridge.container.sidebarView
        guard let exit else {
            sidebar.spaceComposer = nil
            completion?()
            return
        }
        sidebar.closeSpaceComposer(exit, completion: completion)
    }
}
