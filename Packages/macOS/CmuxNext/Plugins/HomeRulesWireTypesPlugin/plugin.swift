// The CmuxNextHomeEngine wire types that cmux-tui/bindings/codegen/swift_ffi/home_rules.json lists are not in
// git (RFD 0048): every build writes them from the Rust crate cmux-tui/crates/cmux-home-rules with
// cmux-tui/bindings/codegen/swift_ffi/generate.py, which rewrites only a changed file, so an incremental build
// recompiles nothing it did not change. Rust is the single source of the rules' request and reply shapes. They go to
// the plugin's work directory, never the target's own folder (SwiftPM would compile a second copy there).
import Foundation
import PackagePlugin

@main
struct HomeRulesWireTypesPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // The package is Packages/macOS/CmuxNext; the generator and the crate are at the repo root.
        let repo = context.package.directoryURL.appending(path: "../../..").standardized
        let script = repo.appending(path: "cmux-tui/bindings/codegen/swift_ffi/generate.py")
        let pick = repo.appending(path: "cmux-tui/bindings/codegen/swift_app/pick-python.sh")
        let bindings = repo.appending(path: "cmux-tui/bindings/codegen/swift_ffi/home_rules.json")
        let out = context.pluginWorkDirectoryURL.appending(path: "WireTypes")
        return [
            .prebuildCommand(
                displayName: "Generate the CmuxNextHomeEngine wire types from cmux-tui/crates/cmux-home-rules",
                executable: URL(filePath: "/bin/sh"),
                arguments: [
                    pick.path(percentEncoded: false), script.path(percentEncoded: false),
                    out.path(percentEncoded: false), bindings.path(percentEncoded: false),
                ],
                outputFilesDirectory: out
            ),
        ]
    }
}
