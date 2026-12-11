#!/usr/bin/env swift
// Native macOS menu bar switcher for private local cmux Classic <-> cmux NEXT 2.0 testing.
// Runs via: swift scripts/cmux-next/classic-upgrade-menubar.swift --lab-dir <dir> --lab-script <py>
// Touches ZERO GitHub releases or production feeds (strictly 127.0.0.1 loopback).

import AppKit
import Foundation

struct LabConfig {
    let labDir: String
    let labScript: String
    let pythonPath: String

    static func parse(_ args: [String]) -> LabConfig {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var labDir = "\(home)/Library/Application Support/cmux-classic-upgrade-lab"
        var labScript = URL(fileURLWithPath: args[0]).deletingLastPathComponent()
            .appendingPathComponent("classic-upgrade-local-lab.py").path
        var pythonPath = "/usr/bin/env"
        var i = 1
        while i < args.count {
            let flag = args[i]
            if i + 1 < args.count {
                switch flag {
                case "--lab-dir": labDir = args[i + 1]; i += 2; continue
                case "--lab-script": labScript = args[i + 1]; i += 2; continue
                case "--python": pythonPath = args[i + 1]; i += 2; continue
                default: break
                }
            }
            i += 1
        }
        return LabConfig(labDir: labDir, labScript: labScript, pythonPath: pythonPath)
    }
}

struct LabStatus: Decodable {
    struct State: Decodable {
        let feed_url: String?
        let port: Int?
        let classic_version: String?
        let classic_build: Int?
        let next_version: String?
        let next_build: Int?
        let next_src: String?
        let prepared_at: String?
    }
    struct Installed: Decodable {
        let version: String
        let build: String
        let kind: String
        let feed_url: String
    }
    struct RunningApp: Decodable {
        let pid: Int
        let command: String
    }
    struct ClassicSession: Decodable {
        let workspaces: Int?
        let terminals: Int?
        let browsers: Int?
        let seeded: Bool?
    }
    struct NextLedger: Decodable {
        let state: String?
        let runs: Int?
        let workspaces_total: Int?
        let workspaces_done: Int?
    }

    let prepared: Bool
    let state: State?
    let installed: Installed?
    let feed_reachable: Bool
    let running_app: RunningApp?
    let running_kind: String?
    let daemon_running: Bool
    let classic_session: ClassicSession?
    let next_ledger: NextLedger?
    let onboarding_v2_finished: Bool
    let has_backup: Bool
}

