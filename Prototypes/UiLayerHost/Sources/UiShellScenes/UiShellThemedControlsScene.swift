import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import Foundation

/// The native and themed popup side by side in the same three themes as AAThemedControlsGalleryTests.
@MainActor
final class UiShellThemedControlsWindow {
    private var window: NSWindow?
    private var scopes: [ThemeScope] = []

    func show(themes: URL) {
        let rows: [(name: String, appearance: NSAppearance.Name)] = [
            ("Soft Blue", .darkAqua),
            ("Soft Blue Light", .aqua),
            ("Dracula", .darkAqua),
        ]
        let defaultThemes = UiShellShoot.repoThemes
        let bundledThemes = defaultThemes.deletingLastPathComponent().appending(path: "ghostty/themes")
        let folders = [themes, defaultThemes, bundledThemes]
        let cellSize = NSSize(width: 260, height: 64)
        let margin: CGFloat = 16
        let frame = NSRect(x: 0, y: 0, width: 2 * cellSize.width + 3 * margin,
                           height: CGFloat(rows.count) * (cellSize.height + margin) + margin)
        let root = NSView(frame: frame)
        var rowScopes: [ThemeScope] = []
        for (index, row) in rows.enumerated() {
            guard let colors = folders.lazy.compactMap({ folder -> ThemeFileColors? in
                guard let contents = try? String(contentsOf: folder.appending(path: row.name), encoding: .utf8)
                else { return nil }
                return ThemeFileColors(name: row.name, themeFile: contents)
            }).first else {
                FileHandle.standardError.write(Data("themed-controls: could not load \(row.name)\n".utf8))
                return
            }

            var input = ThemeInput(background: colors.background, foreground: colors.foreground,
                                   palette: colors.palette.compactMap { $0 },
                                   selectionBackground: colors.selectionBackground,
                                   selectionForeground: colors.selectionForeground)
            input.accentColor = colors.accent
            let scope = ThemeScope(level: .room)
            scope.setOverride(ThemeSpec(row.name), input: input, animated: false)
            rowScopes.append(scope)

            let y = frame.height - CGFloat(index + 1) * (cellSize.height + margin)
            for column in 0..<2 {
                let x = margin + CGFloat(column) * (cellSize.width + margin)
                let cell = NSView(frame: NSRect(origin: NSPoint(x: x, y: y), size: cellSize))
                root.addSubview(cell)
                cell.wantsLayer = true
                scope.root(cell)
                cell.appearance = NSAppearance(named: row.appearance)
                cell.layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1) }.cgColor

                let popup: NSPopUpButton = column == 0
                    ? NSPopUpButton(frame: .zero, pullsDown: false) // themed-control-allow: the before image
                    : ThemedPopUpButton(frame: .zero, pullsDown: false)
                popup.addItems(withTitles: ["Find and Replace", "Add Text", "Format"])
                popup.sizeToFit()
                popup.setFrameOrigin(NSPoint(x: margin, y: cellSize.height - margin - popup.frame.height))
                cell.addSubview(popup)
            }
        }

        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Themed Controls"
        window.isReleasedWhenClosed = false
        window.contentView = root
        window.center()
        scopes = rowScopes
        self.window = window
        window.orderFrontRegardless()
    }
}
