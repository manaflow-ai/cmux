#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextRemote
import Foundation

/// `debug.machine_churn {machines?, flip?, spans?}` (machine-churn-bench.py): adds fixture SSH machines (``DaemonChurnFixture``, no link), flips
/// that many links in turn, and answers the sidebar rows passes (`sidebar.pass`) and their main-thread ms since the last read.
@MainActor
enum DebugMachineChurn {
    private static var machines: [SSHMachineSession] = [], flips = 0
    static func handle(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        for index in machines.count..<(machines.count + max(0, params["machines"]?.intValue ?? 0)) {
            guard let host = try? SSHHost(destination: SSHDestination(parsing: "bench@churn-\(index).invalid")).named("Churn \(index)") else { continue }
            let session = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"), paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-churn-\(index)")), environment: { [:] }, mainWork: services.mainWork)
            services.machines.add(session); DaemonChurnFixture.seed(session.daemon.store, index: index); machines.append(session)
        }
        for _ in 0..<max(0, params["flip"]?.intValue ?? 0) where !machines.isEmpty { DaemonChurnFixture.flip(machines[flips % machines.count].daemon.store, index: flips % machines.count); flips += 1 }
        guard params["spans"]?.boolValue == true else { return ["machines": JSONValue(machines.count), "flips": JSONValue(flips)] }
        let passes = BenchSpans.end().filter { $0.name == "sidebar.pass" }; BenchSpans.begin()
        return ["machines": JSONValue(machines.count), "flips": JSONValue(flips), "passes": JSONValue(passes.count), "pass_ms": .number(passes.reduce(0) { $0 + $1.milliseconds })]
    }
}
#endif
