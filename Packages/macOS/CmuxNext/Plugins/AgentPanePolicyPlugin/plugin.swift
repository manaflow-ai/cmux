// CmuxNextAgentPane's relay policy tables (AcpmuxPaneMethods+Policy.generated.swift) are not in git
// (RFD 0048): builds generate them on demand from cmux-tui/crates/cmux-agent-pane-policy/policy.json,
// the copy the Rust policy crate embeds, with scripts/cmux-next/gen-agent-pane-policy-swift.py. Using
// `.buildCommand` with explicit inputFiles and outputFiles lets llbuild skip the command on warm builds
// when neither policy.json nor the generator changed.
import Foundation
import PackagePlugin

@main
struct AgentPanePolicyPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // The package is Packages/macOS/CmuxNext; the generator and policy.json are at the repo root.
        let repo = context.package.directoryURL.appending(path: "../../..").standardized
        let script = repo.appending(path: "scripts/cmux-next/gen-agent-pane-policy-swift.py")
        let policy = repo.appending(path: "cmux-tui/crates/cmux-agent-pane-policy/policy.json")
        let out = context.pluginWorkDirectoryURL.appending(path: "Policy")
        let output = out.appending(path: "AcpmuxPaneMethods+Policy.generated.swift")
        return [
            .buildCommand(
                displayName: "Generate the agent pane relay policy Swift from policy.json",
                executable: URL(filePath: "/usr/bin/env"),
                arguments: ["python3", "-I", script.path(percentEncoded: false), "--swift-out", out.path(percentEncoded: false)],
                inputFiles: [script, policy],
                outputFiles: [output]
            ),
        ]
    }
}
