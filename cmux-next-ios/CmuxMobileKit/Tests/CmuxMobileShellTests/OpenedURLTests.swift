import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileShell

/// What a URL the system hands the app opens: the Mac's invite QR opens Pair
/// Another Machine with its code filled in; links open as before. The Mac's old
/// pairing code for this phone (`cmux-next://pair?…`) opens nothing: a phone of
/// the Mac's account pairs by itself and the Mac allows it.
@Suite struct OpenedURLTests {
    func opened(_ text: String) -> OpenedURL? { URL(string: text).flatMap { OpenedURL(url: $0) } }

    @Test func theMacsInviteQROpensPairAnotherMachineWithTheCode() throws {
        let expected = try #require(MachineInvite(code: "ABCDE12345"))
        // The Camera or `onOpenURL`, and a universal link once cmux.com claims `/pair`.
        #expect(opened("https://cmux.com/pair?i=ABCDE12345") == .machineInvite(expected))
        // Normalized as the Mac and the backend read it.
        #expect(opened("https://cmux.com/pair?i=abcde-12345") == .machineInvite(expected))
        guard case .machineInvite(let invite) = opened("https://www.cmux.com/pair?i=abcde-i2345") else {
            Issue.record("not an invite")
            return
        }
        #expect(invite.display == "ABCDE-12345")
        #expect(invite.line == "cmux pair ABCDE-12345")
    }

    @Test func aServerCodeOpensNothing() {
        #expect(opened("https://cmux.com/pair?i=7KQ4M2XD") == nil)
        #expect(opened("https://cmux.com/pair?c=7KQ4M2XD#fp=47Z33QX1AJH62RKB") == nil)
    }

    @Test func linksStillOpenWhatTheyName() {
        let tab = "tab_0123456789abcdef0123456789abcdef"
        #expect(opened("cmux://tab/\(tab)") == .link(CmuxLink(.tab(tab))))
        #expect(opened("https://cmux.com/link/tab/\(tab)") == .link(CmuxLink(.tab(tab))))
        #expect(opened("https://cmux.com/terms-of-service") == nil)
    }

    /// DEBUG builds (every test run): `cmux-dev://switch` sets a developer switch, ahead of the
    /// cmux-link grammar that owns the rest of the `cmux-dev` scheme.
    @Test func aSwitchLinkSetsADeveloperSwitch() {
        #expect(opened("cmux-dev://switch?name=tabs.history&value=today") == .devSwitch(.set(name: "tabs.history", value: "today")))
        #expect(opened("cmux-dev://switch?name=tabs.history&reset=1") == .devSwitch(.reset(name: "tabs.history")))
        #expect(opened("cmux-dev://switch?reset=1") == .devSwitch(.resetAll))
        #expect(opened("cmux://switch?name=tabs.history&value=today") == nil)
        #expect(opened("cmux-dev://switch?name=tabs.history") == nil)
    }

    @Test func theMacsPairingCodeForThisPhoneOpensOnlyFromItsScheme() {
        let key = String(repeating: "A", count: 43)
        #expect(opened("cmux-next://pair?mac=m1&team=t1&name=Mac&t=0123456789abcdef&k=\(key)&e=9999999999") == nil)
    }

    @Test func classicAttachOnlyOffersHelpForThisInstallation() throws {
        for bundle in ["com.cmux.app", "com.cmux.app.beta", "dev.cmux.app.internal", "dev.cmux.mobile", "dev.cmux.mobile.fixture"] {
            for query in ["v=1&payload=fixture", "v=2&r=fixture", "v=3&i=fixture", "payload=%FF&payload=duplicate"] {
                let url = try #require(URL(string: "cmux-ios-\(bundle)://attach?\(query)"))
                #expect(OpenedURL(url: url, bundleID: bundle) == .legacyAttach)
                #expect(OpenedURL(url: url, bundleID: "dev.cmux.mobile.other") == nil)
                #expect(OpenedURL(url: url, bundleID: nil) == nil)
            }
        }
    }

    @Test func classicAttachRejectsOtherRoutesAndAuthorities() throws {
        for route in ["pair", "settings", "attach/path", "attach/", "user@attach", "attach:80",
                      "attach.example", "attach#fragment", "attach?i=fixture#fragment", "%61ttach"] {
            let url = try #require(URL(string: "cmux-ios-com.cmux.app://\(route)"))
            #expect(OpenedURL(url: url, bundleID: "com.cmux.app") == nil)
        }
    }
}
