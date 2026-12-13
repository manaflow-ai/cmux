#if os(iOS) && DEBUG
import CmuxMobileChief
import Foundation

/// `-cmux-mobile-demo chief-*`: the Chief tab with no link to Chief's Mac (ChiefNotConnectedUITests).
/// - `chief-not-connected`: the phone keeps none of the conversation: its place says "Not
///   Connected to Mac Studio" (``ChiefNotConnected``);
/// - `chief-not-connected-unnamed`: the same for a Mac the phone knows no name of;
/// - `chief-kept-no-mac`: the phone keeps the conversation's newest messages: they show, and
///   nothing is said about the connection.
///
/// The Mac carries no person's name.
extension DemoDriver {
    nonisolated static let chiefNotConnectedNames: Set<String> = ["chief-not-connected", "chief-not-connected-unnamed", "chief-kept-no-mac"]

    func chiefNotConnected(_ name: String) async {
        ChiefSources.shared.mac.showDemoWithoutMac(
            mac: "demo-\(name)", macName: name == "chief-not-connected-unnamed" ? nil : "Mac Studio",
            kept: name == "chief-kept-no-mac")
        shell.tab = .chief
    }
}
#endif
