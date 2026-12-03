import Foundation
import XCTest

/// How one app reaches one state.
struct Recipe {
    var args: [String] = []
    var env: [String: String] = [:]
    /// Seconds to wait after the steps before the screen is sampled (scripted demos, springs).
    var settle: TimeInterval = 0.8
    /// Remove and install the app before launching, so nothing kept from another state shows.
    var fresh: Bool = true
    /// The state is on screen only for a moment (a first load, a spinner): take the picture at
    /// once, without waiting for two equal samples.
    var quick: Bool = false
    /// Host requests after the install and before the launch (for example a Photos grant):
    /// each is the request's fields; "{bundle}" stands for the walked app's bundle identifier.
    var host: [[String]] = []
    var steps: (Walker) throws -> Void = { _ in }
}

enum Reach {
    case yes(Recipe)
    /// The app cannot be put in this state by the harness; the text says exactly why.
    case no(String)
}

struct StateDef {
    let id: String
    let title: String
    let ref: Reach
    let new: Reach
}

/// Writes the artifacts of one state on one side: `<out>/<ID>-<appearance>/<side>.png`,
/// `frames-<side>.json`, `capture-<side>.json`.
struct Capturer {
    let config: RunConfig

    static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    func directory(_ state: String, _ appearance: String) throws -> String {
        let path = "\(config.out)/\(state)-\(appearance)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func baseRecord(_ state: StateDef, _ appearance: String) -> [String: Any] {
        [
            "state": state.id,
            "title": state.title,
            "appearance": appearance,
            "side": config.side,
            "sha": config.sha,
            "app_commit": config.appCommit,
            "bundle": config.bundle,
            "simulator_udid": RunConfig.udid,
            "simulator_name": ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? "",
            "simulator_model": ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "",
            "ios_version": UIDevice.current.systemVersion,
            "timestamp": Capturer.iso.string(from: Date()),
        ]
    }

