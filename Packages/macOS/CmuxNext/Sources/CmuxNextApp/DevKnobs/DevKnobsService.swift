#if DEBUG
import AppKit
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextControl
import CmuxNextPages
import CmuxNextSettings
import CmuxNextSettingsWindow
import Foundation
import Observation

/// Dev knobs (a Debug compile only: DEV builds, `com.cmuxterm.app.debug.*`; NIGHTLY and Release compile
/// none of it). Leo, 2026-12-10: "i want to also have it be really easy to run through some debug/dev
/// build specific settings that would be useful, e.g. at high load or whatever as options".
///
/// Rust owns the knobs (cmux-config `dev_knobs.rs`, ops `devKnobs.*` over ``SettingsRust``): the catalog,
/// the presets, validation, the file's text and the plan of what each consumer does. This service holds
/// `dev-knobs.json` (beside the build's `debug-tunables.json`), asks Rust for the plan after each change
/// and at launch, so a relaunch keeps its knobs, and applies it with thin appliers:
///
/// | Plan part | Applier | Reach |
/// |---|---|---|
/// | `processes` | ``DevKnobsProcesses`` | `cmux dev load`, `cmux app perf sim`, restarted only when their argv changes |
/// | `daemon` | ``DevKnobsDaemonFaults`` | the local terminal daemon's `dev.faults.set`, again on each connection |
/// | `disk` | the switch file (``AcpmuxDevDiskFault``) | an acpmux this build starts |
/// | `network` | ``DevNetworkProtocol`` | the app's own URLSession requests |
/// | `app.fps_overlay`, `app.logs.render` | ``DevFrameOverlay`` | the main thread's display-link frames |
/// | `app.flags` | ``CmuxFeatureFlagsStore/devOverrides`` | every feature flag read |
/// | `relaunch` | ``DevKnobsRelaunch`` | the next launch's data profile |
///
/// `app.paint_flash`, `app.clock_offset_s` and the `app` and `agents` log levels have no applier yet
/// (each adds a note while set).
/// A dev knobs request that cannot run.
enum DevKnobsError: Error {
    case badRequest(String)
}

@MainActor
@Observable
final class DevKnobsService {
    nonisolated static let fileName = "dev-knobs.json"

    @ObservationIgnored unowned let services: AppServices
    /// Bumped after every change the page shows: the values, a process, a note, the HUD.
    private(set) var revision = 0

    @ObservationIgnored private(set) var fileURL: URL?
    @ObservationIgnored private var text = ""
    @ObservationIgnored private var fileExists = false
    @ObservationIgnored private lazy var catalog: JSONValue = SettingsRust.answer("devKnobs.catalog", [:])
    @ObservationIgnored private(set) var read: JSONValue = [:]
    @ObservationIgnored private(set) var plan: JSONValue = [:]
    @ObservationIgnored private var appSocket: String?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var appliedFlags = false
    @ObservationIgnored private var relaunchNote: String?
    @ObservationIgnored private let writes = DispatchQueue(label: "com.cmuxterm.next.dev-knobs.write", qos: .utility)
    @ObservationIgnored private var processes: DevKnobsProcesses?
    @ObservationIgnored private lazy var daemonFaults = DevKnobsDaemonFaults(daemon: services.daemon)
    @ObservationIgnored private let frames = DevFrameOverlay()
    @ObservationIgnored private var hud: DevKnobsHUD?

    init(services: AppServices) {
        self.services = services
    }

    // MARK: Paths

    private var folder: URL? { fileURL?.deletingLastPathComponent() }
    /// Where data profiles live: `<build support folder>/dev-profiles/<profile>`.
    var profilesRoot: URL? { folder?.appending(path: "dev-profiles", directoryHint: .isDirectory) }
    private var diskSwitch: URL? { folder?.appending(path: "dev-knobs-disk-fault", directoryHint: .notDirectory) }
    /// The app's bundled `cmux` CLI, nil when the bundle has none.
    private var cmuxBin: String? {
        guard let bin = Bundle.main.resourceURL?.appending(path: "bin/cmux", directoryHint: .notDirectory),
              FileManager.default.isExecutableFile(atPath: bin.path) else { return nil }
        return bin.path
    }

    /// The profile this launch runs on: the state root's name under ``profilesRoot``, `default` without one.
    var runningProfile: String {
        guard let root = NextSupport.currentStateRoot else { return "default" }
        guard let profiles = profilesRoot, root.deletingLastPathComponent().standardizedFileURL.path == profiles.standardizedFileURL.path
        else { return root.path }
        return root.lastPathComponent
    }

    // MARK: Launch and quit

