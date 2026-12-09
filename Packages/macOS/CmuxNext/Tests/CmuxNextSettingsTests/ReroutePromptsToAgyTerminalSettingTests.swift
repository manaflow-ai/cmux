@testable import CmuxNextSettings
import CmuxNextActions
import CmuxNextDesign
import Foundation
import Testing

@MainActor @Suite(.serialized) struct ReroutePromptsToAgyTerminalSettingTests {
    private static func controller(_ json: String, defaults: SettingsBuildDefaults) async throws -> (SettingsController, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-reroute-setting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("cmux-next.json")
        try Data(json.utf8).write(to: file)
        let controller = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: file,
                                            managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [],
                                            buildDefaults: defaults)
        await controller.reload()
        return (controller, dir)
    }

    @Test func defaultsOnForLawrenceAndOffForOthers() async throws {
        #expect(SettingsBuildDefaults.defaultsToAgyTerminalPrompts(userName: "lawrence", prereleaseBuild: true))
        #expect(!SettingsBuildDefaults.defaultsToAgyTerminalPrompts(userName: "lawrence", prereleaseBuild: false))
        #expect(SettingsBuildDefaults.defaultsToAgyTerminalPrompts(userName: "Lawrence", prereleaseBuild: true))
        #expect(!SettingsBuildDefaults.defaultsToAgyTerminalPrompts(userName: "leo", prereleaseBuild: true))

        let lawrenceDefaults = SettingsBuildDefaults.channel(downloadsAutomatically: false, rerouteGuiPromptsToAgyTerminal: true)
        let (lawrence, lawrenceDir) = try await Self.controller("{}", defaults: lawrenceDefaults)
        defer { try? FileManager.default.removeItem(at: lawrenceDir) }
        #expect(lawrence.snapshot.agentPaneComposer.reroutePromptsToAgyTerminal)

        let (lawrenceOff, lawrenceOffDir) = try await Self.controller(
            #"{"agentPane":{"reroutePromptsToAgyTerminal":false}}"#,
            defaults: lawrenceDefaults
        )
        defer { try? FileManager.default.removeItem(at: lawrenceOffDir) }
        #expect(!lawrenceOff.snapshot.agentPaneComposer.reroutePromptsToAgyTerminal)

        let (other, otherDir) = try await Self.controller("{}", defaults: .none)
        defer { try? FileManager.default.removeItem(at: otherDir) }
        #expect(!other.snapshot.agentPaneComposer.reroutePromptsToAgyTerminal)

        let (otherOn, otherOnDir) = try await Self.controller(
            #"{"agentPane":{"reroutePromptsToAgyTerminal":true}}"#,
            defaults: .none
        )
        defer { try? FileManager.default.removeItem(at: otherOnDir) }
        #expect(otherOn.snapshot.agentPaneComposer.reroutePromptsToAgyTerminal)
    }
}
