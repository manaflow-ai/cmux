#if canImport(UIKit)
import CmuxMobileShare
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileShareUI

/// The composer's attach menu (Aziz, 2026-12-21: add attachments in the composer on top of the
/// shared ones), and the sheet's filled buttons, whose words read on any accent (Aziz, 2026-12-21:
/// white words on the white dark-mode accent in the no-Mac, signed-out and handed-off states).
@MainActor @Suite(.serialized) struct ShareAttachTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("share-attach-\(UUID().uuidString)")

    func model(items: Int = 0, host: ShareSheetHost? = nil) -> ShareSheetModel {
        let snapshot = ShareSnapshot(account: .ready, userID: "u1", macs: [.init(id: "m1", name: "Studio", isOnline: true)],
                                     destinations: [.chief(macID: "m1", macName: "Studio")], writtenAt: Date())
        let shared = (0..<items).map { ShareSheetItem(kind: .image, name: "IMG_\($0).HEIC", file: "IMG_\($0).HEIC", state: .ready) }
        return ShareSheetModel(snapshot: snapshot, recents: ShareRecents(), items: shared, host: host)
    }

    func file(_ name: String, bytes: Int = 64) throws -> URL {
        let folder = root.appendingPathComponent("picked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    @Test func pickedFilesJoinTheSharedOnesAndLoad() async throws {
        let host = AttachHost(inbox: ShareInbox(groupDirectory: root.appendingPathComponent("group")))
        let model = model(items: 2, host: host)
        let task = model.add([.file(try file("Crash report.pdf", bytes: 2_048)), .file(try file("clip.mov"))])
        #expect(model.items.count == 4)
        #expect(model.items[2].state == .loading && model.items[2].kind == .file)
        #expect(model.items[3].kind == .video, "a movie from Files is a video tile, as a shared one is")
        #expect(model.isLoading && !model.canSend, "Send waits for the added items")
        await task?.value
        let pdf = try #require(model.items.first { $0.name == "Crash report.pdf" })
        #expect(pdf.state == .ready && pdf.byteCount == 2_048)
        let copied = try #require(pdf.file)
        #expect(FileManager.default.fileExists(atPath: host.shareInbox!.folder(model.jobID).appendingPathComponent(copied).path))
        #expect(model.job()?.items.count == 4, "the added items go with the shared ones")
    }

    @Test func addsNoMoreThanTheLimit() throws {
        let model = model(items: ShareLimits.maxItems - 1, host: AttachHost(inbox: nil))
        model.add([.file(try file("a.txt")), .file(try file("b.txt")), .file(try file("c.txt"))])
        #expect(model.items.count == ShareLimits.maxItems)
        #expect(model.isFull && model.room == 0)
        model.pick(.photos)
        #expect(model.picking == nil, "a full share opens no picker")
        #expect(model.add([.file(try file("d.txt"))]) == nil)
    }

    @Test func anAddWithoutAnInboxFailsItsItems() async throws {
        let model = model(host: AttachHost(inbox: nil))
        await model.add([.file(try file("notes.md"))])?.value
        #expect(model.items.count == 1)
        if case .failed = model.items[0].state {} else { Issue.record("expected the item to fail, got \(model.items[0].state)") }
    }

    @Test func pickingFollowsTheMenu() {
        let model = model(host: AttachHost(inbox: nil))
        model.pick(.files)
        #expect(model.picking == .files)
        model.phase = .sending
        model.picking = nil
        model.pick(.photos)
        #expect(model.picking == nil, "no picker while the share is being handed over")
    }

    /// The filled button's words against its fill, in light and dark, for the app's default
    /// (neutral) accent, a colored one, and a share with no look at all (cmux never ran).
    @Test func filledButtonsReadOnEveryAccent() {
        let looks: [ShareSnapshot.Look?] = [
            nil,
            .init(accentLight: "#000000", accentDark: "#FFFFFF", onAccentLight: "#FFFFFF", onAccentDark: "#000000"),
            .init(accentLight: "#0064D1", accentDark: "#0A84FF", onAccentLight: "#FFFFFF", onAccentDark: "#FFFFFF"),
        ]
        for look in looks {
            let resolved = ShareLook(look)
            for style in [UIUserInterfaceStyle.light, .dark] {
                let traits = UITraitCollection(userInterfaceStyle: style)
                let fill = UIColor(resolved.accent).resolvedColor(with: traits)
                let ink = UIColor(resolved.onAccent).resolvedColor(with: traits)
                #expect(Self.contrast(fill, ink) >= 3, "words on the \(style == .dark ? "dark" : "light") accent \(String(describing: look)) read at \(Self.contrast(fill, ink)):1")
            }
        }
    }

    /// Typing in the message re-runs the composer card; the attach menu's rows are not built again.
    @Test func attachMenuHoldsStillWhileTyping() {
        #if DEBUG
        let model = model(host: AttachHost(inbox: nil))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: ShareSheetView(model: model))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let built = ShareMenuBuilds.count
        for letter in "Can you look at this?" {
            model.text.append(letter)
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        #expect(ShareMenuBuilds.count == built, "the attach menu was built \(ShareMenuBuilds.count - built) more times while typing")
        #endif
    }

    @Test func menuComparesItsValuesOnly() {
        let model = model()
        let menu = ShareAttachMenu(model: model, full: false, sending: false, canPaste: false)
        model.text = "typed"
        #expect(menu == ShareAttachMenu(model: model, full: false, sending: false, canPaste: false))
        #expect(menu != ShareAttachMenu(model: model, full: true, sending: false, canPaste: false))
        #expect(menu != ShareAttachMenu(model: self.model(), full: false, sending: false, canPaste: false))
    }

    static func contrast(_ a: UIColor, _ b: UIColor) -> Double {
        func luminance(_ color: UIColor) -> Double {
            var (r, g, b, alpha) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
            color.getRed(&r, green: &g, blue: &b, alpha: &alpha)
            func channel(_ c: CGFloat) -> Double {
                let c = Double(c)
                return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
        }
        let (l1, l2) = (luminance(a), luminance(b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}

@MainActor
private final class AttachHost: ShareSheetHost {
    let shareInbox: ShareInbox?
    init(inbox: ShareInbox?) { shareInbox = inbox }
    func commit(_ job: ShareJob) async throws {}
    func remember(_ destination: ShareDestination) {}
    func openApp(for job: ShareJob) async -> Bool { true }
    func cancel() {}
    func finish() {}
    func openAppAlone() async -> Bool { true }
    func inbox() async -> ShareInbox? { shareInbox }
}
#endif
