import PackagePlugin

// Reads only GlyphTable/ in this package: the iPhone archive builds from a staged copy of the source, where a
// path outside the package is not there (#43444, runs 46234731244 to 46252730107). GlyphTable/ holds copies of
// webviews/src/ui/deviceGlyphKinds.json and scripts/cmux-next/gen-device-glyph-swift.py, which
// tests/test_ios_archive_inputs.py holds to the originals.
@main
struct DeviceGlyphGeneratorPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let table = context.package.directory.appending("GlyphTable")
        let script = table.appending("gen-device-glyph-swift.py")
        let input = table.appending("deviceGlyphKinds.json")
        let output = context.pluginWorkDirectory.appending("DeviceGlyphKind.swift")
        return [.buildCommand(
            displayName: "Generate device-kind glyph table",
            executable: Path("/usr/bin/python3"),
            arguments: [script, input, output],
            inputFiles: [script, input],
            outputFiles: [output]
        )]
    }
}
