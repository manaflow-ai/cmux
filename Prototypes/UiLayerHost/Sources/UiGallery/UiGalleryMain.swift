import AppKit
import Foundation
import SwiftUI
import UiShellShootKit

// cmux NEXT's UI, just the UI (Leo, 2026-12-08: "swift playgrounds that are literaly just our app, but the ui. just
// the ui ... instead of needing every single bit of fanfare"). One Debug executable that links every UI shell host's
// scenes: the real modules' views over fixed models, with no daemon, acpmux, Ghostty, Chromium, network, signing or
// web bundle. A save rebuilds the changed module and relinks this one binary (gallery.sh --watch swaps it in, back on
// the same state).
//
//   cmux-ui-gallery [--select SCENE[/VARIANT]] [--size WxH|natural] [--appearance system|light|dark]
//   cmux-ui-gallery --list                                  # every state's ID as JSON
//   cmux-ui-gallery --tour DIR [--seconds 1.5] [--appearance dark]     # walk every state, write tour.mp4 + frames
//   cmux-ui-gallery --shoot DIR [--appearance light,dark] [--scene a,b]   # every state into PNGs + gallery.json

@main
@MainActor
struct UiGalleryMain {
    static func main() {
        let arguments = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        let themes = value("--themes").map { URL(fileURLWithPath: $0) } ?? UiShellShooter.repoThemes
        let app = NSApplication.shared

        if arguments.contains("--list") || value("--shoot") != nil {
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
            if arguments.contains("--list") {
                list(themes: themes)
            }
            shoot(output: URL(fileURLWithPath: value("--shoot")!), arguments: arguments, value: value, themes: themes)
        }

        var size: UiGallerySize?
        if let text = value("--size") {
            guard let parsed = UiGallerySize.parse(text) else { fail("--size takes WxH or natural, not \(text)") }
            size = parsed
        }
        var look: UiGalleryLook?
        if let text = value("--appearance") {
            guard let parsed = UiGalleryLook(rawValue: text) else { fail("--appearance takes system, light or dark") }
            look = parsed
        }

        app.setActivationPolicy(.regular)
        app.mainMenu = menu()
        let model = UiGalleryModel(themes: themes, select: value("--select"), size: size, look: look)
        if let wanted = value("--select"), model.entry(wanted) == nil {
            FileHandle.standardError.write(Data("ui-gallery: no state \(wanted); `cmux-ui-gallery --list` has them\n".utf8))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "cmux UI Gallery"
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("UiGallery.window")
        if window.frame.origin == .zero, let screen = NSScreen.main?.visibleFrame {
            window.setFrameTopLeftPoint(NSPoint(x: screen.minX + 24, y: screen.maxY - 24))
        }
        window.contentView = NSHostingView(rootView: UiGalleryView(model: model))
        model.galleryWindow = window
        window.makeKeyAndOrderFront(nil)
        app.activate()
        model.openSelection()
        window.makeKey()
        if let dir = value("--tour") {
            let seconds = value("--seconds").flatMap(Double.init) ?? 1.5
            do {
                let count = try UiGalleryTour.run(model: model, window: window, output: URL(fileURLWithPath: dir), seconds: seconds)
                print("ui-gallery: tour of \(count) states in \(dir)/tour.mp4")
                exit(count == 0 ? 2 : 0)
            } catch {
                FileHandle.standardError.write(Data("ui-gallery: tour failed: \(error)\n".utf8))
                exit(1)
            }
        }
        print("ui-gallery: ready \(model.stateCount) states, showing \(model.selection ?? "nothing")")
        app.run()
    }

    private static func list(themes: URL) -> Never {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // One row a scene, `{id, variants, ...}`: the shape ui-goto's routes test reads, so the shared names
        // (`SCENE[/VARIANT]`) cannot drift between the gallery and `cmux ui goto`.
        struct Row: Encodable { var id: String; var variants: [String]; var group: String; var product: String; var module: String }
        var rows: [Row] = []
        for entry in UiGalleryCatalog.entries(themes: themes) {
            if let index = rows.firstIndex(where: { $0.id == entry.scene }) {
                if let variant = entry.variant { rows[index].variants.append(variant) }
            } else {
                rows.append(Row(id: entry.scene, variants: entry.variant.map { [$0] } ?? [], group: entry.group,
                                product: entry.product, module: entry.module))
            }
        }
        do {
            let json = try encoder.encode(rows)
            FileHandle.standardOutput.write(json + Data("\n".utf8))
            exit(0)
        } catch {
            fail("\(error)")
        }
    }

    private static func shoot(output: URL, arguments: [String], value: (String) -> String?, themes: URL) -> Never {
        var looks: [UiShellAppearance] = []
        for name in (value("--appearance") ?? "").split(separator: ",") {
            guard let look = UiShellAppearance(rawValue: name.trimmingCharacters(in: .whitespaces).lowercased()) else {
                fail("--appearance takes light, dark or light,dark")
            }
            looks.append(look)
        }
        let only = (value("--scene") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        do {
            let receipt = try UiGalleryShoot.run(output: output, appearances: looks, only: only, themes: themes)
            let drawn = receipt.shots.filter { $0.error == nil }.count
            print("ui-gallery: \(drawn) of \(receipt.shots.count) shots in \(Int(receipt.totalMs)) ms -> \(output.path)")
            // A state that failed to draw is named above and in gallery.json; none drawing at all is a broken build.
            exit(drawn == 0 ? 2 : (drawn == receipt.shots.count ? 0 : 1))
        } catch {
            fail("\(error)")
        }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("ui-gallery: \(message)\n".utf8))
        exit(64)
    }

    private static func menu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit cmux UI Gallery", action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        NSApp.windowsMenu = window
        return main
    }
}
