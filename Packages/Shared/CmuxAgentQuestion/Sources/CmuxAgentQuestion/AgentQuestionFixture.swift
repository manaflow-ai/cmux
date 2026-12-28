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

    private static let archiveName = "chunks.pack"
    private static let archiveMagic: [UInt8] = Array("CMUXPK01".utf8)
    private static let archiveHeaderBytes = 12
    private static let archiveEntryBytes = 16

    /// Every fixture name, sorted.
    public static var names: [String] {
        names(in: directory)
    }

    static func names(in directory: URL) -> [String] {
        var found: Set<String> = []
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in urls {
            let file = url.lastPathComponent
            if file.hasSuffix(".json") && !file.hasSuffix(".request.json") {
                found.insert(String(file.dropLast(".json".count)))
            } else if file.hasSuffix(".json.deflate") && !file.hasSuffix(".request.json.deflate") {
                found.insert(String(file.dropLast(".json.deflate".count)))
            }
        }
        #if canImport(Darwin)
        if let archiveNames = listArchiveEntryNames(in: directory) {
            for file in archiveNames where file.hasSuffix(".json") && !file.hasSuffix(".request.json") {
                found.insert(String(file.dropLast(".json".count)))
            }
        }
        #endif
        return found.sorted()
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

    /// Reads `fileName` raw, raw-deflated (`<fileName>.deflate`), or from a consolidated
    /// `chunks.pack` (`CMUXPK01`, packed by `scripts/cmux-next/pack-webviews-chunks.py`).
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
        if let archived = readArchiveEntry(named: fileName, in: directory) {
            return try (archived as NSData).decompressed(using: .zlib) as Data
        }
        #endif
        return try Data(contentsOf: rawURL)
    }

    #if canImport(Darwin)
    private static func readUInt32LE(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Int {
        Int(bytes[offset])
            | (Int(bytes[offset + 1]) << 8)
            | (Int(bytes[offset + 2]) << 16)
            | (Int(bytes[offset + 3]) << 24)
    }

    private static func parseArchiveEntries(_ blob: Data) -> [(name: String, dataOff: Int, dataLen: Int)]? {
        guard blob.count >= archiveHeaderBytes else { return nil }
        return blob.withUnsafeBytes { bytes in
            for i in 0..<8 where bytes[i] != archiveMagic[i] { return nil }
            let count = readUInt32LE(bytes, at: 8)
            let tableEnd = archiveHeaderBytes + count * archiveEntryBytes
            guard count > 0, tableEnd <= blob.count else { return nil }
            var entries: [(String, Int, Int)] = []
            entries.reserveCapacity(count)
            for idx in 0..<count {
                let rec = archiveHeaderBytes + idx * archiveEntryBytes
                let nameOff = readUInt32LE(bytes, at: rec)
                let nameLen = readUInt32LE(bytes, at: rec + 4)
                let dataOff = readUInt32LE(bytes, at: rec + 8)
                let dataLen = readUInt32LE(bytes, at: rec + 12)
                guard nameOff >= tableEnd, dataOff >= tableEnd,
                      nameOff + nameLen <= blob.count, dataOff + dataLen <= blob.count,
                      let name = String(bytes: bytes[nameOff..<(nameOff + nameLen)], encoding: .utf8)
                else { return nil }
                entries.append((name, dataOff, dataLen))
            }
            return entries
        }
    }

    private static func listArchiveEntryNames(in directory: URL) -> [String]? {
        let archiveURL = directory.appendingPathComponent(archiveName)
        guard let blob = try? Data(contentsOf: archiveURL, options: .mappedIfSafe),
              let entries = parseArchiveEntries(blob) else { return nil }
        return entries.map(\.name)
    }

    private static func readArchiveEntry(named target: String, in directory: URL) -> Data? {
        let archiveURL = directory.appendingPathComponent(archiveName)
        guard let blob = try? Data(contentsOf: archiveURL, options: .mappedIfSafe),
              let entries = parseArchiveEntries(blob) else { return nil }
        var lo = 0
        var hi = entries.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            let entry = entries[mid]
            if entry.name == target {
                return blob.subdata(in: entry.dataOff..<(entry.dataOff + entry.dataLen))
            } else if entry.name < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return nil
    }
    #endif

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
