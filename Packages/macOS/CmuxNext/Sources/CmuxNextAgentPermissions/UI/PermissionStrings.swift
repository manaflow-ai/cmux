import Foundation

/// Every user-facing string of the permission card, localized.
struct PermissionStrings {
    func title(_ kind: PermissionKind) -> String {
        switch kind {
        case .fullDiskAccess: String(localized: "agentPermissions.title.full_disk_access", defaultValue: "Allow Full Disk Access?", bundle: .localizedModule)
        case .accessibility: String(localized: "agentPermissions.title.accessibility", defaultValue: "Allow Accessibility?", bundle: .localizedModule)
        case .screenRecording: String(localized: "agentPermissions.title.screen_recording", defaultValue: "Allow Screen Recording?", bundle: .localizedModule)
        case .automation: String(localized: "agentPermissions.title.automation", defaultValue: "Allow controlling another app?", bundle: .localizedModule)
        case .camera: String(localized: "agentPermissions.title.camera", defaultValue: "Allow the camera?", bundle: .localizedModule)
        case .microphone: String(localized: "agentPermissions.title.microphone", defaultValue: "Allow the microphone?", bundle: .localizedModule)
        case .computerUse: String(localized: "agentPermissions.title.computer_use", defaultValue: "Allow computer use?", bundle: .localizedModule)
        case .bluetooth: String(localized: "agentPermissions.title.bluetooth", defaultValue: "Allow Bluetooth?", bundle: .localizedModule)
        case .desktopFolder:
            String(localized: "agentPermissions.title.desktop_folder", defaultValue: "Allow access to your Desktop folder?", bundle: .localizedModule)
        case .documentsFolder:
            String(localized: "agentPermissions.title.documents_folder", defaultValue: "Allow access to your Documents folder?", bundle: .localizedModule)
        case .downloadsFolder:
            String(localized: "agentPermissions.title.downloads_folder", defaultValue: "Allow access to your Downloads folder?", bundle: .localizedModule)
        case .removableVolumes:
            String(localized: "agentPermissions.title.removable_volumes", defaultValue: "Allow access to external drives?", bundle: .localizedModule)
        case .networkVolumes:
            String(localized: "agentPermissions.title.network_volumes", defaultValue: "Allow access to network drives?", bundle: .localizedModule)
        case .iCloudDrive:
            String(localized: "agentPermissions.title.icloud_drive", defaultValue: "Allow access to iCloud Drive?", bundle: .localizedModule)
        }
    }

    func summary(_ kind: PermissionKind) -> String {
        switch kind {
        case .fullDiskAccess:
            String(localized: "agentPermissions.summary.full_disk_access",
                   defaultValue: "Lets cmux read files macOS protects, like Mail, Messages and other apps’ data.", bundle: .localizedModule)
        case .accessibility:
            String(localized: "agentPermissions.summary.accessibility", defaultValue: "Lets agents click, type and scroll in other apps.",
                   bundle: .localizedModule)
        case .screenRecording:
            String(localized: "agentPermissions.summary.screen_recording", defaultValue: "Lets agents see the windows they work in.",
                   bundle: .localizedModule)
        case .automation:
            String(localized: "agentPermissions.summary.automation", defaultValue: "Lets agents send commands to one other app.", bundle: .localizedModule)
        case .camera: String(localized: "agentPermissions.summary.camera", defaultValue: "Lets cmux use the camera.", bundle: .localizedModule)
        case .microphone: String(localized: "agentPermissions.summary.microphone", defaultValue: "Lets cmux use the microphone.", bundle: .localizedModule)
        case .computerUse:
            String(localized: "agentPermissions.summary.computer_use",
                   defaultValue: "Lets agents see and use your apps. macOS needs two permissions for it.", bundle: .localizedModule)
        case .bluetooth:
            String(localized: "agentPermissions.summary.bluetooth",
                   defaultValue: "Lets agents control an iPhone over Bluetooth, as a pointer and keyboard.", bundle: .localizedModule)
        case .desktopFolder, .documentsFolder, .downloadsFolder, .iCloudDrive:
            String(localized: "agentPermissions.summary.folder",
                   defaultValue: "Your iPhone can browse, preview and upload to this folder only after cmux may access it.",
                   bundle: .localizedModule)
        case .removableVolumes, .networkVolumes:
            String(localized: "agentPermissions.summary.volumes",
                   defaultValue: "Your iPhone can browse, preview and upload to these drives only after cmux may access them.",
                   bundle: .localizedModule)
        }
    }

    // MARK: Checklist (Settings > Mobile)

