import AppKit

extension CmuxApplication {
    /// Who sees each event first: Sleepy Mode, onboarding, link hints and the key router; none of them for a Classic window.
    func sendEvents(to services: AppServices) {
        keyDownInterceptor = { [weak services] event, window in
            guard let services else { return false }
            // Sleepy Mode and immersive onboarding consume key-downs before KeyRouter sees them.
            if services.sleepyMode.consumesKeyDown() || services.onboarding.immersiveController?.interceptKeyDown(event) == true { return true }
            return services.keyRouter.interceptKeyDown(event, in: window)
        }
        isClassicWindow = { [weak services] in services?.classic.owns($0) ?? false }
        keyUpOrClickInterceptor = { [weak services] in services?.linkHints.inputWillDispatch($0) ?? false }
        crossWindowKeyGuard = { [weak services] event, keyWindow in
            services?.onboarding.immersiveController?.takesKeyDown(event) == true ? false : CrossWindowInputGuard.drops(keyTypedInto: event.window, keyWindow: keyWindow, router: services?.keyRouter)
        }
        dispatchScope = { [weak services] event, body in
            guard let services else { return body() }
            services.windows.dispatching(eventFrom: event.window, body)
        }
        actionTargetOverride = { [weak services] action, found in
            guard let services, !services.classic.owns(NSApp.keyWindow) else { return nil }
            return services.keyRouter.pasteTarget(for: action, found: found, in: NSApp.keyWindow)
        }
    }
}