    /// Reads `dev-knobs.json` beside Debug Settings' file and applies it. After ``DebugSettingsService/start()``.
    func start() {
        guard !started else { return }
        started = true
        DevNetworkProtocol.install()
        guard let tunables = services.debugSettings.fileURL else { return }
        let url = tunables.deletingLastPathComponent().appending(path: Self.fileName, directoryHint: .notDirectory)
        fileURL = url
        AcpmuxDevDiskFault.switchFile = diskSwitch?.path
        let processes = DevKnobsProcesses(folder: folder, writes: writes)
        processes.onChange = { [weak self] in self?.revision += 1 }
        self.processes = processes
        processes.stopLeftovers()
        daemonFaults.onChange = { [weak self] in self?.revision += 1 }
        // concurrency-allow: one small DEV-only file, read once at launch before the plan applies
        if let data = try? Data(contentsOf: url) {
            text = String(decoding: data, as: UTF8.self)
            fileExists = true
        }
        services.palette.sources.extraProviders.append(DevKnobsPalette.provider(services: services))
        apply()
    }

    /// The control socket is bound: `cmux app perf sim` can be pointed at it.
    func controlSocketBound(_ path: String?) {
        guard appSocket != path else { return }
        appSocket = path
        if started { apply() }
    }

    /// The app quits: every helper process gets SIGTERM.
    func stop() {
        processes?.stopAll()
        daemonFaults.stop()
    }

    // MARK: Changes

    /// Sets one knob (null resets it). Throws (``SettingsRust/Failure``) for an unknown knob or a value
    /// that does not fit it.
    func set(key: String, value: JSONValue?) throws {
        let reply = try SettingsRust.call("devKnobs.set", ["source": .string(text), "key": .string(key), "value": value ?? .null])
        save(reply)
    }

    /// Replaces every value with a preset's (`off`, `high-load`, `offline`, `flaky-network`, `slow-daemon`).
    func preset(_ id: String) throws {
        let reply = try SettingsRust.call("devKnobs.preset", ["source": .string(text), "preset": .string(id)])
        save(reply)
    }

    /// Reads the file again (a hand edit) and applies it.
    func reload() {
        guard let fileURL else { return }
        // concurrency-allow: one small DEV-only file, on an explicit reload
        let data = try? Data(contentsOf: fileURL)
        fileExists = data != nil
        text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        apply()
    }

    /// `fresh`: a new empty profile (`fresh-<unix seconds>`); `default`: the build's own data. Saves the
    /// choice and relaunches onto it. Nothing is deleted.
    func switchProfile(_ action: String) throws {
        let profile: String
        switch action {
        case "fresh":
            let reply = SettingsRust.answer("devKnobs.fresh_profile", ["unix_seconds": JSONValue(Int(Date().timeIntervalSince1970))])
            guard let name = reply["profile"]?.stringValue else { throw DevKnobsError.badRequest("no fresh profile name") }
            profile = name
        case "default":
            profile = "default"
        default:
            throw DevKnobsError.badRequest("pass action: fresh or default")
        }
        try set(key: "data.profile", value: profile == "default" ? nil : .string(profile))
        relaunch()
    }

    /// Relaunches onto the plan's profile (`relaunch.root`; null: the build's own data).
    func relaunch() {
        let root = plan["relaunch"]?["root"]?.stringValue
        // The file is written on `writes`: the relaunch waits for it, so the next launch reads the new profile.
        writes.sync {}
        do {
            try DevKnobsRelaunch.relaunch(stateRoot: root)
        } catch {
            relaunchNote = DevKnobsStrings.noteRelaunchFailed(String(describing: error))
            revision += 1
        }
    }

    private func save(_ reply: JSONValue) {
        guard let newText = reply["text"]?.stringValue else { return }
        text = newText
        if let fileURL {
            let data = Data(newText.utf8)
            fileExists = true
            writes.async { try? data.write(to: fileURL, options: .atomic) }
        }
        apply()
    }

    // MARK: Apply

    private func apply() {
        read = SettingsRust.answer("devKnobs.read", ["source": .string(text)])
        var request: [String: JSONValue] = ["source": .string(text)]
        if let cmuxBin { request["cmux_bin"] = .string(cmuxBin) }
        if let appSocket { request["app_socket"] = .string(appSocket) }
        if let profilesRoot { request["profiles_root"] = .string(profilesRoot.path) }
        plan = SettingsRust.answer("devKnobs.plan", .object(request))
        applyProcesses()
        applyDaemon()
        applyDisk()
        applyNetwork()
        applyApp()
        revision += 1
    }

    private func applyProcesses() {
        let planned: [(id: String, argv: [String])] = (plan["processes"]?.arrayValue ?? []).compactMap { process in
            guard let id = process["id"]?.stringValue, let argv = process["argv"]?.arrayValue?.compactMap(\.stringValue), !argv.isEmpty
            else { return nil }
            return (id, argv)
        }
        processes?.apply(planned)
    }

