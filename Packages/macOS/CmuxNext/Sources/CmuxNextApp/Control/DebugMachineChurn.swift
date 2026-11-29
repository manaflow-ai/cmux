#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextRemote
import Foundation

/// `debug.machine_churn {machines?, flip?, from?, spans?}`: ``DaemonChurnFixture``'s fixture SSH machines (no link) and their rows passes.
@MainActor
enum DebugMachineChurn {
    static func handle(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        let fixture = { services.machines.ssh.filter { $0.daemon.store.registryID?.hasPrefix("s-churn-") == true } }, seeded = fixture().count
        for index in seeded..<(seeded + max(0, params["machines"]?.intValue ?? 0)) {
            guard let host = try? SSHHost(destination: SSHDestination(parsing: "bench@churn-\(index).invalid")).named("Churn \(index)") else { continue }
            let session = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"), paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-churn-\(index)")), environment: { [:] }, mainWork: services.mainWork)
            services.machines.add(session); DaemonChurnFixture.seed(session.daemon.store, index: index)
        }
        let machines = fixture(), from = params["from"]?.intValue ?? 0
        for step in 0..<max(0, params["flip"]?.intValue ?? 0) where !machines.isEmpty { DaemonChurnFixture.flip(machines[(from + step) % machines.count].daemon.store, index: (from + step) % machines.count) }
        guard params["spans"]?.boolValue == true else { return ["machines": JSONValue(machines.count)] }
        let passes = BenchSpans.end().filter { $0.name == "sidebar.pass" }; BenchSpans.begin()
        return ["machines": JSONValue(machines.count), "passes": JSONValue(passes.count), "pass_ms": .number(passes.reduce(0) { $0 + $1.milliseconds })]
    }
}
#endif
