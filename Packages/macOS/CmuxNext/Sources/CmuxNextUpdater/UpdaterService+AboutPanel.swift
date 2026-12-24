import AppKit

extension UpdaterService {
    /// Opens About cmux (``AboutPanel``) with this build's PRs and its engines' versions.
    public func showAboutPanel() {
        about.show(readPullRequests: { [weak self] in await self?.currentBuildPullRequests() })
    }
}
