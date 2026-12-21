// The FFI wire types of a target are not in git (RFD 0048): CmuxNextWindowRules' from
// cmux-tui/bindings/codegen/swift_ffi/window_rules.json (the Rust crate cmux-window-rules), CmuxNextSidebar's from
// sidebar.json beside it (cmux-layout-reducer), CmuxNextApp's from workspace_creation.json
// (cmux-app-workspace-creation). Every build writes them with
// cmux-tui/bindings/codegen/swift_ffi/generate.py, which rewrites only a changed file, so an incremental build
// recompiles nothing it did not change. Rust is the single source of the FFI's request and reply shapes. They go to
// the plugin's work directory, never the target's own folder (SwiftPM would compile a second copy there).
import Foundation
import PackagePlugin

@main
struct WindowRulesWireTypesPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // The package is Packages/macOS/CmuxNext; the generator and the crate are at the repo root.
        let repo = context.package.directoryURL.appending(path: "../../..").standardized
        let script = repo.appending(path: "cmux-tui/bindings/codegen/swift_ffi/generate.py")
        let pick = repo.appending(path: "cmux-tui/bindings/codegen/swift_app/pick-python.sh")
        guard let file = Self.bindings[target.name] else {
            throw PluginError.unknownTarget(target.name)
        }
        let bindings = repo.appending(path: "cmux-tui/bindings/codegen/swift_ffi/\(file)")
        let out = context.pluginWorkDirectoryURL.appending(path: "WireTypes")
        return [
            .prebuildCommand(
                displayName: "Generate the \(target.name) wire types from cmux-tui/bindings/codegen/swift_ffi/\(file)",
                executable: URL(filePath: "/bin/sh"),
                arguments: [
                    pick.path(percentEncoded: false), script.path(percentEncoded: false),
                    out.path(percentEncoded: false), bindings.path(percentEncoded: false),
                ],
                outputFilesDirectory: out
            ),
        ]
    }

    /// Each target that runs this plugin and its bindings file in cmux-tui/bindings/codegen/swift_ffi.
    static let bindings = [
        "CmuxNextWindowRules": "window_rules.json",
        "CmuxNextSidebar": "sidebar.json",
        "CmuxNextApp": "workspace_creation.json",
    ]

    enum PluginError: Error, CustomStringConvertible {
        case unknownTarget(String)

        var description: String {
            switch self {
            case let .unknownTarget(name): "WindowRulesWireTypesPlugin has no bindings file for \(name)"
            }
        }
    }
}
