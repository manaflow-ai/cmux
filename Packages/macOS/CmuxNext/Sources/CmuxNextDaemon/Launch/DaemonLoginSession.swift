package import Darwin
import Security

/// Read only the GUI session of an identified local process. An audit ID on its
/// own cannot distinguish an old graphical login from a live SSH login.
package nonisolated enum DaemonLoginSession {
    static func graphics(_ requested: UInt32) -> UInt32? {
        var id = SecuritySessionId()
        var attributes = SessionAttributeBits()
        guard SessionGetInfo(requested, &id, &attributes) == errSecSuccess,
              attributes.contains(.sessionHasGraphicAccess),
              !attributes.contains(.sessionIsRemote), !attributes.contains(.sessionIsRoot),
              requested == .max || id == requested else { return nil }
        return id
    }

    package static func outlived(app: UInt32?, owner: UInt32?) -> Bool {
        guard let app, let owner else { return false }
        return DaemonLaunchRules.call("outlived_login", ["app": app, "owner": owner]) as? Bool == true
    }

    package static func outlived(pid: Int32) -> Bool {
        confirmedMismatch(pid: pid) == true
    }

    /// nil keeps an SSH or unknown host distinct from a verified current GUI host.
    package static func confirmedMismatch(pid: Int32) -> Bool? {
        guard let token = auditToken(pid: pid) else { return nil }
        return confirmedMismatch(pid: pid, token: token, uid: geteuid(), lookup: graphics)
    }

    static func confirmedMismatch(pid: Int32, token: audit_token_t, uid: UInt32,
                                  lookup: (UInt32) -> UInt32?) -> Bool? {
        let session = token.val.6
        guard pid > 1, token.val.5 == UInt32(pid), token.val.1 == uid,
              session != 0, session < UInt32.max - 1, lookup(session) == session,
              let app = lookup(.max), app != 0, app < UInt32.max - 1 else { return nil }
        return outlived(app: app, owner: session)
    }

    package static func auditToken(pid: Int32) -> audit_token_t? {
        guard pid > 1 else { return nil }
        var name = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, name) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let expected = count
        let read = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard read == KERN_SUCCESS, count == expected, token.val.5 == UInt32(pid) else { return nil }
        return token
    }
}

extension DaemonLauncher {
    /// Scope the probe to this launcher's bundled owner. A custom binary or
    /// another named session may intentionally run outside this app's login.
    package func needsLoginHandoff(_ identity: DaemonIdentity,
                                   probe: (Int32) -> Bool = DaemonLoginSession.outlived(pid:)) -> Bool {
        configuration.binaryIsBundled && !configuration.attachOnly && identity.session == configuration.session
            && identity.pid > 1 && probe(identity.pid)
    }
}
