public import AppKit; public import CmuxNextSettings
import CmuxNextDesign

extension PageCallContext {
    /// SECURITY: this call counts only when the person's own click or key in `page` backs it: a gesture
    /// came with it, and `backs` (the HID system's input, the app's `PersonInputLedger`) says that gesture
    /// was the person's, never a click or key another process posted (a Computer Use agent driving cmux).
    /// `claim`, when given, spends the gesture once. Otherwise throws `refusal`.
    @MainActor public func requirePerson(on page: String, backs: (@MainActor (TimeInterval) -> Bool)?, refusal: PageError,
                                         claim: (@MainActor (TimeInterval) -> Bool)? = nil) throws {
        guard self.page == page, userGesture, let event = gestureEvent, backs?(event) == true,
              claim?(event) ?? true else { throw refusal }
    }

    /// SECURITY: a change to `settings` (nil: every setting) needs the person at this Mac when one is a security
    /// setting: their own click or key in `page`, else Touch ID or the login password (`confirm`, one ask at
    /// a time, not soon after a cancelled one), which leaves a way in for assistive technology. A page script, a posted click or an
    /// Accessibility press alone changes none of them.
    @MainActor public func requirePerson(for settings: [SettingDescriptor]?, on page: String, backs: (@MainActor (TimeInterval) -> Bool)?,
                                         refusal: PageError, gate: PageWideningGate,
                                         confirm: (@MainActor (String) async -> OwnerAnswer)?) async throws {
        let guarded = settings?.filter(\.isProtected)
        if let guarded, guarded.isEmpty { return }
        do { try requirePerson(on: page, backs: backs, refusal: refusal) } catch {
            guard self.page == page, let confirm else { throw error }
            if let why = gate.ownerWaits { throw PageError(code: refusal.code, message: why, details: refusal.details) }
            let reason = SettingsSchema.protectedChangeReason(guarded?.map(\.title))
            guard await gate.confirmOnce({ await confirm(reason) }) else { throw error }
        }
    }
}

extension PageWideningGate {
    /// The app's writes outside the page (a menu, the palette, a dialog) ask through this gate too: `personGate` gets
    /// `owner`'s answer (Touch ID or the login password), or during the wait a no and the reason as a toast in `window`.
    public func answer(for personGate: SettingsPersonGate, in window: @escaping @MainActor () -> NSWindow?,
                       owner: @escaping @MainActor (String) async -> OwnerAnswer) {
        personGate.ask = { [weak self] reason in
            guard let self else { return false }
            if let why = ownerWaits {
                if let window = window() { CmuxToastCenter.shared.show(CmuxToast(id: "protected-setting-waits", message: why), in: window) }
                return false
            }
            return await confirmOnce { await owner(reason) }
        }
    }
}
