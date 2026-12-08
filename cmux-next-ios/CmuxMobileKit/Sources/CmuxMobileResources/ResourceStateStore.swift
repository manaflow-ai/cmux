import Foundation

/// Where the sentinel and the MetricKit de-duplication keep their few bytes between launches.
public protocol ResourceStateStore: Sendable {
    func load<Value: Decodable>(_ type: Value.Type, key: String) -> Value?
    func save<Value: Encodable>(_ value: Value, key: String)
}

/// One small JSON file per key, in a directory of the app's own (not backed up).
public struct FileResourceStateStore: ResourceStateStore {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private func url(_ key: String) -> URL { directory.appendingPathComponent(key + ".json") }

    public func load<Value: Decodable>(_ type: Value.Type, key: String) -> Value? {
        guard let data = try? Data(contentsOf: url(key)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(Value.self, from: data)
    }

    public func save<Value: Encodable>(_ value: Value, key: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(value) else { return }
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
            try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var mutableDirectory = directory
            try? mutableDirectory.setResourceValues(excluded)
        }
        try? data.write(to: url(key), options: .atomic)
    }
}