    func write(_ record: [String: Any], to path: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    func notCaptured(_ state: StateDef, _ appearance: String, kind: String, reason: String) {
        guard let dir = try? directory(state.id, appearance) else { return }
        // Never leave an older picture next to a "not captured" record.
        try? FileManager.default.removeItem(atPath: "\(dir)/\(config.side).png")
        try? FileManager.default.removeItem(atPath: "\(dir)/frames-\(config.side).json")
        var record = baseRecord(state, appearance)
        record["status"] = "not-captured"
        record["kind"] = kind
        record["reason"] = reason
        write(record, to: "\(dir)/capture-\(config.side).json")
    }

    /// Launch, walk, wait for the screen to hold still, then write the picture and the frames.
    ///
    /// The simulator sometimes hands a just-launched app the appearance it had a moment ago. When the
    /// picture's brightness does not fit the appearance asked for, the state is walked once more;
    /// what the second walk shows is kept and the mismatch is recorded, never hidden.
    func capture(_ state: StateDef, _ appearance: String, recipe: Recipe) {
        for attempt in 1...2 {
            let fits = captureOnce(state, appearance, recipe: recipe, attempt: attempt)
            if fits { return }
            _ = try? Host.call(config, "appearance", appearance)
            Thread.sleep(forTimeInterval: 2)
        }
    }

    /// Returns false when the walk worked but the picture's brightness contradicts the appearance.
    private func captureOnce(_ state: StateDef, _ appearance: String, recipe: Recipe, attempt: Int) -> Bool {
        let started = Date()
        let app = XCUIApplication(bundleIdentifier: config.bundle)
        var fits = true
        do {
            if recipe.fresh { try Host.call(config, "reset", config.bundle, config.appPath) }
            for request in recipe.host {
                let fields = request.map { $0.replacingOccurrences(of: "{bundle}", with: config.bundle) }
                try Host.call(config, fields)
            }
            app.launchArguments = recipe.args
            app.launchEnvironment = recipe.env
            app.launch()
            let walker = Walker(app: app, config: config)
            try recipe.steps(walker)
            Thread.sleep(forTimeInterval: recipe.settle)

            // The picture: sample until two in a row are the same (or say that it never held still).
            var shot = XCUIScreen.main.screenshot()
            var picture = shot.pngRepresentation
            var stable = false
            var samples = 1
            for _ in 0..<(recipe.quick ? 0 : 8) {
                Thread.sleep(forTimeInterval: 0.35)
                let nextShot = XCUIScreen.main.screenshot()
                let next = nextShot.pngRepresentation
                samples += 1
                if next == picture { stable = true; break }
                picture = next
                shot = nextShot
            }
            let tree = try app.snapshot()
            let after = XCUIScreen.main.screenshot().pngRepresentation
            let screen = app.windows.firstMatch.exists ? app.windows.firstMatch.frame : CGRect(x: 0, y: 0, width: 402, height: 874)
            let rows = Frames.rows(of: tree, screen: screen)
            let luma = Luma.mean(of: shot.image)
            fits = appearance == "dark" ? luma < 0.5 : luma >= 0.5

            let dir = try directory(state.id, appearance)
            try picture.write(to: URL(fileURLWithPath: "\(dir)/\(config.side).png"), options: .atomic)
            // A second look a moment later, kept only when it differs: how much this side moves by itself.
            let later = "\(dir)/\(config.side)-after.png"
            try? FileManager.default.removeItem(atPath: later)
            if after != picture { try after.write(to: URL(fileURLWithPath: later), options: .atomic) }
            try? FileManager.default.removeItem(atPath: "\(dir)/stuck-\(config.side).png")
            let frames: [String: Any] = [
                "state": state.id, "appearance": appearance, "side": config.side, "sha": config.sha,
                "app_commit": config.appCommit, "bundle": config.bundle,
                "screen": ["w": Double(screen.width), "h": Double(screen.height)],
                "elements": rows,
            ]
            write(frames, to: "\(dir)/frames-\(config.side).json")
            var record = baseRecord(state, appearance)
            record["status"] = "captured"
            record["args"] = recipe.args
            record["env"] = recipe.env
            record["fresh_install"] = recipe.fresh
            record["quick"] = recipe.quick
            record["stable"] = stable
            record["samples"] = samples
            record["changed_while_reading_frames"] = (after != picture)
            record["elements"] = rows.count
            record["attempt"] = attempt
            record["brightness"] = (luma * 1000).rounded() / 1000
            record["brightness_fits_appearance"] = fits
            record["seconds"] = (Date().timeIntervalSince(started) * 10).rounded() / 10
            write(record, to: "\(dir)/capture-\(config.side).json")
        } catch {
            // Keep what the screen showed when the walk stopped: it is evidence, not the state.
            if let dir = try? directory(state.id, appearance) {
                let stuck = XCUIScreen.main.screenshot().pngRepresentation
                try? stuck.write(to: URL(fileURLWithPath: "\(dir)/stuck-\(config.side).png"), options: .atomic)
            }
            notCaptured(state, appearance, kind: "walk-failed", reason: "\(error)")
        }
        app.terminate()
        return fits
    }
}

/// Mean brightness of a picture, 0 (black) to 1 (white).
enum Luma {
    static func mean(of image: UIImage) -> Double {
        guard let cg = image.cgImage else { return 0.5 }
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return 0.5 }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        var total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            total += 0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1]) + 0.0722 * Double(pixels[index + 2])
        }
        return total / Double(side * side) / 255.0
    }
}

final class ParityCaptureTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// Walks the configured states in each appearance on this simulator's side.
    func testCapture() throws {
        let config = try RunConfig.load()
        let capturer = Capturer(config: config)
        let wanted = config.states.isEmpty ? Manifest.states : Manifest.states.filter { config.states.contains($0.id) }
        XCTAssertFalse(wanted.isEmpty, "no state matches \(config.states)")
        for appearance in config.appearances {
            // Set on the host (`simctl ui … appearance`) and read back: the device-side setter did not
            // take effect in a headless simulator.
            let now = try Host.call(config, "appearance", appearance)
            XCTAssertTrue(now.contains(appearance), "the simulator is not in \(appearance): \(now)")
            Thread.sleep(forTimeInterval: 2)
            for state in wanted {
                let reach = config.side == "ref" ? state.ref : state.new
                switch reach {
                case .no(let why):
                    capturer.notCaptured(state, appearance, kind: "unreachable", reason: why)
                case .yes(let recipe):
                    capturer.capture(state, appearance, recipe: recipe)
                }
            }
        }
    }
}
