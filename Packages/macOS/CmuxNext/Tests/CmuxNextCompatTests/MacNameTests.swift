#if canImport(SystemConfiguration)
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

    @Test(arguments: ["studio-gray", "sky-blue", "Silver Birch", "my-vm", "build-mini", "ops-mac", "Primacy", "macproxy"])
    func ownNamesAreKept(_ name: String) {
        #expect(!MacName.isDefaultName(name))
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

import Foundation

struct MacNameRuntimeParityTests {
    @Test func isDefaultNameMatchesReferenceRegexAcrossEdgeCases() throws {
        let regexes = try [
            #"\b(?:MacBook|Mac[ -]?mini|Mac[ -]?Studio|Mac[ -]?Pro|iMac)\b"#,
            #"['’]s Mac(?: \(\d+\))?$"#,
        ].map { try NSRegularExpression(pattern: $0, options: .caseInsensitive) }
        func ref(_ s: String) -> Bool {
            let full = NSRange(s.startIndex..., in: s)
            return regexes.contains { $0.firstMatch(in: s, range: full) != nil }
        }
        let samples = [
            "", "Mac", "iMac", "IMAC", "imac1", "1iMac", "my-iMac", "my_iMac",
            "MacBook", "macbook", "MacBook Pro", "Leo's MacBook Air (2)", "my_MacBook", "my-MacBook",
            "Mac mini", "Mac-mini", "Macmini", "MAC MINI", "Leos-Mac-mini-2", "build-mini",
            "Mac Studio", "Mac-Studio", "MacStudio", "studio-gray",
            "Mac Pro", "Mac-Pro", "MacPro", "macproxy", "Primacy",
            "Leo's Mac", "Leo’s Mac", "Leo's Mac (3)", "Leo’s Mac (42)", "Leo's Mac (0)",
            "Leo's Mac\n", "Leo's Mac\n\n", "Leo's Mac (12)\n", "Leo's Mac ()", "Leo's Mac (a)",
            "üMacBook", "MacBookü", "café's Mac", "café’s Mac (9)", "a's mac", "'s Mac",
            "x's Mac (١)", "foo Mac  Pro", "foo Mac--mini",
        ]
        for s in samples {
            #expect(MacName.isDefaultName(s) == ref(s), "mismatch for \(s.debugDescription)")
        }
    }

    @Test func linkDeviceNameAndHostNameParity() {
        let hosts = ["", "Studio Mac", "My_Host.local", String(repeating: "Ab1!", count: 20), "café-MAC", "a/b:c@d"]
        for h in hosts {
            let base = h.isEmpty ? "mac" : h
            let expected = "cmux-" + String(String(base.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }).prefix(40))
            #expect(MacName.linkDeviceName(host: h) == expected, "linkDeviceName mismatch for \(h)")
        }
        for local in [nil, "", "  \t\n ", "  test-host-1 \r\n", "\u{00A0}studio\u{00A0}"] as [String?] {
            let trimmed = local?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let expected = trimmed.isEmpty ? "fallback" : trimmed
            #expect(MacName.hostName(localHost: local, kernel: "fallback") == expected)
        }
    }
}

#endif
