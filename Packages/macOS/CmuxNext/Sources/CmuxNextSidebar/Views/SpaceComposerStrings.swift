import Foundation

// The Create a Space page's copy (`SpaceComposerView`).
extension Strings {
    static var spaceComposerTitle: String { String(localized: "sidebar.spaceComposer.title", defaultValue: "Create a Space", bundle: .localizedModule) }
    static var spaceComposerSubtitle: String {
        String(localized: "sidebar.spaceComposer.subtitle", defaultValue: "Keep work, projects and life apart, each with its own workspaces.", bundle: .localizedModule)
    }
    static var spaceComposerNamePlaceholder: String { String(localized: "sidebar.spaceComposer.namePlaceholder", defaultValue: "Space name", bundle: .localizedModule) }
    static var spaceComposerIcon: String { String(localized: "sidebar.spaceComposer.icon", defaultValue: "Choose Icon", bundle: .localizedModule) }
    static var spaceComposerComputer: String { String(localized: "sidebar.spaceComposer.computer", defaultValue: "Computer", bundle: .localizedModule) }
    static var spaceComposerThisMac: String { String(localized: "sidebar.spaceComposer.computer.thisMac", defaultValue: "This Mac", bundle: .localizedModule) }
    static var spaceComposerAddRemoteHost: String { String(localized: "sidebar.spaceComposer.computer.addRemoteHost", defaultValue: "Add Remote Host…", bundle: .localizedModule) }
    static var spaceComposerRemoteHostLabel: String { String(localized: "sidebar.spaceComposer.computer.remoteHost", defaultValue: "Remote Host", bundle: .localizedModule) }
    static var spaceComposerRemoteHostPlaceholder: String { String(localized: "sidebar.spaceComposer.computer.remoteHostPlaceholder", defaultValue: "ssh://user@host", bundle: .localizedModule) }
    static var spaceComposerBrowserProfile: String { String(localized: "sidebar.spaceComposer.browserProfile", defaultValue: "Profile", bundle: .localizedModule) }
    static var spaceComposerTheme: String { String(localized: "sidebar.spaceComposer.theme", defaultValue: "Theme", bundle: .localizedModule) }
    static var spaceComposerBackground: String {
        String(localized: "sidebar.spaceComposer.background", defaultValue: "Background", bundle: .localizedModule)
    }
    static var spaceComposerBackgroundNone: String {
        String(localized: "sidebar.spaceComposer.background.none", defaultValue: "None", bundle: .localizedModule)
    }
    static var spaceComposerSetBackground: String {
        String(localized: "sidebar.spaceComposer.background.set", defaultValue: "Set Space Background", bundle: .localizedModule)
    }
    static var spaceComposerChooseBackground: String {
        String(localized: "sidebar.spaceComposer.background.choose", defaultValue: "Choose Background…", bundle: .localizedModule)
    }
    static var spaceComposerCreate: String { String(localized: "sidebar.spaceComposer.create", defaultValue: "Create Space", bundle: .localizedModule) }
    static var spaceComposerSameAsApp: String {
        String(localized: "sidebar.spaceComposer.theme.sameAsApp", defaultValue: "Same as App", bundle: .localizedModule)
    }
    static var spaceComposerNewBrowserProfile: String {
        String(localized: "sidebar.spaceComposer.browserProfile.new", defaultValue: "New Profile…", bundle: .localizedModule)
    }
    static var spaceComposerCancel: String { String(localized: "sidebar.spaceComposer.cancel", defaultValue: "Cancel", bundle: .localizedModule) }
}
