// The backdrop art enum and records (CmuxNextDesign's BackdropArt.swift, `BackdropArt` and its titles, and
// BackdropArt+Entries.swift, `BackdropArt.entry`) are not in git: builds generate them on demand from
// art/manifest.json with scripts/cmux-next/art/generate_backdrop_art.py --entries-out. Using
// `.buildCommand` with explicit inputFiles and outputFiles lets llbuild skip the command on warm builds
// when neither art/manifest.json nor the generator changed.
import Foundation
import PackagePlugin

@main
struct BackdropArtEntriesPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // The package is Packages/macOS/CmuxNext; the generator and art/manifest.json are at the repo root.
        let repo = context.package.directoryURL.appending(path: "../../..").standardized
        let script = repo.appending(path: "scripts/cmux-next/art/generate_backdrop_art.py")
        let manifest = repo.appending(path: "art/manifest.json")
        let out = context.pluginWorkDirectoryURL.appending(path: "BackdropArt")
        return [
            .buildCommand(
                displayName: "Generate the backdrop art enum and records from art/manifest.json",
                executable: URL(filePath: "/usr/bin/env"),
                arguments: ["python3", "-I", script.path(percentEncoded: false), "--entries-out", out.path(percentEncoded: false)],
                inputFiles: [script, manifest],
                outputFiles: [
                    out.appending(path: "BackdropArt.swift"),
                    out.appending(path: "BackdropArt+Entries.swift"),
                ]
            ),
        ]
    }
}
