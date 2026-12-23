package import CmuxNextActions
import Foundation

extension ClassicWindows {
    /// File > New Classic Window (`newClassicWindow`).
    package func bind(into registry: ActionRegistry) {
        registry.bindEffect("newClassicWindow", unavailable: { self.unavailableReason }, effect: { _ in
            if self.openAnotherWindow() { return .done }
            // action-wait-allow: the first window is Classic's own, and its program is not loaded yet; nothing local stands in for it
            return .waiting(.fileSystem) {
                await self.openWindow().map { ActionWorkFailure(refusal: .unavailable, reason: $0) }
            }
        })
        // A build without Classic (most dev builds) has no row for it.
        ActionTargetVisibility.hideFromMenus("newClassicWindow", in: registry) { !self.isBundled }
    }
}

/// Why no Classic window opened, in the person's language.
struct ClassicStrings {
    var notBundled: String { String(localized: "classic.failed.notBundled", defaultValue: "This build of cmux does not include cmux Classic.", bundle: .localizedModule) }
    var otherCopy: String { String(localized: "classic.failed.otherCopy", defaultValue: "Another copy of cmux is open. Quit it, then open cmux Classic here.", bundle: .localizedModule) }
    var didNotOpen: String { String(localized: "classic.failed.didNotOpen", defaultValue: "cmux Classic could not open. Quit cmux and try again.", bundle: .localizedModule) }
}
