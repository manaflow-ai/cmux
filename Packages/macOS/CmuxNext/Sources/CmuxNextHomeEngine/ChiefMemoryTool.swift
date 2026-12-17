public import Foundation

/// The memory store's own import and export (`optchat-chief memory`,
/// Native/OptChat memory_cli.rs): the migration reads an old memory and
/// writes the Chief home's through the store, never its database file.
public protocol ChiefMemoryTool: Sendable {
    /// `memory export --text DIR`: the memory as JSONL day files (main/, tree/).
    nonisolated func exportText(muxHome: URL, to directory: URL) async throws
    /// `memory import DIR`: JSONL day files into an empty memory (host stopped).
    nonisolated func importText(muxHome: URL, from directory: URL) async throws
}

/// The `optchat-chief` this build bundles (Contents/Resources/bin).
public nonisolated struct BundledChiefMemoryTool: ChiefMemoryTool {
    let executable: URL

    /// The bundled tool, or nil when the build has none (Release, RC).
    public static func bundled(bin: URL? = Bundle.main.resourceURL?.appendingPathComponent("bin", isDirectory: true)) -> BundledChiefMemoryTool? {
        let reply: Path = welcomeRule("welcome.memoryToolPath", ["bin": bin?.path], fallback: Path(path: nil))
        guard let path = reply.path, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return BundledChiefMemoryTool(executable: URL(fileURLWithPath: path))
    }

    public func exportText(muxHome: URL, to directory: URL) async throws {
        try await run(Self.arguments(.export, muxHome: muxHome, directory: directory))
    }

    public func importText(muxHome: URL, from directory: URL) async throws {
        try await run(Self.arguments(.import, muxHome: muxHome, directory: directory))
    }

    /// Runs the tool to its exit without blocking a thread: the exit
    /// resumes the caller; its error output goes to a scratch file.
    @concurrent private func run(_ arguments: [String]) async throws {
        let errors = FileManager.default.temporaryDirectory.appendingPathComponent("optchat-chief-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: errors) }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        // temp-file-allow: one memory import or export per Chief migration (a person's action), never per call
        process.standardError = try FileHandle(forWritingTo: errors)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard process.terminationStatus == 0 else {
            // concurrency-allow: @concurrent: runs on the global executor, never the main actor
            let text = (try? String(contentsOf: errors, encoding: .utf8)) ?? ""
            let failure: Failure = welcomeRule("welcome.memoryToolFailure", FailureInput(arguments: arguments, stderr: text),
                                               fallback: Failure(message: text))
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: failure.message])
        }
    }

    /// The tool's arguments for one direction (the Rust `welcome.memoryToolArgs` op).
    private static func arguments(_ direction: Direction, muxHome: URL, directory: URL) -> [String] {
        let reply: Arguments = welcomeRule("welcome.memoryToolArgs",
                                           ArgsInput(direction: direction, muxHome: muxHome.path, directory: directory.path),
                                           fallback: Arguments(arguments: []))
        return reply.arguments
    }

    private nonisolated enum Direction: String, Encodable { case export, `import` }
    private nonisolated struct Path: Decodable { let path: String? }
    private nonisolated struct ArgsInput: Encodable { let direction: Direction; let muxHome: String; let directory: String }
    private nonisolated struct Arguments: Decodable { let arguments: [String] }
    private nonisolated struct FailureInput: Encodable { let arguments: [String]; let stderr: String }
    private nonisolated struct Failure: Decodable { let message: String }
}
