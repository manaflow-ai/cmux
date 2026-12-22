public import CmuxNextAgentPane
public import CmuxNextCloud
public import CmuxNextCompat
import CmuxNextDaemon
public import CmuxNextDaemonService
public import Foundation
public import Observation

extension AgentPaneCloudMachines.Plan {
    /// Classic billing identifiers (CloudPlanName). NEXT subscriptions do not grant classic access.
    public nonisolated var includesClassicCloud: Bool {
        guard state == .active, let id else { return false }
        return ["go", "pro", "max", "team", "founders"].contains(id.lowercased())
    }
}

/// The classic sidebar follows the account's plan reads, independently of any open composer.
@MainActor @Observable
public final class CloudClassicAppWiring {
    public private(set) var sessions = KeyedList<ClassicCloudMachineSession>()
    /// Whether the signed-in account has a paid Classic Cloud entitlement.
    /// This is separate from the VM list so the affordance remains visible when the
    /// account currently has no machines.
    public private(set) var isClassicEntitled = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var auth: CloudAuth?
    @ObservationIgnored private var makeSession: ((CloudClassicVMs.VM) -> ClassicCloudMachineSession)?
    @ObservationIgnored private var removed: ((DaemonService) -> Void)?
    @ObservationIgnored private var account: String?

    public init() {}

    public func configure(auth: CloudAuth, binary: URL?, pathsRoot: URL, deviceName: String,
                          deviceFingerprint: @escaping @Sendable () async throws -> String,
                          makeDaemon: @escaping (String) -> DaemonService, removed: @escaping (DaemonService) -> Void) {
        guard let binary else { return }
        self.auth = auth
        self.removed = removed
        let vms = CloudClassicVMs(auth: auth, configuration: auth.configuration)
        makeSession = { vm in
            ClassicCloudMachineSession(vm: vm, vms: vms, binary: binary, pathsRoot: pathsRoot, daemon: makeDaemon(vm.id),
                                       deviceFingerprint: deviceFingerprint, deviceName: deviceName)
        }
    }

    public func refresh(plan: AgentPaneCloudMachines.Plan, op: @escaping CloudAppOp) {
        guard let auth, let scope = auth.accountKey else { clear(); return }
        if scope != account { clear(); account = scope }
        isClassicEntitled = plan.includesClassicCloud
        guard isClassicEntitled else { clear(); return }
        refreshTask?.cancel()
        let vms = CloudClassicVMs(auth: auth, configuration: auth.configuration)
        // task-owner: this inventory; a newer plan, account change or sign-out cancels the read.
        refreshTask = Task { [weak self] in
            guard let listed = try? await vms.list() else { return }
            guard !Task.isCancelled, auth.accountKey == scope else { return }
            // Classic Cloud remains independently usable after a NEXT migration. Keep every
            // Classic VM in the sidebar. Migration is a separate NEXT concern.
            self?.replace(with: listed)
        }
    }

    public func clear() {
        refreshTask?.cancel()
        refreshTask = nil
        account = nil
        isClassicEntitled = false
        replace(with: [])
    }

    private func replace(with listed: [CloudClassicVMs.VM]) {
        var next = KeyedList<ClassicCloudMachineSession>()
        for vm in listed where !next.contains(key: vm.id) {
            guard let session = sessions[key: vm.id] ?? makeSession?(vm) else { continue }
            session.update(vm)
            next.append(session, key: vm.id)
        }
        let expired = sessions.filter { !next.contains(key: $0.machineID) }
        sessions = next
        for session in expired {
            session.close()
            removed?(session.daemon)
        }
    }
}
