import AppKit
import CmuxNextActions
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextIcons

/// "Open Link in Browser Profile ▸" in a page's or a terminal's context
/// menu: one item per profile, each running `browserProfile.openLink` (the
/// action every entrypoint shares) at `target` (the pane or tab the link
/// was in). Shown when a web link was right-clicked and more than one
/// profile exists.
@MainActor
enum BrowserProfileLinkMenu {
    static func items(for link: URL?, target: ActionTargetRef?, machineID: String? = nil, services: AppServices) -> [NSMenuItem] {
        let profiles = services.browserProfiles.ordered
        guard let link, link.scheme == "http" || link.scheme == "https", profiles.count > 1, let title = services.registry.descriptor(for: "browserProfile.openLink")?.title else { return [] }
        let submenu = NSMenu()
        // Personal browser profiles live in the local daemon, which stores their asset icons.
        let asset = { [weak services] (icon: String?) in
            IconAssetImages.shared.menuImage(icon, owner: services?.machines.local, side: 16)
        }
        for item in profileItems(profiles, asset: asset, run: { [weak services] record in
            services?.registry.perform("browserProfile.openLink", invocation: ActionInvocation(
                target: target,
                arguments: ["browserProfile": .string(record.id), "url": .string(link.absoluteString)]).onMachine(machineID))
        }) {
            submenu.addItem(item)
        }
        let parent = NSMenuItem(title: title.hasSuffix("…") ? String(title.dropLast()) : title, action: nil, keyEquivalent: "")
        parent.submenu = submenu
        return [parent, .separator()]
    }

    /// One item per profile, titled by its name, with a uniform 16 pt leading icon column.
    static func profileItems(_ profiles: [BrowserProfileRecord], asset: (String?) -> NSImage? = { _ in nil },
                             run: @escaping @MainActor (BrowserProfileRecord) -> Void) -> [NSMenuItem] {
        BrowserProfileBadge.menuItems(profiles, asset: asset, run: run)
    }
}