    private func applyDaemon() {
        let daemon = plan["daemon"]
        let faults = DevKnobsDaemonFaults.Faults(delayMs: daemon?["delay_ms"]?.intValue ?? 0, failPct: daemon?["fail_pct"]?.intValue ?? 0,
                                                 stall: daemon?["stall"]?.boolValue ?? false, log: daemon?["log"]?.stringValue)
        daemonFaults.apply(faults)
    }

    private func applyDisk() {
        guard let diskSwitch else { return }
        // The line, written then renamed into place (`.atomic`); no file is a healthy disk. The file is the app's own switch.
        let line = plan["disk"]?.stringValue
        writes.async {
            if let line {
                try? Data((line + "\n").utf8).write(to: diskSwitch, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: diskSwitch)
            }
        }
    }

    private func applyNetwork() {
        let network = plan["network"]
        DevNetworkProtocol.shape = DevNetworkShape(
            offline: network?["offline"]?.boolValue ?? false, latencyMs: network?["latency_ms"]?.intValue ?? 0,
            jitterMs: network?["jitter_ms"]?.intValue ?? 0, lossPct: network?["loss_pct"]?.intValue ?? 0,
            logLevel: plan["app"]?["logs"]?["network"]?.stringValue)
    }

    private func applyApp() {
        let app = plan["app"]
        frames.apply(overlay: app?["fps_overlay"]?.boolValue ?? false, renderLog: app?["logs"]?["render"]?.stringValue)
        let flags = (app?["flags"]?.objectValue ?? [:]).compactMapValues(\.boolValue)
        if !flags.isEmpty || appliedFlags {
            services.featureFlags.devOverrides = flags
            appliedFlags = !flags.isEmpty
        }
    }

    // MARK: Surfaces

    /// Shows or hides the frame time overlay (palette), as a knob change.
    func toggleFrameOverlay() throws {
        try set(key: "render.fpsOverlay", value: .bool(!frames.isShown))
    }

    /// Opens or closes the HUD. False when its page could not be made.
    @discardableResult
    func showHUD(_ open: Bool) -> Bool {
        guard open else {
            hud?.close()
            return true
        }
        let hud = self.hud ?? DevKnobsHUD { [weak self] in self?.services.debugSettings.makeWebPage(view: .hud) }
        hud.onChange = { [weak self] in self?.revision += 1 }
        self.hud = hud
        return hud.show()
    }

    var isHUDShown: Bool { hud?.isShown == true }

    /// The notes beside the knobs: the plan's, then each applier's.
    var notes: [String] {
        var out = (plan["notes"]?.arrayValue ?? []).compactMap(\.stringValue)
        if cmuxBin == nil, !(plan["processes"]?.arrayValue ?? []).isEmpty || read["changed"]?["load.cpuThreads"] != nil { out.append(DevKnobsStrings.noteNoCLI) }
        if let note = daemonFaults.note { out.append(note) }
        if plan["disk"]?.stringValue != nil { out.append(DevKnobsStrings.noteDiskReach) }
        if DevNetworkProtocol.shape.isActive { out.append(DevKnobsStrings.noteNetworkReach) }
        let app = plan["app"]
        if app?["paint_flash"]?.boolValue == true { out.append(DevKnobsStrings.notePaintFlash) }
        if (app?["clock_offset_s"]?.intValue ?? 0) != 0 { out.append(DevKnobsStrings.noteClock) }
        if app?["logs"]?["app"] != nil || app?["logs"]?["agents"] != nil { out.append(DevKnobsStrings.noteLogLevels) }
        let wanted = plan["relaunch"]?["profile"]?.stringValue ?? "default"
        if wanted != runningProfile { out.append(DevKnobsStrings.noteProfile(wanted, runningProfile)) }
        if let relaunchNote { out.append(relaunchNote) }
        return out
    }

    /// The page state's `devKnobs`: `{catalog, read, processes, notes, profile, file}`.
    func pageJSON() -> JSONValue {
        var file: JSONValue = .null
        if fileExists, let fileURL { file = .string(fileURL.path) }
        return [
            "catalog": catalog, "read": read, "processes": .array(processes?.status() ?? []),
            "notes": .array(notes.map(JSONValue.string)), "profile": .string(runningProfile), "file": file,
        ]
    }

    /// `debug.dev_knobs`'s reply: the page's `devKnobs` without the catalog, plus the plan, the HUD and the
    /// overlay's numbers.
    func controlJSON() -> JSONValue {
        var fields = pageJSON().objectValue ?? [:]
        fields["catalog"] = nil
        fields["plan"] = plan
        fields["hud"] = .bool(isHUDShown)
        if let frames = frames.summaryJSON() { fields["frames"] = .object(frames.mapValues(JSONValue.number)) }
        return .object(fields)
    }
}
#endif
