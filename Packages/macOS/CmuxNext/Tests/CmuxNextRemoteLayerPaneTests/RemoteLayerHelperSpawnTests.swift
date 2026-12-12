import CmuxNextCompat
@testable import CmuxNextRemoteLayerPane
import Darwin
import Testing

/// What cmux asks `posix_spawn` for when it starts a helper (``RemoteLayerHelperLauncher/spawn(executable:arguments:socket:environment:)``),
/// and the environment it gives it (``RemoteLayerHelperLauncher/helperEnvironment(from:)``).
@Suite
nonisolated struct RemoteLayerHelperSpawnTests {
    /// Whether `attributes` disclaim responsibility for the child (libsystem's `responsibility_spawnattrs_getdisclaim`,
    /// not in the SDK's headers); false when they do not, or libsystem cannot say.
    static func disclaimsResponsibility(_ attributes: UnsafePointer<posix_spawnattr_t?>) -> Bool {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_getdisclaim") else { return false }
        let get = unsafeBitCast(symbol, to: (@convention(c) (UnsafePointer<posix_spawnattr_t?>, UnsafeMutablePointer<Bool>) -> Int32).self)
        var disclaimed = false
        return get(attributes, &disclaimed) == 0 && disclaimed
    }

    @Test func aHelperStartsWithResponsibilityDisclaimedInItsOwnProcessGroup() throws {
        let spawn = RemoteLayerHelperLauncher.spawn(executable: "/bin/sleep", arguments: ["30"], socket: 9, environment: [:])
        #expect(spawn.descriptors == [0: .nullInput, 1: .inherit, 2: .inherit, 3: .copy(9)])
        #expect(spawn.ownProcessGroup)
        let (disclaimed, flags) = try spawn.withAttributes { attributes in
            var flags: Int16 = 0
            posix_spawnattr_getflags(attributes, &flags)
            return (Self.disclaimsResponsibility(attributes), Int32(flags))
        }
        #expect(disclaimed)
        #expect(flags & POSIX_SPAWN_CLOEXEC_DEFAULT != 0)
        #expect(flags & POSIX_SPAWN_SETPGROUP != 0)
    }

    @Test func aHelpersEnvironmentIsTheAllowlistAndItsSocket() {
        let allowed = [
            "PATH": "/usr/bin:/bin", "HOME": "/Users/person", "USER": "person", "LOGNAME": "person", "SHELL": "/bin/zsh",
            "TMPDIR": "/var/folders/xy/T/", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "LC_CTYPE": "UTF-8",
            "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0",
        ]
        // cmux's own variables (where its secrets, config and sockets are) and what the shell that started it exported.
        let withheld = [
            "CMUX_SECRETS_FILE": "/Users/person/.config/cmux/secrets.json", "CMUX_CONFIG": "/Users/person/.config/cmux/cmux.json",
            "CMUX_SOCKET_PATH": "/Users/person/Library/Application Support/cmux/cmux.sock", "CMUX_TAG": "dev",
            "CMUX_REMOTE_LAYER_LISTEN": "/tmp/helper.sock", "CMUX_REMOTE_LAYER_FD": "7",
            "GITHUB_TOKEN": "test-token", "OPENAI_API_KEY": "test-key", "AWS_SECRET_ACCESS_KEY": "test-secret",
            "SSH_AUTH_SOCK": "/tmp/agent.sock", "DYLD_INSERT_LIBRARIES": "/tmp/inject.dylib", "LCX": "not a locale category",
        ]
        let helper = RemoteLayerHelperLauncher.helperEnvironment(from: allowed.merging(withheld) { mine, _ in mine })
        #expect(helper == allowed.merging(["CMUX_REMOTE_LAYER_FD": "3"]) { mine, _ in mine })
    }
}
