import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// `DisabledFeatures: ["particleInference"]` (cmux#89361): acpmux, which runs the chats, hears it in the
/// settings push, and the release gate stays shut whatever the server says. Nothing names it before
/// Particle is released.
@MainActor @Suite(.serialized) struct ParticlePolicyTests {
    private func push(_ managed: ManagedPreferences) async throws -> JSONValue {
        let url = FileManager.default.temporaryDirectory.appending(path: "particle-policy-\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let settings = SettingsController(registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(managed), managedWatchFiles: [])
        defer { settings.stop() }
        await settings.reload()
        return settings.chatSettings.params
    }

    @Test func thePushSaysWhetherTheOrganizationLeavesParticleOn() async throws {
        #expect(try await push(ManagedPreferences())["particleInference"] == .bool(true))
        #expect(try await push(ManagedPreferences(forced: ["DisabledFeatures": ["particleInference"]]))["particleInference"] == .bool(false))
        // A value cmux cannot read turns every feature off.
        #expect(try await push(ManagedPreferences(forced: ["DisabledFeatures": .bool(true)]))["particleInference"] == .bool(false))
    }

    @Test func aGateClosedByPolicyStaysClosedWhenTheServerOpensIt() {
        let design = DesignSettings()
        design.setReleaseGates(["particleInferenceRelease": true, "cloudRelease": true])
        #expect(design.releaseGate("particleInferenceRelease"))
        design.gatesClosedByPolicy = ["particleInferenceRelease"]
        #expect(!design.releaseGate("particleInferenceRelease"))
        #expect(design.releaseGate("cloudRelease"))
        design.setReleaseGates(["particleInferenceRelease": true])
        #expect(!design.releaseGate("particleInferenceRelease"))
        design.gatesClosedByPolicy = []
        #expect(design.releaseGate("particleInferenceRelease"))
    }

    @Test func noMessageNamesParticleYet() {
        let read = ManagedPreferences.disabledFeatures(in: ["DisabledFeatures": ["particleInference", "typo"]])
        #expect(read.features == [.particleInference])
        #expect(read.problem?.message.contains("typo") == true)
        #expect(read.problem?.message.contains("particleInference") == false)
    }
}
