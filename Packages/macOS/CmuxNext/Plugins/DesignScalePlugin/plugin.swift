// The Swift design scale (CmuxNextDesignTokens' DesignScale.generated.swift) is not in git: builds
// generate it on demand from schemas/design-scale/design-scale.json with
// scripts/cmux-next/gen-design-scale-swift.py. Using `.buildCommand` with explicit inputFiles and
// outputFiles lets llbuild skip the command on warm builds when neither design-scale.json nor the
// generator changed.
import Foundation
import PackagePlugin

@main
struct DesignScalePlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // The package is Packages/macOS/CmuxNext; the generator and its input are at the repo root.
        let repo = context.package.directoryURL.appending(path: "../../..").standardized
        let script = repo.appending(path: "scripts/cmux-next/gen-design-scale-swift.py")
        let source = repo.appending(path: "schemas/design-scale/design-scale.json")
        let out = context.pluginWorkDirectoryURL.appending(path: "DesignScale")
        let output = out.appending(path: "DesignScale.generated.swift")
        return [
            .buildCommand(
                displayName: "Generate the Swift design scale from schemas/design-scale",
                executable: URL(filePath: "/usr/bin/env"),
                arguments: ["python3", "-I", script.path(percentEncoded: false), "--swift-out", out.path(percentEncoded: false)],
                inputFiles: [script, source],
                outputFiles: [output]
            ),
        ]
    }
}
