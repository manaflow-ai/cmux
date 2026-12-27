public import Foundation

/// One named fixture: an acpmux `permission_request` record as a harness
/// sends it (`<name>.request.json`) and the question it must map to
/// (`<name>.json`). The UI Gallery renders `question`; tests check that
/// mapping `request` gives `question`; the web gallery reads the same files.
public struct AgentQuestionFixture: Sendable, Identifiable {
    public var name: String
    /// `{permissionId, session, request}`.
    public var request: AgentQuestionJSON
    public var question: AgentQuestion

    public var id: String { name }

    /// Every fixture name, sorted.
    public static var names: [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.map(\.lastPathComponent)
            .filter { $0.hasSuffix(".json") && !$0.hasSuffix(".request.json") }
            .map { String($0.dropLast(".json".count)) }
            .sorted()
    }

    /// The directory that holds the fixture files.
    public static var directory: URL {
        // SwiftPM bundles the Fixtures resource directory; the bundle root stands in rather than a trap.
        (Bundle.module.resourceURL ?? Bundle.module.bundleURL).appendingPathComponent("Fixtures", isDirectory: true)
    }

    public init(name: String) throws {
        try self.init(name: name, in: Self.directory)
    }

    init(name: String, in directory: URL) throws {
        self.name = name
        request = try AgentQuestionJSON(data: Self.loadFixtureData(named: "\(name).request.json", in: directory))
        question = try JSONDecoder().decode(AgentQuestion.self, from: Self.loadFixtureData(named: "\(name).json", in: directory))
    }

    /// Reads `fileName` raw or raw-deflated (`<fileName>.deflate`, packed by
    /// `scripts/cmux-next/pack-webviews-chunks.py`) from a fixture directory.
    private static func loadFixtureData(named fileName: String, in directory: URL) throws -> Data {
        let rawURL = directory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: rawURL.path) {
            return try Data(contentsOf: rawURL)
        }
        #if canImport(Darwin)
        let packedURL = directory.appendingPathComponent(fileName + ".deflate")
        if FileManager.default.fileExists(atPath: packedURL.path) {
            let stored = try Data(contentsOf: packedURL)
            return try (stored as NSData).decompressed(using: .zlib) as Data
        }
        #endif
        return try Data(contentsOf: rawURL)
    }

    /// The question mapped from `request`, with the fixture's recorded state
    /// (answered and cancelled fixtures share a pending request).
    public func mapped() -> AgentQuestion? {
        guard let permission = request["permissionId"]?.string, let session = request["session"]?.string,
              var mapped = AgentQuestion(permissionRequest: request["request"] ?? .null, permissionId: permission, session: session)
        else { return nil }
        mapped.state = question.state
        return mapped
    }
}
