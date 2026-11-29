import CmuxNextCloud
import CmuxNextDaemon

extension CloudService {
    /// The session for `machineID`, confirmed by the machine's own record when the app does not hold or
    /// list it: the app's machines are whatever its last list showed, and just after a relaunch that list
    /// may not have loaded, or may have left out a machine that runs (2026-11-29: the app refused a send
    /// to a running machine as "No Cloud machine has the id" seven seconds after it relaunched). So this
    /// waits for the first list, then reads the record (``confirmRecord(_:)``); nil only when the platform
    /// says the machine is gone or its record cannot be read. Every path that would refuse a named machine
    /// (a send, a start, a move, a bring back, an effect handler) asks this first. `listed`: the session must
    /// also be on this account's list (``listedMachineIDs``), as a send's and a start's are.
    func confirmedSession(_ machineID: String, listed: Bool = false) async -> CloudMachineSession? {
        if case .held(let session) = await confirmedLookup(machineID, listed: listed) { return session }
        return nil
    }

    /// What ``confirmedSession(_:listed:)`` found: the session, or why there is none (the platform says the
    /// machine is gone, or its record could not be read), so a refusal never calls an unread machine deleted.
    enum ConfirmedLookup {
        case held(CloudMachineSession)
        case gone
        case unread(String)
    }

    func confirmedLookup(_ machineID: String, listed: Bool = false) async -> ConfirmedLookup {
        let held = { [weak self] () -> CloudMachineSession? in
            guard let self, let session = machines.session(machineID), !listed || listedMachineIDs.contains(machineID) else { return nil }
            return session
        }
        if let session = held() { return .held(session) }
        await CloudWait.firstList(loaded: { [weak self] in self?.hasLoadedCurrentMachines ?? true },
                                  signedIn: { [weak self] in self?.isSignedIn ?? false }, read: { [weak self] in _ = await self?.refresh() })
        if let session = held() { return .held(session) }
        switch await confirmRecord(machineID) {
        case .live: return held().map(ConfirmedLookup.held) ?? .gone
        case .gone: return .gone
        case .unread(let reason): return .unread(reason)
        }
    }
}
