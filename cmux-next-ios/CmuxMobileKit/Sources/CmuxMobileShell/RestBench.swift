// DEBUG and Demo builds only (compiled out of Release): what the main thread runs while nothing on screen changes.
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileWorkspaces
import Darwin
import Foundation

/// `CMUX_MOBILE_REST_BENCH=all` (with `CMUX_MOBILE_STRESS_MOCK=N`): the app goes from screen to screen by
/// itself, rests on each, and says how much the main thread ran there. One launch, these phases:
///
/// - `chief`: the Chief tab at rest. `workspaces`: the Workspaces list at rest, then a minute-clock tick
///   (`ws-tick`) and rows of it changing (`ws-touch-other`).
/// - `chat`: the first stress workspace's agent chat, still. Then what a Mac does to a page at rest, each
///   as a few touches 1.5 s apart: `chat-touch-other` (another workspace's row changes), `chat-touch-row`
///   (the open workspace's own row), `chat-touch-mac` (the Mac is seen again), `chat-touch-link` (its link
///   line changes), `chat-touch-title` and `chat-touch-status` (a tab of the open workspace is retitled, or
///   its agent starts or stops working), `chat-tick` (the minute clock). Then `chat-busy` (the stress Macs change `CMUX_MOBILE_REST_BUSY_RATE` rows a second, 4) and
///   `chat-stream` (a turn streams in the chat).
/// - `leave`: back to the list; the 3 s after.
///
/// `CMUX_MOBILE_REST_BENCH=only:chat-busy` (or `only:chat-stream`, `only:chat`): that one phase for
/// `CMUX_MOBILE_REST_ONLY_S` seconds (30), for a sampler on the host (`sample PID`) to name the functions.
///
/// Each phase is one `RESTBENCH {json}` line in Documents/rest-bench.log. A window's line has the main
/// thread's CPU ms (its own clock, which a busy host does not move) over the window, each second's, and
/// the probes' counts (body passes of the Workspaces page, the tabs screen and the chat, inbox builds,
/// cells, reads of the Mac filter's stored choice). A touch phase's line has each touch's CPU: the main
/// thread's from the touch to 400 ms after it. The first line has the launch's (`sinceLaunchMainMs`).
/// The stall log (`CMUX_MOBILE_STALL_STACKS`) is stopped once the launch is over, so its pings are in no window.
@MainActor
private final class Tally {
    var scopeReads: Int
    init(scopeReads: Int) { self.scopeReads = scopeReads }
}

