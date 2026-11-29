// CmuxNextWindowRules' typed front (each `window_*` op's method and its request and reply types) is not in git:
// every build writes it from cmux-tui/spec/window-rules-ops.json with
// cmux-tui/bindings/codegen/swift_window_rules/generate.py, which rewrites only changed files, so an incremental
// build recompiles nothing it did not change. cmux-layout-reducer-ffi's tests/window_rules_spec.rs checks the spec
// against the Rust ops. The files go to the plugin's work directory, never the target's own folder.
import Foundation
import PackagePlugin

@main
struct WindowRulesFrontPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // The package is Packages/macOS/CmuxNext; the generator and the spec are at the repo root.
        let repo = context.package.directoryURL.appending(path: "../../..").standardized
        let script = repo.appending(path: "cmux-tui/bindings/codegen/swift_window_rules/generate.py")
        // The same 3.10+ interpreter pick as DaemonWireTypesPlugin (Xcode's PATH has macOS's 3.9 first).
        let pick = repo.appending(path: "cmux-tui/bindings/codegen/swift_app/pick-python.sh")
        let out = context.pluginWorkDirectoryURL.appending(path: "Front")
        return [
            .prebuildCommand(
                displayName: "Generate the CmuxNextWindowRules front from cmux-tui/spec/window-rules-ops.json",
                executable: URL(filePath: "/bin/sh"),
                arguments: [pick.path(percentEncoded: false), script.path(percentEncoded: false),
                            out.path(percentEncoded: false)],
                outputFilesDirectory: out
            ),
        ]
    }
}
