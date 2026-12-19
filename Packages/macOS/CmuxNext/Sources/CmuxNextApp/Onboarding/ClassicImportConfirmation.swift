import AppKit
import CmuxNextDaemon
import CmuxNextImportCards
import CmuxNextOnboarding

extension AppOnboardingServices {
    /// The daemon's classic import operations on this Mac's connection.
    func classicImportClient() throws -> ClassicImportClient {
        guard let connection = services.daemon.connection else { throw DaemonError.notConnected }
        return ClassicImportClient(connection: connection, bundleID: classicBundleID)
    }

    /// Manual imports always ask, even after a previous decline or a completed launch.
    func confirmClassicImport(_ preview: ClassicImportPreview) async -> ClassicImportAnswer {
        if let confirmation = owner.classicMigrationConfirmation { return await confirmation(preview) }
        return await preview.confirmImport(in: services.windows.active?.window)
    }
}
