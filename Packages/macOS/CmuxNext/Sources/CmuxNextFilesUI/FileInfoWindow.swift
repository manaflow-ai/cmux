import AppKit
import CmuxNextDesign
import CmuxNextFiles

/// A Get Info window (Cmd+I) for one item, as Finder opens one per item:
/// icon and name, Kind, Size (folders add up in the background), Where,
/// dates, owner and permissions, and the Locked and Hide extension boxes.
@MainActor
final class FileInfoWindow: NSObject, NSWindowDelegate {
    let panel: NSPanel
    private let url: URL
    private let reader: FileInfoReader
    private let grid = NSGridView()
    private let locked = NSButton(checkboxWithTitle: FilesStrings.infoLocked, target: nil, action: nil)
    private let hideExtension = NSButton(checkboxWithTitle: FilesStrings.infoHideExtension, target: nil, action: nil)
    private struct AppliedInfoKey: Equatable {
        let info: FileInfo
        let fontScale: CGFloat
    }

    private var loading: Task<Void, Never>?
    private var onClose: (() -> Void)?
    private var appliedInfoKey: AppliedInfoKey?
    private var appliedFolderSize: FolderSize?
    private var sizeValueField: NSTextField?
    var gridRebuildCount = 0
    var sizeUpdateCount = 0
    var infoGrid: NSGridView { grid }
    private static let dates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .short
        return formatter
    }()

    /// Makes the window for `url`; `onClose` runs when it closes.
    init(url: URL, icon: NSImage, reader: FileInfoReader = FileInfoReader(), onClose: @escaping () -> Void) {
        self.url = url
        self.reader = reader
        self.onClose = onClose
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 380),
                        styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: true)
        super.init()
        panel.title = FilesStrings.infoTitle(url.lastPathComponent)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        let image = NSImageView(image: icon)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.widthAnchor.constraint(equalToConstant: 48).isActive = true
        image.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let name = NSTextField(wrappingLabelWithString: url.lastPathComponent)
        name.font = Typography.system(size: TypeScale.body, weight: .semibold)
        let header = NSStackView(views: [image, name])
        header.spacing = Metrics.space2
        grid.rowSpacing = 4
        grid.columnSpacing = Metrics.space2
        locked.target = self
        locked.action = #selector(lockedChanged)
        hideExtension.target = self
        hideExtension.action = #selector(hideExtensionChanged)
        let stack = NSStackView(views: [header, grid, locked, hideExtension])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.space2
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        panel.contentView = stack
        load()
    }

    /// Shows the window near the others (cascaded).
    func show() {
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    private func load() {
        loading = Task { [weak self, url, reader] in
            guard let info = try? await reader.info(for: url) else { return }
            self?.fill(info, folderSize: nil)
            guard info.fileKind == .folder || info.fileKind == .package else { return }
            let size = await reader.folderSize(of: url)
            guard !Task.isCancelled else { return }
            self?.fill(info, folderSize: size)
        }
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private static func sizeText(for info: FileInfo, folderSize: FolderSize?) -> String {
        let bytes = Self.byteFormatter
        if let size = info.size {
            return FilesStrings.infoBytes(bytes.string(fromByteCount: size), size)
        } else if let folderSize {
            return FilesStrings.infoFolderSize(bytes.string(fromByteCount: folderSize.bytes), folderSize.items)
        } else {
            return FilesStrings.infoCalculating
        }
    }

    func fill(_ info: FileInfo, folderSize: FolderSize?) {
        let key = AppliedInfoKey(info: info, fontScale: Typography.userScale)
        if appliedInfoKey == key, let sizeValueField {
            if appliedFolderSize == folderSize { return }
            appliedFolderSize = folderSize
            let nextSize = Self.sizeText(for: info, folderSize: folderSize)
            if sizeValueField.stringValue != nextSize {
                sizeValueField.stringValue = nextSize
                sizeUpdateCount += 1
            }
            return
        }
        appliedInfoKey = key
        appliedFolderSize = folderSize
        sizeValueField = nil
        gridRebuildCount += 1
        while grid.numberOfRows > 0 { grid.removeRow(at: 0) }
        let sizeText = Self.sizeText(for: info, folderSize: folderSize)
        var rows: [(String, String)] = [
            (FilesStrings.infoKind, info.kind),
            (FilesStrings.infoSize, sizeText),
            (FilesStrings.infoWhere, info.folder.path),
        ]
        if let created = info.created { rows.append((FilesStrings.infoCreated, Self.dates.string(from: created))) }
        if let modified = info.modified { rows.append((FilesStrings.infoModified, Self.dates.string(from: modified))) }
        if let opened = info.lastOpened { rows.append((FilesStrings.infoOpened, Self.dates.string(from: opened))) }
        if let owner = info.owner { rows.append((FilesStrings.infoOwner, owner)) }
        rows.append((FilesStrings.infoPermissions, Self.permissionText(info.permissions)))
        let labelFont = Typography.system(size: TypeScale.caption, weight: .semibold)
        let valueFont = Typography.system(size: TypeScale.caption)
        for (title, value) in rows {
            let label = NSTextField(labelWithString: title)
            label.font = labelFont
            label.alignment = .right
            let text = NSTextField(wrappingLabelWithString: value)
            text.font = valueFont
            text.isSelectable = true
            text.focusRingType = .none
            text.preferredMaxLayoutWidth = 200
            if title == FilesStrings.infoSize { sizeValueField = text }
            grid.addRow(with: [label, text])
        }
        let lockedState: NSControl.StateValue = info.isLocked ? .on : .off
        if locked.state != lockedState { locked.state = lockedState }
        let hideState: NSControl.StateValue = info.isExtensionHidden ? .on : .off
        if hideExtension.state != hideState { hideExtension.state = hideState }
        let hideEnabled = !info.url.pathExtension.isEmpty
        if hideExtension.isEnabled != hideEnabled { hideExtension.isEnabled = hideEnabled }
    }

    /// `rwxr-xr-x` style text plus the octal mode.
    static func permissionText(_ mode: Int) -> String {
        var text = String()
        text.reserveCapacity(16)
        for bit in 0..<9 {
            if mode & (1 << (8 - bit)) != 0 {
                switch bit % 3 {
                case 0: text.append("r")
                case 1: text.append("w")
                default: text.append("x")
                }
            } else {
                text.append("-")
            }
        }
        text.append(" (")
        text.append(String(mode & 0o7777, radix: 8))
        text.append(")")
        return text
    }

    @objc private func lockedChanged() {
        let on = locked.state == .on
        Task { [reader, url] in try? await reader.setLocked(on, for: url) }
    }

    @objc private func hideExtensionChanged() {
        let on = hideExtension.state == .on
        Task { [reader, url] in try? await reader.setExtensionHidden(on, for: url) }
    }

    func windowWillClose(_ notification: Notification) {
        loading?.cancel()
        onClose?()
        onClose = nil
    }
}
