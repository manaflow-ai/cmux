import Foundation
import Testing
@testable import CmuxMobileModel

/// Settings > Terminal Size When Shared drew its choices ("Fit the Smallest Viewer", "Prefer This Mac"…),
/// the line under them, each device's name and the grid's reason as English Strings in every language.
/// They come from the Model catalog now (the four choices in the Mac's own words); English is unchanged.
@Suite struct TerminalSizingLocalizedTests {
    static let keys = [
        "mode.smallest", "mode.mac", "mode.latest", "mode.priority",
        "explain.smallest", "explain.mac", "explain.latest", "explain.priority", "notShowing",
        "reason.smallestNamed", "reason.smallest", "reason.largestNamed", "reason.largest", "reason.fixed", "reason.held",
        "reason.activeLastNamed", "reason.activeLast", "reason.firstInOrderNamed", "reason.firstInOrder", "reason.setByNamed",
        "device.thisMac", "device.thisIPhone", "device.thisIPad", "device.anotherMac", "device.anIPhone", "device.anIPad",
        "device.aTerminal", "device.another",
    ].map { "mobile.terminalSizing.\($0)" }

    @Test func englishIsUnchanged() {
        #expect(HostSizeMode.allCases.map(\.title) == ["Fit the Smallest Viewer", "Prefer This Mac", "Prefer the Active Device", "Priority Order"])
        #expect(HostSizeMode.latest.explanation == "The device you typed on or tapped last sets the size.")
    }

    @Test func everyLineIsTranslated() throws {
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(WorkspaceBulkClose.catalogBundle.path(forResource: language, ofType: "lproj"))
            let table = try #require(Bundle(path: path))
            for key in Self.keys {
                let line = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(line != "-" && line != key, "\(language) has no \(key)")
            }
        }
        let path = try #require(WorkspaceBulkClose.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        #expect(german.localizedString(forKey: "mobile.terminalSizing.mode.mac", value: "-", table: nil) == "Diesen Mac bevorzugen")
    }
}
