import AppKit
import Foundation
import UiShellShootKit

// `cmux-ui-gallery --shoot DIR [--appearance light,dark] [--scene a,b]`: every state of every scene, in each look,
// into DIR as `SCENE[-VARIANT]-LOOK.png` (UiShellShot.fileName), plus DIR/gallery.json listing each shot with its
// ID. One build of one product covers every host's scenes, so CI shoots the whole UI from it
// (scripts/ci/ui-shell-shoot.sh --gallery) and diffs the PNGs against the base (scripts/ci/ui-gallery-diff.py).

struct UiGalleryShot: Codable, Equatable, Sendable {
    var id: String
    var group: String
    var product: String
    var scene: String
    var module: String
    var variant: String?
    var appearance: String?
    var files: [String]
    var ms: Double
    var error: String?
}

struct UiGalleryReceipt: Codable, Equatable, Sendable {
    var shots: [UiGalleryShot]
    var totalMs: Double
}

@MainActor
enum UiGalleryShoot {
    static func run(output: URL, appearances: [UiShellAppearance], only: [String], themes: URL) throws -> UiGalleryReceipt {
        let start = ContinuousClock.now
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var shots: [UiGalleryShot] = []
        let looks: [UiShellAppearance?] = appearances.isEmpty ? [nil] : appearances
        for group in UiGalleryCatalog.groups() {
            // Filter before listing: sharded runs only open the scenes assigned to this shard.
            let listing: UiShellListing? = autoreleasepool {
                let wanted = group.make(themes).filter { only.isEmpty || only.contains($0.name) }
                guard !wanted.isEmpty else { return nil }
                return UiShellShooter.list(host: group.product, scenes: wanted)
            }
            guard let listing else { continue }
            for scene in listing.scenes {
                let variants: [String?] = scene.variants.isEmpty ? [nil] : scene.variants.map(Optional.some)
                for variant in variants {
                    for look in looks {
                        let shot: UiGalleryShot = autoreleasepool {
                            let options = UiShellShootOptions(output: output, scenes: [scene.name], themes: themes,
                                                              variant: variant, appearances: look.map { [$0] } ?? [])
                            var shot = UiGalleryShot(id: variant.map { "\(scene.name)/\($0)" } ?? scene.name,
                                                     group: group.name, product: group.product, scene: scene.name,
                                                     module: scene.module, variant: variant, appearance: look?.rawValue,
                                                     files: [], ms: 0, error: nil)
                            do {
                                // A fresh set of the host's scenes per shot, as a host's own --shoot makes per look.
                                let receipt = try UiShellShooter.run(options) {
                                    group.make(themes).filter { $0.name == scene.name }
                                }
                                for one in receipt.shots {
                                    shot.files += one.files
                                    shot.ms += one.ms
                                    if let error = one.error { shot.error = error }
                                }
                            } catch {
                                shot.error = "\(error)"
                            }
                            return shot
                        }
                        print("ui-gallery: \(shot.id) \(shot.appearance ?? "system") \(Int(shot.ms)) ms "
                              + "\(shot.files.joined(separator: " "))\(shot.error.map { " ERROR \($0)" } ?? "")")
                        shots.append(shot)
                    }
                }
            }
        }
        // UiShellShooter.run writes its own receipt.json per call; the gallery's is gallery.json.
        try? FileManager.default.removeItem(at: output.appending(path: "receipt.json"))
        let elapsed = ContinuousClock.now - start
        let receipt = UiGalleryReceipt(shots: shots, totalMs: Double(elapsed.components.seconds) * 1_000
                                       + Double(elapsed.components.attoseconds) / 1e15)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(receipt).write(to: output.appending(path: "gallery.json"), options: .atomic)
        return receipt
    }
}
