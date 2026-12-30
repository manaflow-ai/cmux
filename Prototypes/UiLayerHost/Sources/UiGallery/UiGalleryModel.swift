import AppKit
import Foundation
import Observation
import QuartzCore
import UiShellShootKit

// The gallery window's state: the catalog, the selected state, the window size preset and the look. The selection,
// size and look are kept in UserDefaults, so a rebuild-and-relaunch (gallery.sh --watch) comes back on the same
// state at the same size: an edit shows where you were looking.

/// A size the scene windows are set to; `natural` keeps the scene's own size.
struct UiGallerySize: Hashable, Identifiable, Sendable {
    var width: Int
    var height: Int
    var label: String

    var id: String { width == 0 ? "natural" : "\(width)x\(height)" }

    static let natural = UiGallerySize(width: 0, height: 0, label: "Natural")
    /// The sizes launch.sh --sizes all uses, with the 14" and 16" MacBook Pro defaults.
    static let presets: [UiGallerySize] = [
        natural,
        UiGallerySize(width: 1728, height: 1117, label: "16\" MacBook Pro"),
        UiGallerySize(width: 1512, height: 982, label: "14\" MacBook Pro"),
        UiGallerySize(width: 1280, height: 800, label: "13\" MacBook Air"),
        UiGallerySize(width: 1120, height: 720, label: "Medium"),
        UiGallerySize(width: 760, height: 560, label: "Small"),
        UiGallerySize(width: 520, height: 420, label: "Tiny"),
    ]

    /// `natural` or `WxH` (any size, not only a preset).
    static func parse(_ text: String) -> UiGallerySize? {
        if text == "natural" { return natural }
        let parts = text.lowercased().split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
        return presets.first { $0.width == parts[0] && $0.height == parts[1] }
            ?? UiGallerySize(width: parts[0], height: parts[1], label: "\(parts[0])×\(parts[1])")
    }
}

enum UiGalleryLook: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    var id: String { rawValue }
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor
@Observable
final class UiGalleryModel {
    /// One sidebar section per host.
    struct Section: Identifiable {
        var name: String
        var product: String
        var entries: [UiGalleryEntry]
        var id: String { name }
    }

    private(set) var sections: [Section] = []
    var selection: String? { didSet { if selection != oldValue { save(); openSelection() } } }
    var size: UiGallerySize = .natural { didSet { if size != oldValue { save(); applySize() } } }
    var look: UiGalleryLook = .system { didSet { if look != oldValue { save(); openSelection() } } }
    private(set) var openMs: Double?
    private(set) var status: String = ""
    private(set) var openedTitles: [String] = []

    @ObservationIgnored private let themes: URL
    @ObservationIgnored private var groupsByScene: [String: UiGalleryGroup] = [:]
    @ObservationIgnored private var activeScene: (name: String, look: UiGalleryLook, scene: UiShellScene)?
    @ObservationIgnored private var opened: [NSWindow] = []
    /// The windows the selected state opened, for --tour.
    var openedWindows: [NSWindow] { opened }
    @ObservationIgnored weak var galleryWindow: NSWindow?
    @ObservationIgnored private let defaults = UserDefaults.standard

    init(themes: URL, select: String?, size: UiGallerySize?, look: UiGalleryLook?) {
        self.themes = themes
        for group in UiGalleryCatalog.groups() {
            var entries: [UiGalleryEntry] = []
            for scene in group.make(themes) {
                groupsByScene[scene.name] = group
                entries.append(UiGalleryEntry(group: group.name, product: group.product, scene: scene.name,
                                              module: scene.module, variant: nil))
                for variant in scene.variants {
                    entries.append(UiGalleryEntry(group: group.name, product: group.product, scene: scene.name,
                                                  module: scene.module, variant: variant))
                }
            }
            if !entries.isEmpty { sections.append(Section(name: group.name, product: group.product, entries: entries)) }
        }
        // Launch flags win over what the last run kept.
        self.size = size ?? defaults.string(forKey: Keys.size).flatMap(UiGallerySize.parse) ?? .natural
        self.look = look ?? defaults.string(forKey: Keys.look).flatMap(UiGalleryLook.init(rawValue:)) ?? .system
        let wanted = select ?? defaults.string(forKey: Keys.selection)
        self.selection = wanted.flatMap { id in entry(id) != nil ? id : nil } ?? sections.first?.entries.first?.id
    }

    private enum Keys {
        static let selection = "UiGallery.selection", size = "UiGallery.size", look = "UiGallery.look"
    }

    var selected: UiGalleryEntry? { selection.flatMap(entry) }
    var stateCount: Int { sections.reduce(0) { $0 + $1.entries.count } }

    func entry(_ id: String) -> UiGalleryEntry? {
        sections.lazy.flatMap(\.entries).first { $0.id == id }
    }

