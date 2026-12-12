#if DEBUG
public import AppKit
import CmuxEgress
public import CmuxNextCloud
import CmuxNextCompat
import CmuxNextControl
public import CmuxNextDaemonService
public import CmuxNextPages
public import CmuxNextPalette
import CmuxNextSettings
import CmuxNextWakeups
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
/// | `disk` | the switch file, named by `ACPMUX_TEST_DISK_FAULT_FILE` | an acpmux this build starts after launch |
/// | `network` | ``DevNetworkShaper`` | the app's own URLSession requests (CmuxEgress sessions) |
/// | `app.fps_overlay`, `app.logs.render` | ``DevFrameOverlay`` | the main thread's display-link frames |
/// | `app.flags` | ``CmuxFeatureFlagsStore/devOverrides`` | every feature flag read |
/// | `relaunch` | ``DevKnobsRelaunch`` | the next launch's data profile |
///
/// `app.paint_flash`, `app.clock_offset_s` and the `app` and `agents` log levels have no applier yet
/// (each adds a note while set).
///
/// Its files are read and written on one serial utility queue (`com.cmuxterm.next.dev-knobs.write`,
/// plans/cmux-next/threading-model.md), never on the main thread; results come back through ``MainDelivery``.
@MainActor
@Observable
public final class DevKnobsService {
    nonisolated static let fileName = "dev-knobs.json"
    /// acpmux's disk switch (cmux-fault `disk.rs`); AcpmuxEnvironment passes it to an agent daemon in a Debug compile.
    public nonisolated static let diskFaultKey = "ACPMUX_TEST_DISK_FAULT_FILE"

    @ObservationIgnored weak var host: (any DevKnobsHost)?
    /// Bumped after every change the page shows: the values, a process, a note, the HUD.
    private(set) var revision = 0

    @ObservationIgnored private(set) var fileURL: URL?
    @ObservationIgnored private var text = ""
    @ObservationIgnored private var fileExists = false
    @ObservationIgnored private lazy var catalog: JSONValue = SettingsRust.answer("devKnobs.catalog", [:])
    @ObservationIgnored private(set) var read: JSONValue = [:]
    @ObservationIgnored private(set) var plan: JSONValue = [:]
    @ObservationIgnored private var cmuxBin: String?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var appliedFlags = false
    @ObservationIgnored private var relaunchNote: String?
    @ObservationIgnored private let writes = DispatchQueue(label: "com.cmuxterm.next.dev-knobs.write", qos: .utility)
    @ObservationIgnored private var processes: DevKnobsProcesses?
    @ObservationIgnored private lazy var daemonFaults: DevKnobsDaemonFaults? = host.map { DevKnobsDaemonFaults(daemon: $0.devKnobsDaemon) }
    @ObservationIgnored let network = DevNetworkShaper()
    @ObservationIgnored private let frames = DevFrameOverlay()
    @ObservationIgnored private var hud: DevKnobsHUD?

    public init(host: any DevKnobsHost) {
        self.host = host
    }

    // MARK: Paths

    private var folder: URL? { fileURL?.deletingLastPathComponent() }
    /// Where data profiles live: `<build support folder>/dev-profiles/<profile>`.
    var profilesRoot: URL? { folder?.appending(path: "dev-profiles", directoryHint: .isDirectory) }
    private var diskSwitch: URL? { folder?.appending(path: "dev-knobs-disk-fault", directoryHint: .notDirectory) }

    /// The profile this launch runs on: the state root's name under ``profilesRoot``, `default` without one.
    var runningProfile: String {
        guard let root = NextSupport.currentStateRoot else { return "default" }
        guard let profiles = profilesRoot, root.deletingLastPathComponent().standardizedFileURL.path == profiles.standardizedFileURL.path
        else { return root.path }
        return root.lastPathComponent
    }

    // MARK: Launch

