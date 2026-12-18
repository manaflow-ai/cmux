package import AppKit
import CmuxNextCompat
package import CmuxNextDaemon
import CmuxNextHome
import CmuxNextHomeModel
import CmuxNextWakeups
package import Foundation

extension HomeDirectory {
    private nonisolated struct AvatarSource: Equatable, Sendable {
        let owner: DaemonConnection?
        let chiefs: Set<String>
        let revision: UUID?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.owner === rhs.owner && lhs.chiefs == rhs.chiefs && lhs.revision == rhs.revision
        }
    }

    /// A restored chat can open without a Home list. Follow the owner and local roster here.
    package func followChiefAvatars(muxHome: URL, connection: @escaping @MainActor @Sendable () -> DaemonConnection?,
                                    chiefs: @escaping @MainActor @Sendable () -> Set<String>) {
        avatarWatch?.cancel()
        // task-owner: one observer per directory, replaced when Home starts again
        avatarWatch = Task { [weak self] in
            for await source in ObservationStream({ [weak self] in
                AvatarSource(owner: connection(), chiefs: chiefs(), revision: self?.avatarRevision)
            }) {
                guard let self, !Task.isCancelled else { return }
                avatarRead?.cancel()
                guard let owner = source.owner, !source.chiefs.isEmpty else { continue }
                let reader = HomeChiefAvatars(muxHome: muxHome, registry: DaemonChiefAvatarRegistry(connection: owner))
                let previous = chiefAvatars
                // task-owner: one cache check and registry read, cancelled when the owner or roster changes
                avatarRead = Task { [weak self] in
                    let cached = await HomeChiefAvatars.available(previous)
                    guard !Task.isCancelled, connection() === owner else { return }
                    if cached != previous, self?.chiefAvatars == previous { self?.chiefAvatars = cached }
                    let avatars = await reader.read(chiefs: source.chiefs, retaining: cached)
                    guard let self, !Task.isCancelled, connection() === owner, chiefAvatars != avatars else { return }
                    chiefAvatars = avatars
                }
            }
        }
    }

    /// A profile edit from Settings or a tool need not change any inbox row.
    package func refreshChiefAvatars() {
        avatarRead?.cancel()
        avatarRevision = UUID()
    }

    /// The caller cancels this watch when the conversation changes its owner or Chief.
    package func watchChiefHeader(chief: String?, files: HomeChiefFiles,
                                  display: @escaping @MainActor (NSImage?, String?) -> Void) -> Task<Void, Never> {
        // task-owner: the conversation header
        Task { [weak self] in
            if let chief {
                for await face in ObservationStream({ [weak self] in self?.chiefAvatars[chief] }) {
                    guard !Task.isCancelled, self != nil else { return }
                    await Self.showHeader(HomeChiefAvatars.headerAvatar(face: face), display: display)
                }
            } else {
                await Self.showHeader(HomeChiefAvatars.headerAvatar(files: files), display: display)
            }
        }
    }

    private static func showHeader(_ avatar: (text: String?, picture: Data?),
                                   display: @MainActor (NSImage?, String?) -> Void) async {
        let data = avatar.picture
        // task-owner: one decode, discarded if the host switched during the read
        let decoded = await Task.detached(priority: WorkPriority.userBlocking.taskPriority) { data.flatMap(HomePictureDecode.firstFrame) }.value
        guard !Task.isCancelled else { return }
        display(decoded.map { NSImage(cgImage: $0, size: .zero) }, avatar.text)
    }
}
