public import Darwin
import Foundation

/// What a helper the launcher starts or reaches may use of cmux itself (``RemoteLayerHelperStanding``).
nonisolated extension RemoteLayerHelperLauncher {
    /// What `read` may use of cmux itself (``RemoteLayerHelperStanding``). `launched`: cmux starts or started it.
    func standing(_ read: Result<RemoteLayerCode, RemoteLayerSignatureProblem>?, launched: Bool) -> RemoteLayerHelperStanding {
        guard !diagnosing, let approvals, case .success(let code)? = read else { return RemoteLayerHelperStanding() }
        if ownCode.owns(code, launched: launched) { return launched ? .own(code) : RemoteLayerHelperStanding() }
        return .of(code, verdict: approvals.verdict(for: code))
    }

    /// Tells the terminal daemon the helper's level, and gives where cmux is when it has one.
    func handOver(_ standing: RemoteLayerHelperStanding, pid: pid_t = 0) async -> RemoteLayerCmuxFacts? {
        guard let id = standing.id, let handover = running.handover else { return nil }
        return await handover.facts(id, standing.name, standing.helper?.access, pid)
    }

    @concurrent
    public func standing(of pid: pid_t) async -> (RemoteLayerHelperStanding, RemoteLayerCmuxFacts?) {
        guard running.current.contains(pid) else { return (RemoteLayerHelperStanding(), nil) }
        let allowed = standing(RemoteLayerCode.process(pid), launched: true)
        // The socket first: a level taken away is gone before anything else hears of it.
        running.set(allowed.helper, for: pid)
        return (allowed, await handOver(allowed, pid: pid))
    }
}
