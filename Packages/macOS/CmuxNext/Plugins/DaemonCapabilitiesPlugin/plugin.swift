// CmuxNextDaemon's `enum DaemonCapability` is not in git: builds generate it on demand from
// cmux-tui/spec/gui-capabilities.json with scripts/cmux-next/gen-daemon-capabilities.py. Using
// `.buildCommand` with explicit inputFiles and outputFiles lets llbuild skip the command on warm builds
// when neither gui-capabilities.json nor the generator changed.
import Foundation
import PackagePlugin

@main
struct DaemonCapabilitiesPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // The package is Packages/macOS/CmuxNext; the generator and its input are at the repo root.
        let repo = context.package.directoryURL.appending(path: "../../..").standardized
        let script = repo.appending(path: "scripts/cmux-next/gen-daemon-capabilities.py")
        let source = repo.appending(path: "cmux-tui/spec/gui-capabilities.json")
        let out = context.pluginWorkDirectoryURL.appending(path: "DaemonCapabilities")
        let output = out.appending(path: "DaemonCapability.generated.swift")
        return [
            .buildCommand(
                displayName: "Generate DaemonCapability from cmux-tui/spec/gui-capabilities.json",
                executable: URL(filePath: "/usr/bin/env"),
                arguments: ["python3", "-I", script.path(percentEncoded: false), "--swift-out", out.path(percentEncoded: false)],
                inputFiles: [script, source],
                outputFiles: [output]
            ),
        ]
    }
}
