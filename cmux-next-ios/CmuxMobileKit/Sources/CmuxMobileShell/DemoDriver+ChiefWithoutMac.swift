#if os(iOS) && DEBUG
import CmuxMobileChief
import Foundation

/// `-cmux-mobile-demo chief-*`: the Chief tab with no link to Chief's Mac (ChiefWithoutMacUITests).
/// - `chief-kept-no-mac`: the phone keeps the conversation's newest messages: they show, and
///   nothing is said about the connection;
/// - `chief-nothing-kept-no-mac`: the phone keeps none of the conversation: it waits for the Mac
///   with its spinner and the header's "Connecting…" line.
///
/// The Mac carries no person's name.
extension DemoDriver {
    nonisolated static let chiefWithoutMacNames: Set<String> = ["chief-kept-no-mac", "chief-nothing-kept-no-mac"]

    func chiefWithoutMac(_ name: String) async {
        ChiefSources.shared.mac.showDemoWithoutMac(mac: "demo-\(name)", macName: "Mac Studio", kept: name == "chief-kept-no-mac")
        shell.tab = .chief
    }
}
#endif
