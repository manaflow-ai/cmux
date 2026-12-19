import Testing
@testable import CmuxFoundation

/// Exercises the complete Codex config install/uninstall transform without an
/// app host or a user-owned `~/.codex` directory.
@Suite("Codex config editor")
struct CmuxCodexConfigEditorTests {
    private let editor = CmuxCodexConfigEditor()

    private static let featureBegin =
        "# cmux-codex-hooks-feature-78f1e4ba-66df-4d35-93c1-67fdf1cbb7df begin"
    private static let featureEnd =
        "# cmux-codex-hooks-feature-78f1e4ba-66df-4d35-93c1-67fdf1cbb7df end"
    /// The in-place edit of an existing `[features]\nhooks = false` line.
    private static let replacedFalseHooksBlock =
        "[features]\n\(featureBegin)\n"
        + "\(CmuxCodexConfigEditor.cmuxCodexHooksFeaturePreviousLinePrefix)hooks = false\n"
        + "hooks = true\n\(featureEnd)\n"
    private static let trustBegin =
        "# cmux-codex-hook-trust-f5cc24da-7a09-4b20-a756-89e7786f6738 begin"
    private static let trustEnd =
        "# cmux-codex-hook-trust-f5cc24da-7a09-4b20-a756-89e7786f6738 end"

    private static let trustEntries = [
        CmuxCodexConfigEditor.HookTrustEntry(
            key: "/tmp/cmux-hooks:pre_tool_use:0:0",
            trustedHash: "sha256:test-hook"
        )
    ]

    @Test("Reinstalling a CRLF config keeps one complete trust block")
    func reinstallDoesNotDuplicateTrustBlockOrLeaveOrphanMarker() {
        let initial = "model = \"gpt-5\"\napproval_policy = \"on-request\"\n"
        let firstInstall = editor.installingHooks(
            in: initial,
            trustEntries: Self.trustEntries
        )
        let crlfConfig = firstInstall.content.replacingOccurrences(of: "\n", with: "\r\n")

        let reinstalled = editor.installingHooks(
            in: crlfConfig,
            trustEntries: Self.trustEntries
        )

        #expect(Self.occurrences(of: Self.featureBegin, in: reinstalled.content) == 1)
        #expect(Self.occurrences(of: Self.featureEnd, in: reinstalled.content) == 1)
        #expect(Self.occurrences(of: Self.trustBegin, in: reinstalled.content) == 1)
        #expect(Self.occurrences(of: Self.trustEnd, in: reinstalled.content) == 1)
        #expect(reinstalled.content.contains(Self.trustBegin + "\r\n"))
        #expect(reinstalled.content.contains(Self.trustEnd + "\r\n"))
        #expect(reinstalled.content == crlfConfig)
    }

    @Test("Loose hook trust cleanup preserves standalone comments", arguments: [true, false])
    func looseHookTrustCleanupPreservesComments(reinstall: Bool) {
        let roleBlock = """
         # CONFIG START
        [agents.example]
        description = "Example"
        # CONFIG END
        """
        let unrelatedTrust = """
        [hooks.state."other-hook"]
        trusted_hash = "sha256:other"
        """
        let ownedHeader = """
        [hooks.state."/tmp/cmux-hooks:pre_tool_use:0:0"]
        """
        let installedFeatures = "[features]\n\(Self.featureBegin)\nhooks = true\n\(Self.featureEnd)\n\n"
        let config = (reinstall ? "" : installedFeatures) + [
            ownedHeader,
            "# Keep this comment too",
            "trusted_hash = \"sha256:stale\" # Remove this inline comment",
            "notes = \"\"\"",
            "# This is value content",
            "\"\"\"",
            roleBlock,
            unrelatedTrust,
        ].joined(separator: "\n") + "\n"

        let result = reinstall
            ? editor.installingHooks(in: config, trustEntries: Self.trustEntries).content
            : editor.uninstallingHooks(from: config, removingHookTrustEntries: Self.trustEntries)

        #expect(result.contains("# Keep this comment too\n" + roleBlock))
        #expect(result.contains(unrelatedTrust))
        #expect(!result.contains("sha256:stale"))
        #expect(!result.contains("# Remove this inline comment"))
        #expect(!result.contains("# This is value content"))
        #expect(Self.occurrences(of: ownedHeader, in: result) == (reinstall ? 1 : 0))
        #expect(result.contains("sha256:test-hook") == reinstall)
        #expect(result.contains("[features]") == reinstall)
    }

