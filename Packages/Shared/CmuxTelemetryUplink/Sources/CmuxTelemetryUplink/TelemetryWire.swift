import Foundation

/// How records are written, for the wire and for the outbox file: ISO 8601 UTC with
/// milliseconds, so one record reads the same in both.
enum TelemetryWire {
    static let timestampStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(timestampStyle))
        }
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            return try timestampStyle.parse(text)
        }
        return decoder
    }

    /// The request body: `{"version":1,"client":{...},"records":[...]}`.
    struct Body: Encodable {
        var version = 1
        var client: TelemetryClient
        var records: [TelemetryRecord]
    }
}