    /// Reads `dev-knobs.json` beside Debug Settings' file (off the main thread) and applies it, so a relaunch
    /// keeps its knobs. Once, after Debug Settings has its file.
    public func start() {
        guard fileURL == nil, let host, let tunables = host.debugTunablesFile else { return }
        let url = tunables.deletingLastPathComponent().appending(path: Self.fileName, directoryHint: .notDirectory)
        fileURL = url
        // AcpmuxEnvironment copies this explicit child value into every agent daemon it starts.
        if let diskSwitch { host.setDevKnobsChildEnvironment([Self.diskFaultKey: diskSwitch.path]) }
        CmuxEgress.setDebugShaper(network, protocolClassName: NSStringFromClass(DevNetworkProtocol.self))
        let processes = DevKnobsProcesses(folder: folder)
        processes.onChange = { [weak self] in self?.revision += 1 }
        self.processes = processes
        daemonFaults?.onChange = { [weak self] in self?.revision += 1 }
        host.addPaletteProvider(DevKnobsPalette.provider(knobs: self))
        let bin = Bundle.main.resourceURL?.appending(path: "bin/cmux", directoryHint: .notDirectory)
        writes.async {
            let executable = bin.map { FileManager.checked.isExecutableFile(atPath: $0.path) } == true
            let text = (try? Data(blockingContentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
            MainDelivery().run { [weak self] in
                self?.cmuxBin = executable ? bin?.path : nil
                self?.loaded(text)
            }
        }
    }

    /// The file's text as read (nil: no file), applied.
    private func loaded(_ text: String?) {
        loaded = true
        fileExists = text != nil
        self.text = text ?? ""
        apply()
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
        writes.async {
            let text = (try? Data(blockingContentsOf: fileURL)).map { String(decoding: $0, as: UTF8.self) }
            MainDelivery().run { [weak self] in self?.loaded(text) }
        }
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

    /// Relaunches onto the plan's profile (`relaunch.root`; null: the build's own data). The helper starts on the
    /// file queue, after the save it follows, so the next launch reads the new profile; then the app quits.
    func relaunch() {
        let root = plan["relaunch"]?["root"]?.stringValue
        let bundle = Bundle.main.bundleURL
        let pid = getpid()
        writes.async {
            do {
                try DevKnobsRelaunch.startHelper(bundle: bundle, pid: pid, stateRoot: root)
                MainDelivery().run { NSApplication.terminateFromRunLoop() }
            } catch {
                let reason = String(describing: error)
                MainDelivery().run { [weak self] in
                    self?.relaunchNote = DevKnobsStrings.noteRelaunchFailed(reason)
                    self?.revision += 1
                }
            }
        }
    }

    private func save(_ reply: JSONValue) {
        guard let newText = reply["text"]?.stringValue else { return }
        text = newText
        if let fileURL {
            let data = Data(newText.utf8)
            fileExists = true
            writes.async { Self.write(data, to: fileURL) }
        }
        apply()
    }

    // MARK: Apply

    private func apply() {
        guard loaded, let host else { return }
        read = SettingsRust.answer("devKnobs.read", ["source": .string(text)])
        var request: [String: JSONValue] = ["source": .string(text)]
        if let cmuxBin { request["cmux_bin"] = .string(cmuxBin) }
        if let socket = host.devKnobsAppSocket { request["app_socket"] = .string(socket) }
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
        daemonFaults?.apply(faults)
    }

    private func applyDisk() {
        guard let diskSwitch else { return }
        // The line, written then renamed into place (`.atomic`); no file is a healthy disk. The file is the app's own switch.
        let line = plan["disk"]?.stringValue
        writes.async {
            if let line { Self.write(Data((line + "\n").utf8), to: diskSwitch) }
            else { Self.remove(diskSwitch) }
        }
    }

    private nonisolated static func write(_ data: Data, to url: URL) {
        try? data.blockingWrite(to: url, options: .atomic)
    }

    private nonisolated static func remove(_ url: URL) {
        try? FileManager.checked.removeItem(at: url)
    }

    private func applyNetwork() {
        let network = plan["network"]
        self.network.shape = DevNetworkShape(
            offline: network?["offline"]?.boolValue ?? false, latencyMs: network?["latency_ms"]?.intValue ?? 0,
            jitterMs: network?["jitter_ms"]?.intValue ?? 0, lossPct: network?["loss_pct"]?.intValue ?? 0,
            logLevel: plan["app"]?["logs"]?["network"]?.stringValue)
    }

    private func applyApp() {
        guard let host else { return }
        let app = plan["app"]
        frames.apply(overlay: app?["fps_overlay"]?.boolValue ?? false, renderLog: app?["logs"]?["render"]?.stringValue)
        let flags = (app?["flags"]?.objectValue ?? [:]).compactMapValues(\.boolValue)
        if !flags.isEmpty || appliedFlags {
            host.devKnobsFeatureFlags.devOverrides = flags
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
        let hud = self.hud ?? DevKnobsHUD { [weak self] in self?.host?.makeDebugSettingsPage(view: .hud) }
        hud.onChange = { [weak self] in self?.revision += 1 }
        self.hud = hud
        return hud.show()
    }

    /// Opens Debug Settings on Dev Knobs (palette "Open Dev Knobs").
    func open() {
        host?.showDevKnobs()
    }

    /// Whether the HUD is open: Debug Settings keeps its model while it is.
    public var isHUDShown: Bool { hud?.isShown == true }

    /// The notes beside the knobs: the plan's, then each applier's.
    var notes: [String] {
        var out = (plan["notes"]?.arrayValue ?? []).compactMap(\.stringValue)
        if loaded, cmuxBin == nil, !(plan["processes"]?.arrayValue ?? []).isEmpty || read["changed"]?["load.cpuThreads"] != nil { out.append(DevKnobsStrings.noteNoCLI) }
        if let note = daemonFaults?.note { out.append(note) }
        if plan["disk"]?.stringValue != nil { out.append(DevKnobsStrings.noteDiskReach) }
        if network.shape.isActive { out.append(DevKnobsStrings.noteNetworkReach) }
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

/// A dev knobs request that cannot run.
enum DevKnobsError: Error {
    case badRequest(String)
}
#endif