    private func save() {
        defaults.set(selection, forKey: Keys.selection)
        defaults.set(size.id, forKey: Keys.size)
        defaults.set(look.rawValue, forKey: Keys.look)
    }

    /// Closes and detaches the currently opened scene windows so prior scenes do not stay resident.
    func closeOpened() {
        let windows = opened
        opened = []
        openedTitles = []
        activeScene = nil
        for window in windows {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        if !windows.isEmpty { CATransaction.flush() }
    }

    /// Hides or closes the last state's windows and opens the selected one beside the gallery window.
    func openSelection() {
        guard let entry = selected else {
            closeOpened()
            return
        }
        let scene: UiShellScene
        if let active = activeScene, active.name == entry.scene, active.look == look {
            opened.forEach { $0.orderOut(nil) }
            opened = []
            openedTitles = []
            scene = active.scene
        } else {
            closeOpened()
            guard let made = groupsByScene[entry.scene]?.make(themes).first(where: { $0.name == entry.scene }) else { return }
            activeScene = (entry.scene, look, made)
            scene = made
        }
        NSApp.appearance = look.appearance
        let start = ContinuousClock.now
        var windows: [NSWindow]
        if let variant = entry.variant, let openVariant = scene.openVariant {
            windows = UiGalleryCatalog.windows { openVariant(variant) }
        } else {
            windows = UiGalleryCatalog.windows(openedBy: scene.open)
        }
        // A state named by a segment of its window (a playground's page bar): pick it as a click would.
        if let variant = entry.variant, scene.openVariant == nil, !UiShellVariants.select(variant, in: windows) {
            status = "no segment \(variant) in \(entry.scene)"
        } else {
            status = windows.isEmpty ? "\(entry.scene) opened no window" : ""
        }
        if scene.openVariant == nil, scene.variants.isEmpty { learnSegments(of: entry.scene, in: windows) }
        for window in windows {
            window.appearance = look.appearance
        }
        let elapsed = ContinuousClock.now - start
        openMs = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
        opened = windows
        openedTitles = windows.map { $0.title.isEmpty ? "untitled window" : $0.title }
        applySize()
    }

    /// A scene whose states are its window's segments lists them once it has opened.
    private func learnSegments(of scene: String, in windows: [NSWindow]) {
        let slugs = UiShellVariants.segmentSlugs(in: windows)
        guard !slugs.isEmpty,
              let index = sections.firstIndex(where: { $0.entries.contains { $0.scene == scene } }),
              !sections[index].entries.contains(where: { $0.scene == scene && $0.variant != nil }),
              let at = sections[index].entries.firstIndex(where: { $0.scene == scene }) else { return }
        let base = sections[index].entries[at]
        let rows = slugs.map { slug -> UiGalleryEntry in
            var row = base
            row.variant = slug
            return row
        }
        sections[index].entries.insert(contentsOf: rows, at: at + 1)
    }

    /// Sizes the opened windows to the preset and lines them up to the right of the gallery window.
    func applySize() {
        var x = (galleryWindow?.frame.maxX ?? 80) + 16
        let top = galleryWindow?.frame.maxY ?? (NSScreen.main?.visibleFrame.maxY ?? 900) - 40
        for window in opened {
            if size != .natural {
                window.setContentSize(NSSize(width: size.width, height: size.height))
            }
            window.setFrameTopLeftPoint(NSPoint(x: x, y: top))
            window.orderFront(nil)
            x += 24
        }
    }

    /// The opened windows into PNGs under ~/Library/Caches/cmux-ui-gallery, shown in Finder.
    func shootSelection() {
        guard let entry = selected else { return }
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "cmux-ui-gallery")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [URL] = []
        for (index, window) in opened.enumerated() {
            let name = entry.id.replacingOccurrences(of: "/", with: "-")
                + (opened.count > 1 ? "-\(index + 1)" : "") + "-\(look.rawValue).png"
            let file = folder.appending(path: name)
            do {
                try UiShellShooter.snapshot(window, to: file)
                files.append(file)
            } catch {
                status = "\(name): \(error)"
            }
        }
        if !files.isEmpty {
            status = "saved \(files.count) PNG\(files.count == 1 ? "" : "s") to \(folder.path)"
            NSWorkspace.shared.activateFileViewerSelecting(files)
        }
    }

    /// The command that opens this state from a shell (copied to the pasteboard).
    func copyCommand() {
        guard let entry = selected else { return }
        var command = "Prototypes/UiLayerHost/gallery.sh --select \(entry.id)"
        if size != .natural { command += " --size \(size.id)" }
        if look != .system { command += " --appearance \(look.rawValue)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        status = "copied: \(command)"
    }
}
