// DEBUG and Demo builds only (compiled out of Release): what the main thread runs while nothing changes.
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import Darwin
import Foundation

/// `CMUX_MOBILE_REST_BENCH=chat|workspaces|chief` (with `CMUX_MOBILE_STRESS_MOCK=N`): the app goes to
/// one screen by itself and then does nothing, and this says how much the main thread ran there.
///
/// - `chat`: the first stress workspace's agent chat, opened as `CMUX_MOBILE_CHAT_BENCH` opens it
///   (with `CMUX_MOBILE_STRESS_STREAM=1` a turn streams in it the whole time; with `0` it is still).
/// - `workspaces`: the Workspaces list. `chief`: the Chief tab.
///
/// After `CMUX_MOBILE_REST_SETTLE` seconds (15) it reads the main thread's CPU clock once a second
/// for `CMUX_MOBILE_REST_WINDOWS` (6) windows of `CMUX_MOBILE_REST_SECONDS` (10) each, then, from a
/// chat, goes back to the list and reads the 3 s after (`CMUX_MOBILE_REST_LEAVE=0`: stays). Each
/// is one `RESTBENCH {json}` line in Documents/rest-bench.log: the window's CPU ms, each second's,
/// the process's, and the list probe's counts (body passes of the Workspaces page and its views,
/// inbox builds, cells). The measure is the thread's own CPU clock, which a busy host does not
/// move; its own cost is one wake a second. A sampler on the host (`sample PID`) names the functions.
@MainActor
enum RestBench {
    static func runIfRequested(_ shell: ShellModel, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let state = environment["CMUX_MOBILE_REST_BENCH"], ["chat", "workspaces", "chief"].contains(state) else { return }
        let settle = environment["CMUX_MOBILE_REST_SETTLE"].flatMap(Double.init) ?? 15
        let windows = environment["CMUX_MOBILE_REST_WINDOWS"].flatMap(Int.init) ?? 6
        let seconds = environment["CMUX_MOBILE_REST_SECONDS"].flatMap(Int.init) ?? 10
        let leaves = state == "chat" && environment["CMUX_MOBILE_REST_LEAVE"] != "0"
        let main = pthread_mach_thread_np(pthread_self())
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appending(path: "rest-bench.log")
        if let file { try? Data().write(to: file) }
        let handle = file.flatMap { try? FileHandle(forWritingTo: $0) }
        func line(_ fields: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else { return }
            _ = try? handle?.seekToEnd()
            try? handle?.write(contentsOf: Data(("RESTBENCH " + text + "\n").utf8))
            NSLog("%@", "RESTBENCH " + text)
        }
        func processMs() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return (Double(usage.ru_utime.tv_sec) + Double(usage.ru_stime.tv_sec)) * 1000
                + (Double(usage.ru_utime.tv_usec) + Double(usage.ru_stime.tv_usec)) / 1000
        }
        func round1(_ value: Double) -> Double { (value * 100).rounded() / 100 }
        Task { @MainActor in
            ListApplyProbe.shared.tallying = true
            var opened = state != "chat"
            for _ in 0..<200 {
                if StressCodexLink.isReady, let workspace = shell.store.workspaces.first(where: { StressMockPlan.isSeeded($0.id) }),
                   let tab = workspace.tabs.first(where: \.isAgent) {
                    switch state {
                    case "chat":
                        shell.store.requestOpen(tabID: tab.id, in: workspace.id)
                        shell.tab = .workspaces
                        shell.workspacesPath = [workspace]
                        opened = true
                    case "chief": shell.tab = .chief
                    default: shell.tab = .workspaces
                    }
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            line(["phase": "start", "state": state, "opened": opened, "settle": settle, "windows": windows, "seconds": seconds,
                  "fix": environment["CMUX_MOBILE_REST_FIX"] ?? "", "stream": environment["CMUX_MOBILE_STRESS_STREAM"] ?? "",
                  "workspaces": shell.store.workspaces.count, "sinceLaunchMainMs": round1(PerfReader.threadSeconds(main) * 1000)])
            try? await Task.sleep(for: .seconds(settle))
            line(["phase": "settled", "sinceLaunchMainMs": round1(PerfReader.threadSeconds(main) * 1000),
                  "counts": ListApplyProbe.shared.takeCounts()])
            for window in 0..<windows {
                let started = DispatchTime.now().uptimeNanoseconds
                let first = PerfReader.threadSeconds(main)
                let process = processMs()
                var last = first
                var each: [Double] = []
                for _ in 0..<seconds {
                    try? await Task.sleep(for: .seconds(1))
                    let now = PerfReader.threadSeconds(main)
                    each.append(round1((now - last) * 1000))
                    last = now
                }
                line(["phase": "window", "state": state, "i": window, "wallMs": round1(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000),
                      "cpuMs": round1((last - first) * 1000), "maxSecondMs": each.max() ?? 0, "each": each,
                      "processMs": round1(processMs() - process), "counts": ListApplyProbe.shared.takeCounts()])
            }
            if leaves {
                let first = PerfReader.threadSeconds(main)
                shell.workspacesPath = []
                var each: [Double] = []
                var last = first
                for _ in 0..<12 {
                    try? await Task.sleep(for: .milliseconds(250))
                    let now = PerfReader.threadSeconds(main)
                    each.append(round1((now - last) * 1000))
                    last = now
                }
                line(["phase": "leave", "cpuMs": round1((last - first) * 1000), "each": each, "counts": ListApplyProbe.shared.takeCounts()])
            }
            line(["phase": "done"])
        }
    }
}
#endif
