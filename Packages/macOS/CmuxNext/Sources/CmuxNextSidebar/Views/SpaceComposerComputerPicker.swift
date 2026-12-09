public import AppKit

/// The Create a Space page's Computer row: what the person picked (This Mac, a known host, a typed SSH host, or
/// cmux Cloud with an environment), the row's value, and the menu that picks it (``SpaceComposerComputerMenu``).
/// The App reads ``pick`` when the person presses Create and binds the space to it.
@MainActor
public final class SpaceComposerComputerPicker {
    public enum Pick: Equatable, Sendable {
        case local
        case host(destination: String, name: String)
        case customRemote
        /// cmux Cloud: each new workspace gets a new machine from `environment` (its id; `name` is its name).
        case cloud(environment: String, name: String)
    }

    /// One remote host the menu offers.
    public struct HostChoice: Equatable, Sendable {
        public let destination: String
        public let title: String
        public let name: String

        public init(destination: String, title: String, name: String) {
            self.destination = destination
            self.title = title
            self.name = name
        }
    }

    public private(set) var pick: Pick = .local
    private weak var view: SpaceComposerView?
    private let hosts: @MainActor () -> [HostChoice]
    /// What the cmux Cloud submenu shows now; nil until ``loadCloud(_:)`` starts, which hides the submenu.
    private var cloud: SpaceComposerComputerMenu.Cloud?
    private var cloudRead: Task<Void, Never>?
    private var readCloud: (@MainActor () async -> SpaceComposerComputerMenu.Cloud)?

    private lazy var owner: SpaceComposerComputerMenu = {
        let owner = SpaceComposerComputerMenu(
            pickLocal: { [weak self] in self?.choose(.local) },
            pickHost: { [weak self] destination in
                let name = self?.hosts().first { $0.destination == destination }?.name ?? destination
                self?.choose(.host(destination: destination, name: name))
            },
            addRemote: { [weak self] in self?.choose(.customRemote) })
        owner.pickCloud = { [weak self] id in self?.chooseCloud(id) }
        return owner
    }()

    /// - Parameters:
    ///   - hosts: The remote hosts the menu lists, read each time it opens.
    ///   - signInCloud: Starts the cmux sign-in (the submenu's Sign In row).
    public init(view: SpaceComposerView, hosts: @escaping @MainActor () -> [HostChoice], signInCloud: @escaping () -> Void) {
        self.view = view
        self.hosts = hosts
        owner.signInCloud = signInCloud
    }

    /// The menu the Computer row opens.
    public func menu() -> NSMenu {
        let selected: String? = if case .host(let destination, _) = pick { destination } else { nil }
        var shownCloud = self.cloud
        if case .environments(let list, _)? = shownCloud, case .cloud(let environment, _) = pick {
            shownCloud = .environments(list, current: environment)
        }
        let menu = owner.menu(
            isLocal: pick == .local,
            hosts: hosts().map { SpaceComposerComputerMenu.Host(destination: $0.destination, title: $0.title, isCurrent: selected == $0.destination) },
            isAddingRemote: pick == .customRemote,
            cloud: shownCloud)
        // Signed out or unavailable now: read again, so the next open shows a sign-in or a fix made since.
        switch self.cloud {
        case .signedOut?, .unavailable?: startCloudRead()
        case .loading?, .environments?, nil: break
        }
        return menu
    }

    /// The SSH destination the space binds to on Create: a picked host, or the typed one; nil for This Mac and Cloud.
    public var sshDestination: String? {
        switch pick {
        case .local, .cloud: nil
        case .host(let destination, _): destination
        case .customRemote: view.flatMap { $0.remoteHostText.isEmpty ? nil : $0.remoteHostText }
        }
    }

    /// Reads the cmux Cloud submenu's state in the background: `read` answers it (signed out, unavailable, or the
    /// team's environments). It reads again only when the menu opens on a signed-out or unavailable answer; nothing polls.
    public func loadCloud(_ read: @escaping @MainActor () async -> SpaceComposerComputerMenu.Cloud) {
        readCloud = read
        startCloudRead()
    }

    private func startCloudRead() {
        guard let read = readCloud else { return }
        cloudRead?.cancel()
        cloud = .loading
        // task-owner: the picker; one read, replaced by the next read or cancelled by ``stop()`` when the page goes.
        cloudRead = Task { [weak self] in
            let answer = await read()
            guard !Task.isCancelled else { return }
            self?.cloud = answer
        }
    }

    /// Ends the Cloud read when the page goes.
    public func stop() {
        cloudRead?.cancel()
        cloudRead = nil
    }

    private func chooseCloud(_ id: String) {
        guard case .environments(let list, _)? = cloud else { return }
        choose(.cloud(environment: id, name: list.first { $0.id == id }?.name ?? id))
    }

    private func choose(_ pick: Pick) {
        self.pick = pick
        guard let view else { return }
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
        case .cloud(_, let name):
            view.computerTitle = Strings.spaceComposerCloudValue(name)
            view.showsRemoteHostField = false
            view.setNameIfEmpty(name)
        }
    }
}