@MainActor
enum RestBench {
    static func runIfRequested(_ shell: ShellModel, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let asked = environment["CMUX_MOBILE_REST_BENCH"], asked == "all" || asked.hasPrefix("only:") else { return }
        let only = asked.hasPrefix("only:") ? String(asked.dropFirst(5)) : nil
        let onlySeconds = environment["CMUX_MOBILE_REST_ONLY_S"].flatMap(Int.init) ?? 30
        let busyRate = environment["CMUX_MOBILE_REST_BUSY_RATE"].flatMap(Double.init) ?? 4
        let main = pthread_mach_thread_np(pthread_self())
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appending(path: "rest-bench.log")
        if let file { try? Data().write(to: file) }
        let handle = file.flatMap { try? FileHandle(forWritingTo: $0) }
        func line(_ fields: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else { return }
            _ = try? handle?.seekToEnd()
            try? handle?.write(contentsOf: Data(("RESTBENCH " + text + "\n").utf8))
        }
        func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }
        func cpuMs() -> Double { PerfReader.threadSeconds(main) * 1000 }
        let tally = Tally(scopeReads: MacFilter.storedReads)
        func counts() -> [String: Int] {
            var all = ListApplyProbe.shared.takeCounts()
            let reads = MacFilter.storedReads
            if reads != tally.scopeReads { all["scope.read"] = reads - tally.scopeReads }
            tally.scopeReads = reads
            return all
        }
        func rest(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
        /// `seconds` at rest: the main thread's CPU over them and in each.
        func window(_ name: String, _ seconds: Int) async {
            _ = counts()
            let started = DispatchTime.now().uptimeNanoseconds
            let first = cpuMs()
            var last = first
            var each: [Double] = []
            for _ in 0..<seconds {
                await rest(1)
                let now = cpuMs()
                each.append(round2(now - last))
                last = now
            }
            line(["phase": "window", "name": name, "wallMs": round2(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000),
                  "cpuMs": round2(last - first), "each": each, "counts": counts()])
        }
        /// `times` touches 1.5 s apart: each one's CPU, from the touch to 400 ms after it.
        func touches(_ name: String, times: Int = 5, _ touch: () -> Void) async {
            _ = counts()
            var costs: [Double] = []
            for _ in 0..<times {
                await rest(1.1)
                let before = cpuMs()
                touch()
                await rest(0.4)
                costs.append(round2(cpuMs() - before))
            }
            line(["phase": "touch", "name": name, "costs": costs, "counts": counts()])
        }
        let store = shell.store
        func seeded() -> [Workspace] { store.workspaces.filter { StressMockPlan.isSeeded($0.id) } }
        func touchRow(open: Bool) {
            let openID = shell.workspacesPath.first?.id
            guard var row = open ? seeded().first(where: { $0.id == openID }) : seeded().last(where: { $0.id != openID }) else { return }
            row.lastActivityAt = Date()
            store.updateWorkspaces(macID: row.macID, rows: [row])
        }
        func touchMac() {
            guard let team = store.teams.firstIndex(where: { $0.id == store.activeTeamID }), !store.teams[team].macs.isEmpty else { return }
            store.teams[team].macs[0].lastSeenAt = Date()
        }
        /// The open workspace's last tab (another one than the chat's when it has two) changes as a Mac
        /// changes it: its title (a terminal's program retitles it), or its agent's status.
        func touchTab(title: Bool) {
            let openID = shell.workspacesPath.first?.id
            guard var row = seeded().first(where: { $0.id == openID }), !row.tabs.isEmpty else { return }
            let last = row.tabs.count - 1
            if title {
                row.tabs[last].title = row.tabs[last].title.hasSuffix(" ·") ? String(row.tabs[last].title.dropLast(2)) : row.tabs[last].title + " ·"
            } else {
                row.tabs[last].agentStatus = row.tabs[last].agentStatus == .working ? nil : .working
            }
            store.updateWorkspaces(macID: row.macID, rows: [row])
        }
        /// The Mac's link line changes (its round trip time, measured again).
        func touchLink() {
            guard let mac = store.activeTeam?.macs.first else { return }
            store.macLinkStatus[mac.id] = "Connected · \(Int.random(in: 20...60)) ms"
        }
        func stream(_ on: Bool) {
            NotificationCenter.default.post(name: StressCodexMac.streamNotification, object: nil, userInfo: ["on": on])
        }
        Task { @MainActor in
            ListApplyProbe.shared.tallying = true
            var chat: (workspace: Workspace, tabID: String)?
            for _ in 0..<200 {
                if StressCodexLink.isReady, var workspace = seeded().first, let tab = workspace.tabs.first(where: \.isAgent) {
                    // `CMUX_MOBILE_REST_TABS=2`: the workspace gets a second agent tab, so its page has
                    // the strip of tabs a real workspace's has.
                    if environment["CMUX_MOBILE_REST_TABS"] == "2", workspace.tabs.count == 1 {
                        var second = WorkspaceTab(id: tab.id + "-b", kind: .agent, title: "second", harness: tab.harness)
                        second.agentStatus = nil
                        workspace.tabs.append(second)
                        store.updateWorkspaces(macID: workspace.macID, rows: [workspace])
                    }
                    chat = (workspace, tab.id)
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            @MainActor func openChat() {
                guard let chat else { return }
                store.requestOpen(tabID: chat.tabID, in: chat.workspace.id)
                shell.tab = .workspaces
                shell.workspacesPath = [chat.workspace]
            }
            await rest(2)
            // The launch is over: its holds are in the stall log, and the log's pings stay out of the windows.
            PerfStallSampler.shared.stop()
            // Lane N (never-worse table): which arm this launch ran in (the samples' `zero.fixes` gauge) and every
            // stored switch the app sees.
            var storedSwitches: [String: String] = [:]
            for key in DevSwitches.storedKeys(in: .standard) { storedSwitches[key] = UserDefaults.standard.string(forKey: key) ?? "?" }
            line(["phase": "arm", "zeroFixes": ZeroTrial.fixesOn(), "stored": storedSwitches])
            line(["phase": "start", "asked": asked, "ready": chat != nil, "fix": environment["CMUX_MOBILE_REST_FIX"] ?? "",
                  "workspaces": store.workspaces.count, "sinceLaunchMainMs": round2(cpuMs()), "counts": counts()])
            if let only {
                if only.hasPrefix("chat") {
                    openChat()
                    await rest(8)
                }
                if only == "chat-busy" { StressMockFleet.shared.setRate(busyRate) }
                if only == "chat-stream" { stream(true) }
                await rest(3)
                line(["phase": "only-start", "name": only])
                await window(only, onlySeconds)
                line(["phase": "done"])
                return
            }
            await rest(4)
            await window("chief", 8)
            shell.tab = .workspaces
            await rest(4)
            await window("workspaces", 8)
            await touches("ws-tick", times: 3) { MinuteClock.shared.tickForBench() }
            await touches("ws-touch-other") { touchRow(open: false) }
            openChat()
            await rest(8)
            await window("chat", 10)
            await touches("chat-touch-other") { touchRow(open: false) }
            await touches("chat-touch-row") { touchRow(open: true) }
            await touches("chat-touch-mac") { touchMac() }
            await touches("chat-touch-link") { touchLink() }
            await touches("chat-touch-title") { touchTab(title: true) }
            await touches("chat-touch-status", times: 6) { touchTab(title: false) }
            await touches("chat-tick", times: 3) { MinuteClock.shared.tickForBench() }
            StressMockFleet.shared.setRate(busyRate)
            await rest(1)
            await window("chat-busy", 8)
            StressMockFleet.shared.setRate(0)
            await rest(1)
            stream(true)
            await rest(3)
            await window("chat-stream", 10)
            stream(false)
            await rest(4)
            let before = cpuMs()
            _ = counts()
            shell.workspacesPath = []
            await rest(3)
            line(["phase": "leave", "cpuMs": round2(cpuMs() - before), "counts": counts()])
            line(["phase": "done"])
        }
    }
}
#endif
