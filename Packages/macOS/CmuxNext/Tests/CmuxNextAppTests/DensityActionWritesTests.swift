import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSettings
import Foundation
import Testing

/// #72495: `cmux action run appearance.density.compact` answered "appearance.customDensity does not accept
/// null" and left the file as it was. The preset's writes unset `appearance.customDensity`, and that unset
/// reached the settings file as a JSON `null` instead of a removal. Each built-in density action, run as the
/// CLI runs it (its work awaited), now saves the density and leaves no custom density selected.
@MainActor @Suite(.serialized)
struct DensityActionWritesTests {
    private static func fixture(_ file: String) async throws -> (registry: ActionRegistry, url: URL, directory: URL) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-density-action-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(file.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        services.settings = settings
        var context = AppActionContext(services: services)
        // The person uses Default, so every preset below is a change (a fresh design starts at Compact).
        let design = DesignSettings()
        design.densityTokens = DensityPreset.cozy.tokens
        context.design = design
        DensityHandlers.bind(into: services.registry, context: context, controller: DensityController(context: context) { _ in })
        return (services.registry, url, directory)
    }

    private static func appearance(_ url: URL) throws -> [String: Any] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["appearance"] as? [String: Any] ?? [:]
    }

    // Ultra-compact's id failed the Rust density check too (cmux-config `looks_tests.rs`,
    // `every_built_in_density_is_written_and_duplicated_by_its_id`); its case joins here once the app's FFI pin has that fix.
    @Test(arguments: ["compact", "comfortable", "spacious"])
    func aPresetActionSavesTheDensity(id: String) async throws {
        let (registry, url, directory) = try await Self.fixture("{}")
        defer { try? FileManager.default.removeItem(at: directory) }
        var performed = false, work: [ActionWork] = []
        let refusal = registry.capturingRefusal {
            work = registry.capturingWork { performed = registry.perform(ActionID(rawValue: "appearance.density.\(id)")) }
        }
        #expect(performed && refusal == nil, "refused: \(refusal ?? "")")
        #expect(!work.isEmpty, "the action saved nothing")
        var failures: [String] = []
        for task in work { if let failure = await task.value { failures.append(failure.message) } }
        #expect(failures.isEmpty, "the run failed: \(failures)")
        let saved = try Self.appearance(url)
        #expect(saved["density"] as? String == id, "cmux.json appearance: \(saved)")
        #expect(saved["customDensity"] == nil, "cmux.json appearance: \(saved)")
    }
}
