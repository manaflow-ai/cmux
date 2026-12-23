package import CmuxNextActions
import Foundation

/// File > New Classic Window (`newClassicWindow`).
package enum ClassicWindowHandlers {
    package static func bind(into registry: ActionRegistry, classic: ClassicWindows) {
        registry.bind("newClassicWindow", unavailable: { classic.unavailableReason }, invoke: { [weak registry] _ in
            guard let registry else { return }
            let work = Task { await classic.openWindow() }
            // task-owner: a palette or menu run nobody waits on shows a refusal; a CLI run returns it.
            if registry.isCapturingWork {
                registry.track(Task { await work.value.map { ActionWorkFailure(refusal: .unavailable, reason: $0) } })
            } else {
                Task { [weak registry] in if let why = await work.value { registry?.refuse(why) } }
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