final class SwitcherDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let config: LabConfig
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var feedProcess: Process?
    private var feedPort: Int?
    private var feedPreparedAt: String?
    private var pollTimer: Timer?
    private var cachedStatus: LabStatus?
    private var busyLabel: String?

    init(config: LabConfig) {
        self.config = config
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateTitle()
        refreshStatusAsync(autoStartFeed: true)

        pollTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            self?.refreshStatusAsync(autoStartFeed: false)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopFeedProcess()
    }

    // MARK: - Subprocess helpers

    private func runLab(_ subargs: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        if config.pythonPath == "/usr/bin/env" {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["python3", config.labScript, "--lab-dir", config.labDir] + subargs
        } else {
            proc.executableURL = URL(fileURLWithPath: config.pythonPath)
            proc.arguments = [config.labScript, "--lab-dir", config.labDir] + subargs
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, out, err)
        } catch {
            return (1, "", error.localizedDescription)
        }
    }

    private func startFeedProcessIfNeeded(forceRestart: Bool = false) {
        let wantPort = cachedStatus?.state?.port
        let wantPreparedAt = cachedStatus?.state?.prepared_at
        if let proc = feedProcess, proc.isRunning {
            let stale = forceRestart || (wantPort != nil && feedPort != wantPort) || (wantPreparedAt != nil && feedPreparedAt != wantPreparedAt)
            if !stale { return }
            stopFeedProcess()
        }
        if !forceRestart, cachedStatus?.feed_reachable == true { return }
        guard cachedStatus?.prepared == true else { return }

        let proc = Process()
        if config.pythonPath == "/usr/bin/env" {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["python3", config.labScript, "--lab-dir", config.labDir, "serve"]
        } else {
            proc.executableURL = URL(fileURLWithPath: config.pythonPath)
            proc.arguments = [config.labScript, "--lab-dir", config.labDir, "serve"]
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            feedProcess = proc
            feedPort = wantPort
            feedPreparedAt = wantPreparedAt
        } catch {
            feedProcess = nil
            feedPort = nil
            feedPreparedAt = nil
        }
    }

    private func stopFeedProcess() {
        guard let proc = feedProcess else { return }
        if proc.isRunning {
            proc.terminate()
        }
        feedProcess = nil
        feedPort = nil
        feedPreparedAt = nil
    }

    private func fetchStatusSync() -> LabStatus? {
        let res = runLab(["status", "--json"])
        guard res.exitCode == 0, let data = res.stdout.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LabStatus.self, from: data)
    }

    private func refreshStatusAsync(autoStartFeed: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let status = self.fetchStatusSync()
            DispatchQueue.main.async {
                self.cachedStatus = status
                if status?.prepared == true {
                    let portChanged = self.feedProcess?.isRunning == true && status?.state?.port != self.feedPort
                    let prepChanged = self.feedProcess?.isRunning == true && status?.state?.prepared_at != self.feedPreparedAt
                    if autoStartFeed || portChanged || prepChanged {
                        self.startFeedProcessIfNeeded(forceRestart: portChanged || prepChanged)
                    }
                }
                self.updateTitle()
            }
        }
    }

    private func updateTitle() {
        guard let button = statusItem?.button else { return }
        if let busyLabel {
            button.title = "cmux: \(busyLabel)…"
            return
        }
        guard let st = cachedStatus else {
            button.title = "cmux: Lab"
            return
        }
        let feedDot = (st.feed_reachable || feedProcess?.isRunning == true) ? "●" : "○"
        switch st.running_kind {
        case "classic":
            button.title = "\(feedDot) cmux Classic"
        case "system-classic":
            button.title = "\(feedDot) cmux /Apps"
        case "next":
            button.title = "\(feedDot) cmux NEXT 2.0"
        default:
            if let inst = st.installed {
                button.title = inst.kind == "next" ? "\(feedDot) cmux [NEXT]" : "\(feedDot) cmux [Classic]"
            } else {
                button.title = "cmux: Lab"
            }
        }
    }

    // MARK: - Menu construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        if let fresh = fetchStatusSync() {
            cachedStatus = fresh
        }
        updateTitle()
        rebuildMenu()
    }

    private func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ title: String, action: Selector, enabled: Bool = true, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.isEnabled = enabled && busyLabel == nil
        return item
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let st = cachedStatus
        let prepared = st?.prepared == true
        let feedOn = st?.feed_reachable == true || feedProcess?.isRunning == true

        // Status header
        if let st {
            let activeText: String
            switch st.running_kind {
            case "classic":
                activeText = "Active: cmux Classic \(st.installed?.version ?? "0.65.2") (b\(st.installed?.build ?? "113"))"
            case "system-classic":
                activeText = "Active: /Applications/cmux.app (Classic)"
            case "next":
                activeText = "Active: cmux NEXT \(st.installed?.version ?? "2.0.0") (b\(st.installed?.build ?? "117"))"
            default:
                activeText = "Active: Not running (staged: \(st.installed?.kind.uppercased() ?? "none"))"
            }
            menu.addItem(infoItem(activeText))

            if let url = st.state?.feed_url {
                menu.addItem(infoItem("Local Feed: \(feedOn ? "Running" : "Stopped") — \(url)"))
            } else {
                menu.addItem(infoItem("Local Feed: Lab not prepared"))
            }

            if let cs = st.classic_session, let ws = cs.workspaces {
                let kind = cs.seeded == true ? "Seeded fixture" : "Your real session"
                menu.addItem(infoItem("Classic Session: \(kind) (\(ws) ws · \(cs.terminals ?? 0) term · \(cs.browsers ?? 0) web)"))
            } else {
                menu.addItem(infoItem("Classic Session: None"))
            }

            let ledgerText: String
            if let nl = st.next_ledger, let state = nl.state {
                ledgerText = "NEXT Ledger: \(state) (\(nl.workspaces_done ?? 0)/\(nl.workspaces_total ?? 0))"
            } else {
                ledgerText = "NEXT Ledger: None"
            }
            let onboardText = st.onboarding_v2_finished ? "done" : "pending"
            menu.addItem(infoItem("\(ledgerText)  |  v2 Onboarding: \(onboardText)"))
        } else {
            menu.addItem(infoItem("Loading lab status…"))
        }

        menu.addItem(.separator())

        // Primary one-click switching
        menu.addItem(actionItem("Switch to cmux Classic (0.65.2)", action: #selector(onSwitchClassic), enabled: prepared, key: "1"))
        menu.addItem(actionItem("Switch to cmux NEXT (2.0.0)", action: #selector(onSwitchNext), enabled: prepared, key: "2"))
        menu.addItem(actionItem("Fresh Upgrade Test (Reset & Launch Classic)", action: #selector(onFreshUpgradeTest), enabled: prepared, key: "r"))

        menu.addItem(.separator())

        // Verification & state tools
        menu.addItem(actionItem("Verify Migrated Terminals & Browsers…", action: #selector(onVerify), enabled: true, key: "v"))
        menu.addItem(actionItem("Reset v2.0 Onboarding & Migration Ledger", action: #selector(onResetFresh), enabled: true))

        // Session mode submenu
        let sessionMenu = NSMenu()
        sessionMenu.autoenablesItems = false
        let useReal = actionItem("Use My Real Classic Session (Restore Backup)", action: #selector(onUseRealSession), enabled: st?.has_backup == true)
        let useSeed = actionItem("Use Seeded 3-Workspace Fixture (Safe Backup)", action: #selector(onUseSeededSession), enabled: true)
        if st?.classic_session?.seeded == false { useReal.state = .on }
        if st?.classic_session?.seeded == true { useSeed.state = .on }
        sessionMenu.addItem(useReal)
        sessionMenu.addItem(useSeed)
        let sessionRoot = NSMenuItem(title: "Classic Session Mode", action: nil, keyEquivalent: "")
        sessionRoot.submenu = sessionMenu
        menu.addItem(sessionRoot)

        menu.addItem(.separator())

        // Feed & restore
        if feedOn {
            menu.addItem(actionItem("Restart Local Sparkle Feed", action: #selector(onRestartFeed), enabled: prepared))
            menu.addItem(actionItem("Stop Local Sparkle Feed", action: #selector(onStopFeed), enabled: feedProcess?.isRunning == true))
        } else {
            menu.addItem(actionItem("Start Local Sparkle Feed (127.0.0.1)", action: #selector(onStartFeed), enabled: prepared))
        }
        menu.addItem(actionItem("Restore Real Mac State & Open /Applications/cmux.app", action: #selector(onRestoreAndOpenReal), enabled: true))
        menu.addItem(.separator())
        menu.addItem(actionItem("Quit Upgrade Switcher", action: #selector(onQuit), enabled: true, key: "q"))
    }

    // MARK: - Actions

    private func runAction(label: String, args: [String], ensureFeed: Bool = false, completion: ((Int32, String, String) -> Void)? = nil) {
        busyLabel = label
        updateTitle()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let res = self.runLab(args)
            let updated = self.fetchStatusSync()
            DispatchQueue.main.async {
                self.busyLabel = nil
                self.cachedStatus = updated
                if ensureFeed {
                    self.startFeedProcessIfNeeded()
                }
                self.updateTitle()
                if let completion {
                    completion(res.exitCode, res.stdout, res.stderr)
                } else if res.exitCode != 0 {
                    self.showAlert(title: "\(label) Failed", message: (res.stderr.isEmpty ? res.stdout : res.stderr).trimmingCharacters(in: .whitespacesAndNewlines), style: .warning)
                }
            }
        }
    }

    @objc private func onSwitchClassic() {
        startFeedProcessIfNeeded()
        runAction(label: "Classic", args: ["switch-classic"], ensureFeed: true)
    }

    @objc private func onSwitchNext() {
        runAction(label: "NEXT 2.0", args: ["switch-next"])
    }

    @objc private func onFreshUpgradeTest() {
        startFeedProcessIfNeeded()
        runAction(label: "Resetting", args: ["switch-classic", "--fresh"], ensureFeed: true)
    }

    @objc private func onResetFresh() {
        runAction(label: "Resetting", args: ["reset-fresh"]) { [weak self] code, out, err in
            if code == 0 {
                self?.showAlert(title: "Fresh Upgrade State Ready", message: "Cleared onboarding.v2.finished and classic-migration ledger (your backup is preserved). Launch Classic and click cmux > Check for Updates… to test.", style: .informational)
            } else {
                self?.showAlert(title: "Reset Failed", message: err.isEmpty ? out : err, style: .warning)
            }
        }
    }

    @objc private func onVerify() {
        runAction(label: "Verifying", args: ["verify"]) { [weak self] code, out, err in
            let body = (out.isEmpty ? err : out).trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = body.count > 1800 ? String(body.prefix(1800)) + "\n… (truncated)" : body
            self?.showAlert(
                title: code == 0 ? "Migration Verification: PASS" : "Migration Verification: FAIL",
                message: preview.isEmpty ? "No output" : preview,
                style: code == 0 ? .informational : .warning,
                copyText: body
            )
        }
    }

    @objc private func onUseRealSession() {
        runAction(label: "Restoring", args: ["use-real-session"])
    }

    @objc private func onUseSeededSession() {
        runAction(label: "Seeding", args: ["seed"])
    }

    @objc private func onStartFeed() {
        startFeedProcessIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshStatusAsync(autoStartFeed: false)
        }
    }

    @objc private func onRestartFeed() {
        startFeedProcessIfNeeded(forceRestart: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshStatusAsync(autoStartFeed: false)
        }
    }

    @objc private func onStopFeed() {
        stopFeedProcess()
        refreshStatusAsync(autoStartFeed: false)
    }

    @objc private func onRestoreAndOpenReal() {
        stopFeedProcess()
        runAction(label: "Restoring", args: ["restore"]) { [weak self] code, out, err in
            if code == 0 {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-a", "/Applications/cmux.app"]
                try? proc.run()
            } else {
                self?.showAlert(title: "Restore Failed", message: err.isEmpty ? out : err, style: .warning)
            }
        }
    }

    @objc private func onQuit() {
        stopFeedProcess()
        NSApp.terminate(nil)
    }

    private func showAlert(title: String, message: String, style: NSAlert.Style, copyText: String? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if copyText != nil {
            alert.addButton(withTitle: "Copy Full Output")
        }
        let response = alert.runModal()
        if response == .alertSecondButtonReturn, let copyText {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copyText, forType: .string)
        }
    }
}

let config = LabConfig.parse(CommandLine.arguments)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = SwitcherDelegate(config: config)
app.delegate = delegate
app.run()
