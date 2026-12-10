import Foundation

extension AppOnboardingServices {
    private var offersClassicAfterOnboarding: Bool {
        if let seam = owner.classicMigrationAtLaunch { return seam }
        if ProcessInfo.processInfo.environment["CMUX_NEXT_CLASSIC_MIGRATION"] == "0" { return false }
        return !services.environment.noActivate && !services.environment.showcase && services.environment.testWindow == nil
    }

    /// Runs directly after onboarding finishes: probes Classic read-only and presents the native Swift sheet only if un-imported Classic data exists.
    func offerClassicImportAfterOnboarding(firstWorkspace: String? = nil) async {
        guard offersClassicAfterOnboarding else { return owner.setup.classicSettled() }
        do {
            let client = try classicImportClient(); let probe = try await client.probe(.automatic)
            let skipped: Set<String> = ["no_classic_session", "unchanged", "declined", "ledger_not_usable"]
            guard probe.available, !probe.alreadyImported, !skipped.contains(probe.decision?.reason ?? "") else { return }
            var declined = false
            let outcome = try await migrateClassic(.manual, firstWorkspace: firstWorkspace, refuseWhileClassicRunning: true, parksBackgroundTerminals: true, confirmation: { let answer = await self.confirmClassicImport($0, atLaunch: true); if answer == .declined { declined = true }; return answer })
            if declined { try? await client.record(.decline(source: nil)); return }
            guard outcome.confirmed, let notice = outcome.opened.isEmpty ? outcome.notice : owner.classicImportNotice else { return }
            ClassicImportStrings.toast(notice, in: services.windows.active?.window)
        } catch { services.daemon.logger.error("post-onboarding classic import failed: \(String(describing: error), privacy: .public)") }
    }
}