    @Test("Uninstall removes the hooks feature setting and its markers")
    func uninstallRemovesFeaturesHooksSetting() {
        let installed = editor.installingHooks(
            in: "model = \"gpt-5\"\n",
            trustEntries: Self.trustEntries
        )

        let uninstalled = editor.uninstallingHooks(
            from: installed.content,
            removingHookTrustEntries: Self.trustEntries
        )

        #expect(!uninstalled.contains("hooks = true"))
        #expect(!uninstalled.contains(Self.featureBegin))
        #expect(!uninstalled.contains(Self.featureEnd))
        #expect(!uninstalled.contains(Self.trustBegin))
        #expect(!uninstalled.contains(Self.trustEnd))
    }

    @Test("A CRLF install followed by uninstall restores bytes exactly")
    func crlfInstallUninstallRoundTripIsByteForByte() {
        let original = "model = \"gpt-5\"\r\napproval_policy = \"on-request\"\r\n"
        let installed = editor.installingHooks(
            in: original,
            trustEntries: Self.trustEntries
        )

        let restored = editor.uninstallingHooks(
            from: installed.content,
            removingHookTrustEntries: Self.trustEntries
        )

        #expect(restored == original)
    }

    @Test("An install with no trust entries still enables the feature")
    func installWithoutTrustEntriesReportsNoTrust() {
        let result = editor.installingHooks(in: "model = \"gpt-5\"\n", trustEntries: [])

        #expect(!result.installedTrust)
        #expect(result.content.contains("hooks = true"))
        #expect(result.content.contains(Self.featureBegin))
    }

    @Test("Install preserves marker-like text inside a multiline basic string")
    func installPreservesMultilineBasicString() {
        let original = "model_instructions = \"\"\"\n[features]\nhooks = false\ncodex_hooks = illustrative_text\n\"\"\"\nmodel = \"gpt-5.4\"\n"

        let installed = editor.installingHooks(in: original, trustEntries: [])
        let expected = "model_instructions = \"\"\"\n[features]\nhooks = false\ncodex_hooks = illustrative_text\n\"\"\"\nmodel = \"gpt-5.4\"\n\n[features]\n# cmux-codex-hooks-feature-78f1e4ba-66df-4d35-93c1-67fdf1cbb7df begin\nhooks = true\n# cmux-codex-hooks-feature-78f1e4ba-66df-4d35-93c1-67fdf1cbb7df end\n"

        #expect(installed.content == expected)
    }

    @Test("Uninstall preserves marker-like text inside a multiline literal string")
    func uninstallPreservesMultilineLiteralString() {
        let original = "model_instructions = '''\n[features]\nhooks = false\ncodex_hooks = illustrative_text\n'''\nmodel = \"gpt-5.4\"\n"
        let installed = editor.installingHooks(in: original, trustEntries: [])
        let restored = editor.uninstallingHooks(from: installed.content)

        #expect(restored == original)
    }

    @Test("A hash before a same-line basic-string close does not hide later TOML")
    func multilineBasicStringCloseAfterHashStillParsesFollowingTable() {
        let original = "instructions = \"\"\"\nbody # still text\n\"\"\"\n[features]\nhooks = false\n"

        let installed = editor.installingHooks(in: original, trustEntries: [])
        let restored = editor.uninstallingHooks(from: installed.content)

        #expect(installed.content.hasSuffix(Self.replacedFalseHooksBlock))
        #expect(restored == original)
    }

    @Test("A hash before a same-line literal-string close does not hide later TOML")
    func multilineLiteralStringCloseAfterHashStillParsesFollowingTable() {
        let original = "instructions = '''\nbody # still text\n'''\n[features]\nhooks = false\n"

        let installed = editor.installingHooks(in: original, trustEntries: [])
        let restored = editor.uninstallingHooks(from: installed.content)

        #expect(installed.content.hasSuffix(Self.replacedFalseHooksBlock))
        #expect(restored == original)
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }
}
