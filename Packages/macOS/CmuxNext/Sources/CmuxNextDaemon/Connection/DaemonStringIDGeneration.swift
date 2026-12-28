import Foundation
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextWakeups
#endif

extension DaemonStringID where Kind == StringIDKind.WorkspaceKey {
    /// A fresh key in the daemon's canonical form; derived from the running
    /// action's idempotency key when there is one (`DaemonCommandScope`).
    public static func generate() -> Self {
        let uuid = DaemonCommandScope.current?.nextDerivedUUID("workspace-key") ?? UUID()
        return Self(rawValue: DaemonUTF8Formatters.uuidLowercase(uuid))
    }
}

extension DaemonStringID where Kind == StringIDKind.Terminal {
    /// A caller-reserved id for `create-terminal` (canonical 32-character UUID).
    public static func generate() -> Self {
        let uuid = DaemonCommandScope.current?.nextDerivedUUID("terminal-id") ?? UUID()
        let id = Self(rawValue: DaemonUTF8Formatters.uuidCompactHex(uuid))
        #if DEBUG || CMUX_BENCH_HOOKS
        // The first id minted after a traced new terminal action keys its trace.
        if NewTerminalTrace.shared.isArmed { NewTerminalTrace.shared.bind(terminal: id.rawValue) }
        #endif
        return id
    }
}
