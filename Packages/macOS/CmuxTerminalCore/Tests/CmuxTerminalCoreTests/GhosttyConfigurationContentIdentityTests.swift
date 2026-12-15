import Foundation
internal import GhosttyKit
import Testing
@testable import CmuxTerminalCore

@Suite("Ghostty configuration content identity")
struct GhosttyConfigurationContentIdentityTests {
    @Test
    func equalEffectiveConfigurationsHaveEqualIdentities() throws {
        let first = try #require(Self.makeConfiguration())
        let second = try #require(Self.makeConfiguration())
        defer {
            ghostty_config_free(first)
            ghostty_config_free(second)
        }
        Self.load("foreground = black", into: first)
        Self.load("foreground = black", into: second)

        let firstIdentity = try #require(
            GhosttyConfigurationContentIdentity(first)
        )
        let secondIdentity = try #require(
            GhosttyConfigurationContentIdentity(second)
        )

        #expect(firstIdentity == secondIdentity)
    }

    /// Finalizing a configuration reads libghostty's process arguments and
    /// environment to choose the default command and working directory.
    /// Swift Testing runs tests in parallel, so another test can initialize
    /// libghostty between two configurations of one test: on
    /// swift-package-tests two identical configurations serialized to 27684
    /// and 27680 bytes. The body runs in a fresh process, where libghostty
    /// starts uninitialized whatever other tests ran first.
    @Test
    func identityDoesNotDependOnWhenLibghosttyWasInitialized() async {
        await #expect(processExitsWith: .success) {
            let first = GhosttyConfigurationContentIdentityTests
                .finalizedIdentity("foreground = black")
            // Another test initializes libghostty between the two.
            guard GhosttyRuntimeCInterop.initialize() == GHOSTTY_SUCCESS else {
                exit(2)
            }
            let second = GhosttyConfigurationContentIdentityTests
                .finalizedIdentity("foreground = black")
            exit(first != nil && first == second ? 0 : 1)
        }
    }

    @Test
    func differentEffectiveConfigurationsHaveDifferentIdentities() throws {
        let first = try #require(Self.makeConfiguration())
        let second = try #require(Self.makeConfiguration())
        defer {
            ghostty_config_free(first)
            ghostty_config_free(second)
        }
        Self.load("foreground = black", into: first)
        Self.load("foreground = white", into: second)

        let firstIdentity = try #require(
            GhosttyConfigurationContentIdentity(first)
        )
        let secondIdentity = try #require(
            GhosttyConfigurationContentIdentity(second)
        )

        #expect(firstIdentity != secondIdentity)
    }

    private static func finalizedIdentity(
        _ directive: String
    ) -> GhosttyConfigurationContentIdentity? {
        guard let configuration = makeConfiguration() else { return nil }
        defer { ghostty_config_free(configuration) }
        load(directive, into: configuration)
        return GhosttyConfigurationContentIdentity(configuration)
    }

    private static func makeConfiguration() -> ghostty_config_t? {
        GhosttyRuntimeCInterop.makeConfiguration()
    }

    private static func load(
        _ directive: String,
        into configuration: ghostty_config_t
    ) {
        directive.withCString { contents in
            "/__cmux_content_identity__/config".withCString { path in
                ghostty_config_load_string(
                    configuration,
                    contents,
                    UInt(directive.utf8.count),
                    path
                )
            }
        }
        ghostty_config_finalize(configuration)
    }
}
