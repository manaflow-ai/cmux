import CmuxNextCompat
@testable import CmuxNextRemoteLayerPane
import Darwin
import Testing

/// What cmux asks `posix_spawn` for when it starts a helper (``RemoteLayerHelperLauncher/spawn(executable:arguments:socket:environment:)``).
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
}