    /// A Files & Folders row's name, as System Settings lists it.
    func rowTitle(_ kind: PermissionKind) -> String {
        switch kind {
        case .desktopFolder: String(localized: "agentPermissions.row.desktop_folder", defaultValue: "Desktop Folder", bundle: .localizedModule)
        case .documentsFolder: String(localized: "agentPermissions.row.documents_folder", defaultValue: "Documents Folder", bundle: .localizedModule)
        case .downloadsFolder: String(localized: "agentPermissions.row.downloads_folder", defaultValue: "Downloads Folder", bundle: .localizedModule)
        case .removableVolumes: String(localized: "agentPermissions.row.removable_volumes", defaultValue: "Removable Volumes", bundle: .localizedModule)
        case .networkVolumes: String(localized: "agentPermissions.row.network_volumes", defaultValue: "Network Volumes", bundle: .localizedModule)
        case .iCloudDrive: String(localized: "agentPermissions.row.icloud_drive", defaultValue: "iCloud Drive", bundle: .localizedModule)
        case .fullDiskAccess, .accessibility, .screenRecording, .automation, .camera, .microphone, .computerUse, .bluetooth: title(kind)
        }
    }

    var checklistTitle: String {
        String(localized: "agentPermissions.checklist.title", defaultValue: "Allow Everything Your iPhone Needs", bundle: .localizedModule)
    }
    var checklistHelp: String {
        String(localized: "agentPermissions.checklist.help",
               defaultValue: "macOS asks on this Mac the first time. Allow these now so your iPhone never waits on a prompt here.",
               bundle: .localizedModule)
    }
    var statusAllowed: String { String(localized: "agentPermissions.status.allowed", defaultValue: "Allowed", bundle: .localizedModule) }
    var statusDenied: String { String(localized: "agentPermissions.status.denied", defaultValue: "Not Allowed", bundle: .localizedModule) }
    var statusNotAsked: String { String(localized: "agentPermissions.status.notAsked", defaultValue: "Not Asked Yet", bundle: .localizedModule) }
    var statusUnknown: String {
        String(localized: "agentPermissions.status.unknown", defaultValue: "Check in System Settings", bundle: .localizedModule)
    }
    var allow: String { String(localized: "agentPermissions.action.allow", defaultValue: "Allow", bundle: .localizedModule) }
    var openSettings: String {
        String(localized: "agentPermissions.action.openSettings", defaultValue: "Open System Settings", bundle: .localizedModule)
    }

    func agentLine(_ requester: PermissionRequester) -> String {
        guard let workspace = requester.workspaceName, !workspace.isEmpty else { return requester.agentName }
        return String(format: String(localized: "agentPermissions.agentInWorkspace", defaultValue: "%1$@ in %2$@", bundle: .localizedModule),
                      requester.agentName, workspace)
    }

    var claimed: String { String(localized: "agentPermissions.claimed", defaultValue: "name given by the agent", bundle: .localizedModule) }
    var why: String { String(localized: "agentPermissions.why", defaultValue: "Why", bundle: .localizedModule) }
    var youAsked: String { String(localized: "agentPermissions.youAsked", defaultValue: "You asked", bundle: .localizedModule) }
    var noPrompt: String { String(localized: "agentPermissions.noPrompt", defaultValue: "No request from you is linked.", bundle: .localizedModule) }
    var unclear: String {
        String(localized: "agentPermissions.unclear",
               defaultValue: "This reason does not clearly match what you asked. Deny if you did not expect this.", bundle: .localizedModule)
    }
    var deny: String { String(localized: "agentPermissions.deny", defaultValue: "Deny", bundle: .localizedModule) }
    var proceed: String { String(localized: "agentPermissions.continue", defaultValue: "Continue", bundle: .localizedModule) }
    var close: String { String(localized: "agentPermissions.done", defaultValue: "Close", bundle: .localizedModule) }
    var granted: String { String(localized: "agentPermissions.granted", defaultValue: "Granted", bundle: .localizedModule) }
    var promptGuide: String {
        String(localized: "agentPermissions.guide.prompt", defaultValue: "Answer the macOS prompt to finish.", bundle: .localizedModule)
    }

    func dragGuide(_ appName: String) -> String {
        String(format: String(localized: "agentPermissions.guide.drag",
                              defaultValue: "Drag %@ into the list in System Settings, then turn it on.", bundle: .localizedModule), appName)
    }

    func more(_ count: Int) -> String {
        String(format: String(localized: "agentPermissions.more", defaultValue: "%d more waiting", bundle: .localizedModule), count)
    }
}
