public import Foundation

extension DeepLink {
    /// A guest's fork link (`cmux://share-fork?origin=&share=&fork=&claim=`, docs/chat-share-fork.md in
    /// cmux-platform): its host in the `cmux` scheme or this build's. Only the scheme and host; acpmux's
    /// `_acpmux/share_fork_land` reads the rest and refuses a link it cannot land.
    public static func isShareFork(_ url: URL, linkScheme: String) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == chiefScheme || scheme == linkScheme.lowercased() else { return false }
        return url.host()?.lowercased() == "share-fork"
    }
}
