public import CmuxNextCompat
import Foundation

/// Meet Chief's settings (``ChiefOnboardingSettings``) in the app: cmux-next.json through the app's
/// ``SettingsController``, each write the person's own (``SettingWriter/user``), as the Settings window makes it.
/// Every read is the controller's observable snapshot, so the card follows a change made in Settings, by
/// `cmux settings set` or in the file. With no settings loaded yet it reads the defaults and refuses writes.
///
/// ```swift
/// ChiefOnboarding(defaults: .standard, settings: HomeChiefOnboardingSettings { [weak services] in services?.settings })
/// ```
@MainActor
public final class HomeChiefOnboardingSettings: ChiefOnboardingSettings {
    private let controller: @MainActor () -> SettingsController?

    /// The settings this Mac's Chief host reads at each turn (`chief.permissionMode`).
    static let modePath = ["chief", "permissionMode"]
    /// Whether the Chief routes each subagent to the best agent (`chief.autoRouteSubagents`), read at each spawn.
    static let autoRoutePath = ["chief", "autoRouteSubagents"]

    /// - Parameter controller: The app's settings, once loaded (`AppServices.settings`).
    public init(controller: @escaping @MainActor () -> SettingsController?) {
        self.controller = controller
    }

    private struct NotLoaded: Error {}

    private func loaded() throws -> SettingsController {
        guard let settings = controller() else { throw NotLoaded() }
        return settings
    }

    public var mode: ChiefPermissionMode {
        controller()?.snapshot.root.value(at: Self.modePath)?.stringValue.flatMap(ChiefPermissionMode.init(rawValue:)) ?? .default
    }

    public var modeManaged: Bool { controller()?.managedKeys[Self.modePath.joined(separator: ".")] != nil }

    public func setMode(_ mode: ChiefPermissionMode) async throws {
        try await loaded().setSetting(at: Self.modePath, to: .string(mode.rawValue), by: .user)
    }

    public var autoRouteSubagents: Bool {
        controller()?.snapshot.root.value(at: Self.autoRoutePath)?.boolValue ?? false
    }

    public func setAutoRouteSubagents(_ on: Bool) async throws {
        try await loaded().setSetting(at: Self.autoRoutePath, to: .bool(on), by: .user)
    }

    public var modeTitles: [ChiefPermissionMode: String] {
        guard let descriptor = SettingsSchema.descriptor(for: Self.modePath),
              case .choice(let choices) = descriptor.kind else { return [:] }
        var titles: [ChiefPermissionMode: String] = [:]
        for choice in choices {
            if let mode = ChiefPermissionMode(rawValue: choice.value) {
                titles[mode] = choice.title
            }
        }
        return titles
    }
}
