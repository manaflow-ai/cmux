@testable import CmuxNextCompat
import Testing

/// This Mac's shown name (machine identity): a computer name macOS made up names the hardware, so
/// Macs that kept it look alike ("cmux's MacBook Pro (3)"); `displayName` then shows the host name.
struct MacNameTests {
    @Test(arguments: [
        "cmux's MacBook Pro (3)", "Leo’s MacBook Air", "Leos-Mac-mini-2", "iMac", "Leo's Mac", "Mac-Studio",
    ])
    func defaultNamesNameTheHardware(_ name: String) {
        #expect(MacName.isDefaultName(name))
    }

    @Test(arguments: ["cosmic-gray", "air-blue", "Huge Blue", "big-red", "build-mini", "ops-mac", "Primacy", "macproxy"])
    func ownNamesAreKept(_ name: String) {
        #expect(!MacName.isDefaultName(name))
    }
}

/// cmux#82714: macOS appends " (3)" to the computer name when another device on the network claimed it,
/// and keeps it after the clash is gone; the machine picker showed "cmux's MacBook Pro (3)". This Mac's
/// name drops that counter, and keeps a name that has no counter or is only one.
struct MacNameConflictCounterTests {
    @Test(arguments: [
        ("cmux’s MacBook Pro (3)", "cmux’s MacBook Pro"), ("Leo's Mac (12)", "Leo's Mac"), ("studio (2) ", "studio"),
        ("cosmic-gray", "cosmic-gray"), ("Build (old) box", "Build (old) box"), ("Mac(3)", "Mac(3)"), ("(3)", "(3)"),
    ])
    func theClashCounterIsDropped(_ name: String, _ shown: String) {
        #expect(MacName.withoutConflictCounter(name) == shown)
    }

    @Test func theComputerNameHasNoClashCounter() async {
        let name = await MacName().computerName()
        #expect(MacName.withoutConflictCounter(name) == name)
    }
}

/// The host name in this Mac's identity is the local host name its owner set (Sharing), not the
/// kernel's, which DHCP or reverse DNS renames ("dhcp-10-0-1-5"); the kernel's is the fallback.
struct MacNameHostTests {
    @Test func localHostNameBeatsTheKernelName() {
        #expect(MacName.hostName(localHost: "cosmic-gray", kernel: "dhcp-10-0-1-5") == "cosmic-gray")
        #expect(MacName.displayName(computer: "Leo's MacBook Pro (3)", localHost: "cosmic-gray", kernel: "dhcp-10-0-1-5")
            == "cosmic-gray")
    }

    @Test(arguments: [nil, "", "  "] as [String?])
    func kernelNameWhenNoLocalHostName(_ localHost: String?) {
        #expect(MacName.hostName(localHost: localHost, kernel: "cosmic-gray") == "cosmic-gray")
    }

    /// The synchronous `hostName()` (tab badges, terminal moves on the main actor) answers from the
    /// read made off the main actor, never its own configd call.
    @Test func syncHostNameAnswersFromTheOffMainRead() async {
        let local = await MacName.localHostName()
        #expect(MacName().hostName() == MacName.hostName(localHost: local, kernel: MacName().kernelHostName()))
    }
}

/// A run under PR capture (`CMUX_CAPTURE_SHELL_HOME`, a capture slot's neutral shell home, an existing
/// folder) names the showcase Mac wherever it gives this Mac's name, never the capture host's: the privacy
/// check refuses every still that shows it. A person's run, or a stale or invalid variable (relative, or no
/// such folder), keeps the real name, by the same check `AppEnvironment.captureShellHome` makes.
struct MacNameCaptureTests {
    private static let folder = { (path: String) in path == "/lease/home" }

    @Test func aCaptureSlotNamesTheShowcaseMac() {
        #expect(MacName.captureOverride(environment: ["CMUX_CAPTURE_SHELL_HOME": "/lease/home"], isFolder: Self.folder)
            == MacName.captureName)
        #expect(MacName.captureName == "Studio Mac")
    }

    @Test(arguments: [[:], ["CMUX_CAPTURE_SHELL_HOME": ""], ["CMUX_CAPTURE_SHELL_HOME": "lease/home"],
                      ["CMUX_CAPTURE_SHELL_HOME": "/missing"]] as [[String: String]])
    func aPersonsRunOrAStaleVariableKeepsThisMacsName(_ environment: [String: String]) {
        #expect(MacName.captureOverride(environment: environment, isFolder: Self.folder) == nil)
        #expect(MacName.captureShellHome(environment, isFolder: Self.folder) == nil)
    }

    @Test func theLinkDeviceNameUnderCaptureNamesTheShowcaseMac() {
        #expect(MacName.linkDeviceName(host: MacName.captureName) == "cmux-studio-mac")
        #expect(MacName.linkDeviceName(host: "") == "cmux-mac")
    }
}
