package import CmuxNextActions
import Foundation

/// File > New Classic Window (`newClassicWindow`).
package struct ClassicWindowHandlers {
    package init() {}
    package static func bind(into registry: ActionRegistry, classic: ClassicWindows) {
        registry.bindEffect("newClassicWindow", unavailable: { classic.unavailableReason }, effect: { _ in
            if classic.openAnotherWindow() { return .done }
            // action-wait-allow: the first window is Classic's own, and its program is not loaded yet; nothing local stands in for it
            return .waiting(.fileSystem) {
                await classic.openWindow().map { ActionWorkFailure(refusal: .unavailable, reason: $0) }
            }
        })
        // A build without Classic (most dev builds) has no row for it.
        ActionTargetVisibility.hideFromMenus("newClassicWindow", in: registry) { !classic.isBundled }
    }
}

enum ClassicStrings {
    static var notBundled: String { String(localized: "classic.failed.notBundled", defaultValue: "This build of cmux does not include cmux Classic.", bundle: .localizedModule) }
    static var otherCopy: String { String(localized: "classic.failed.otherCopy", defaultValue: "Another copy of cmux is open. Quit it, then open cmux Classic here.", bundle: .localizedModule) }
    static var didNotOpen: String { String(localized: "classic.failed.didNotOpen", defaultValue: "cmux Classic could not open. Quit cmux and try again.", bundle: .localizedModule) }
}
