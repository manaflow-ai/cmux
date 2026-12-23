public import Foundation

/// A macOS grant an agent can ask the person for through cmux
/// (plans/cmux-next/agent-permissions-DESIGN.md section 2).
///
/// The raw value is the wire name the socket, the CLI and MCP use.
public nonisolated enum PermissionKind: String, Sendable, CaseIterable, Codable {
    /// Read files macOS protects (Mail, Messages, Safari, other apps' data).
    case fullDiskAccess = "full_disk_access"
    /// Click and type in other apps (held by the cmux Computer Use helper).
    case accessibility
    /// See other apps' windows (held by the cmux Computer Use helper).
    case screenRecording = "screen_recording"
    /// Send Apple Events to one other app (`target` names its bundle id).
    case automation
    /// Use the camera.
    case camera
    /// Use the microphone.
    case microphone
    /// Computer use: Accessibility and Screen Recording on the helper, one after the other.
    case computerUse = "computer_use"
    /// Use Bluetooth (held by the cmux Computer Use helper): iPhone Use's bluetooth driver presents
    /// a pointer and keyboard to a real iPhone (plans/cmux-next/iphone-use.md). macOS asks once, the
    /// first time the helper uses Bluetooth; there is no list to drag into.
    case bluetooth
    /// Files & Folders: the Desktop folder.
    case desktopFolder = "desktop_folder"
    /// Files & Folders: the Documents folder.
    case documentsFolder = "documents_folder"
    /// Files & Folders: the Downloads folder.
    case downloadsFolder = "downloads_folder"
    /// Files & Folders: external drives (USB disks, SD cards).
    case removableVolumes = "removable_volumes"
    /// Files & Folders: file servers this Mac mounted.
    case networkVolumes = "network_volumes"
    /// Files & Folders: iCloud Drive.
    case iCloudDrive = "icloud_drive"

    /// The Files & Folders grants an iPhone needs to browse, preview and upload to this Mac's
    /// folders (its folder browser runs in the app's child, so the app's own grants count), in
    /// the order Settings > Mobile lists them. iCloud Drive is not listed: macOS grants File
    /// Provider storage per provider, and hostd opens it for a phone only with Full Disk Access.
    public static let phoneAccess: [PermissionKind] = [
        .desktopFolder, .documentsFolder, .downloadsFolder, .removableVolumes, .networkVolumes,
    ]

    /// Whether this is a Files & Folders grant (macOS asks once when cmux first opens the folder).
    public var isFolder: Bool { tccService != nil }

    /// The TCC service macOS keeps this Files & Folders grant under; nil for other kinds.
    public var tccService: String? {
        switch self {
        case .desktopFolder: "kTCCServiceSystemPolicyDesktopFolder"
        case .documentsFolder: "kTCCServiceSystemPolicyDocumentsFolder"
        case .downloadsFolder: "kTCCServiceSystemPolicyDownloadsFolder"
        case .removableVolumes: "kTCCServiceSystemPolicyRemovableVolumes"
        case .networkVolumes: "kTCCServiceSystemPolicyNetworkVolumes"
        case .iCloudDrive: "kTCCServiceFileProviderDomain"
        case .fullDiskAccess, .accessibility, .screenRecording, .automation, .camera, .microphone, .computerUse, .bluetooth: nil
        }
    }

    /// The grants this kind needs, in the order the guide asks for them.
    public var grants: [PermissionKind] {
        self == .computerUse ? [.accessibility, .screenRecording] : [self]
    }

    /// Whether the guide shows the app tile to drag into the list. Camera,
    /// microphone and automation have no list to drag into: macOS asks once
    /// after Continue.
    public var usesDragHelper: Bool {
        switch self {
        case .fullDiskAccess, .accessibility, .screenRecording, .computerUse: true
        case .automation, .camera, .microphone, .bluetooth: false
        case .desktopFolder, .documentsFolder, .downloadsFolder, .removableVolumes, .networkVolumes, .iCloudDrive: false
        }
    }

    /// Whether the grant belongs to the cmux Computer Use helper, not to cmux.
    public var heldByComputerUseHelper: Bool {
        switch self {
        case .accessibility, .screenRecording, .computerUse, .bluetooth: true
        case .fullDiskAccess, .automation, .camera, .microphone: false
        case .desktopFolder, .documentsFolder, .downloadsFolder, .removableVolumes, .networkVolumes, .iCloudDrive: false
        }
    }

    /// The Privacy & Security anchor of the list in System Settings (the
    /// first grant's list for computer use).
    public var settingsAnchor: String {
        switch self {
        case .fullDiskAccess: "Privacy_AllFiles"
        case .accessibility, .computerUse: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        case .automation: "Privacy_Automation"
        case .camera: "Privacy_Camera"
        case .microphone: "Privacy_Microphone"
        case .bluetooth: "Privacy_Bluetooth"
        case .desktopFolder, .documentsFolder, .downloadsFolder, .removableVolumes, .networkVolumes, .iCloudDrive:
            "Privacy_FilesAndFolders"
        }
    }

    /// The System Settings URL that opens the list.
    public var settingsURL: URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settingsAnchor)")
    }

    /// Words a person uses when they ask for work that needs this grant
    /// (stems, lowercase). ``PermissionReasonCheck`` reads them.
    var vocabulary: Set<String> {
        switch self {
        case .fullDiskAccess:
            ["file", "folder", "disk", "mail", "email", "messag", "imessag", "safari", "librar", "import", "backup",
             "databas", "note", "photo", "calendar", "contact", "histor", "bookmark", "document", "download"]
        case .accessibility, .computerUse:
            ["click", "type", "app", "control", "press", "button", "menu", "window", "fill", "form", "drive",
             "automat", "export", "screen", "drag"]
        case .screenRecording:
            ["screen", "screenshot", "see", "look", "window", "record", "captur", "watch", "show", "video", "share"]
        case .automation:
            ["script", "applescript", "automat", "control", "app", "music", "finder", "mail", "safari", "note", "remind", "calendar"]
        case .camera:
            ["camera", "photo", "video", "pictur", "selfi", "scan", "qr", "call", "meet"]
        case .microphone:
            ["microphon", "mic", "voic", "speak", "talk", "dictat", "record", "audio", "call", "transcrib", "listen"]
        case .bluetooth:
            ["bluetooth", "iphon", "phone", "pair", "keyboard", "mous", "pointer", "tap", "devic", "control", "driv"]
        case .desktopFolder:
            ["file", "folder", "desktop", "phon", "iphon", "upload", "preview", "brows", "open"]
        case .documentsFolder:
            ["file", "folder", "document", "phon", "iphon", "upload", "preview", "brows", "open"]
        case .downloadsFolder:
            ["file", "folder", "download", "phon", "iphon", "upload", "preview", "brows", "open"]
        case .removableVolumes:
            ["file", "folder", "driv", "disk", "usb", "card", "volum", "external", "phon", "iphon", "upload", "brows"]
        case .networkVolumes:
            ["file", "folder", "server", "shar", "network", "nas", "volum", "smb", "phon", "iphon", "upload", "brows"]
        case .iCloudDrive:
            ["file", "folder", "icloud", "cloud", "driv", "phon", "iphon", "upload", "preview", "brows", "open"]
        }
    }
}
