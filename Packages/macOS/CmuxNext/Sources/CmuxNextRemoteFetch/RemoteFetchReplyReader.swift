import CFNetwork
import Foundation

/// Reads one HTTP/1.1 reply off a socket until the headers end, then decodes the body (either
/// `Content-Length`, `Transfer-Encoding: chunked`, or EOF-terminated) and `Content-Encoding`
/// (`gzip`, `deflate`, `br`). Refuses anything over the header or body cap, any status outside
/// 2xx and the redirect set, any unknown transfer or content coding, and ambiguous framing
/// (chunked alongside `Content-Length`, or two `Content-Length` headers).
nonisolated final class RemoteFetchReplyReader {
    static let maximumHeaderBytes = 16 * 1024
    static let redirects: Set<Int> = [301, 302, 303, 307, 308]

    nonisolated struct Refusal: Error {
        let reason: String
        let overCap: Bool

        init(reason: String, overCap: Bool = false) {
            self.reason = reason
            self.overCap = overCap
        }
    }

    let maximumBody: Int
    private var message = CFHTTPMessageCreateEmpty(nil, false).takeRetainedValue()
    private var raw = Data()
    private var head: (status: Int, headers: [String: String], length: Int?)?
    private var body = Data()
    private var chunked: RemoteFetchChunkedBody
    private var isChunked = false
    private var interim = 0

    init(maximumBody: Int) {
        self.maximumBody = maximumBody
        self.chunked = RemoteFetchChunkedBody(maximumBody: maximumBody)
    }

    /// Adds bytes from the connection; true once the complete reply has arrived.
    func append(_ data: Data) throws(Refusal) -> Bool {
        if let head {
            if isChunked { return try chunked.append(data) }
            body.append(data)
            return try checkBody(head.length)
        }
        raw.append(data)
        let ok = data.withUnsafeBytes { bytes -> Bool in
            guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return true }
            return CFHTTPMessageAppendBytes(message, base, bytes.count)
        }
        guard ok else { throw Refusal(reason: "malformed HTTP reply") }
        guard CFHTTPMessageIsHeaderComplete(message) else {
            guard raw.count <= Self.maximumHeaderBytes else { throw Refusal(reason: "headers over 16 KB") }
            return false
        }
        let received = CFHTTPMessageCopyBody(message)?.takeRetainedValue() as Data? ?? Data()
        let headerBytes = raw.count - received.count
        guard headerBytes <= Self.maximumHeaderBytes else { throw Refusal(reason: "headers over 16 KB") }
        // An HTTP/1.1 server may send interim replies (100 Continue, 103 Early Hints) before the
        // final one: skip them and parse what follows as a new reply. 101 (a protocol switch) is
        // refused below.
        let status = CFHTTPMessageGetResponseStatusCode(message)
        if (100..<200).contains(status), status != 101 {
            interim += 1
            guard interim <= 4 else { throw Refusal(reason: "too many interim replies") }
            message = CFHTTPMessageCreateEmpty(nil, false).takeRetainedValue()
            raw = Data()
            return received.isEmpty ? false : try append(received)
        }
        let checked = try Self.checkHead(message, headerBlock: raw.prefix(headerBytes))
        if let length = checked.length, length > maximumBody { throw Refusal(reason: "Content-Length over the cap", overCap: true) }
        head = checked
        raw = Data()
        if checked.headers["transfer-encoding"] != nil {
            isChunked = true
            return try chunked.append(received)
        }
        body = received
        return try checkBody(head?.length)
    }

    /// The reply at the close (or once complete).
    func finish() throws(Refusal) -> RemoteFetchResponse {
        guard let head else { throw Refusal(reason: "no complete headers") }
        let wire: Data
        if isChunked {
            guard chunked.isComplete else { throw Refusal(reason: "chunked body without its last chunk") }
            wire = chunked.output
        } else if let length = head.length {
            guard body.count >= length else { throw Refusal(reason: "body shorter than its Content-Length") }
            wire = body.prefix(length)
        } else {
            wire = body
        }
        // A redirect's body is never used; decoding it could only fail the hop.
        let decoded = Self.redirects.contains(head.status)
            ? Data()
            : try RemoteFetchContentDecoding.decode(wire, encoding: head.headers["content-encoding"], maximumBody: maximumBody)
        return RemoteFetchResponse(status: head.status, headers: head.headers, body: decoded)
    }

    private func checkBody(_ length: Int?) throws(Refusal) -> Bool {
        if let length { return body.count >= length }
        guard body.count <= maximumBody else { throw Refusal(reason: "body over the cap", overCap: true) }
        return false
    }

    private static func checkHead(_ message: CFHTTPMessage, headerBlock: Data) throws(Refusal) -> (status: Int, headers: [String: String], length: Int?) {
        let status = CFHTTPMessageGetResponseStatusCode(message)
        guard (200..<300).contains(status) || redirects.contains(status) else { throw Refusal(reason: "status \(status)") }
        let fields = CFHTTPMessageCopyAllHeaderFields(message)?.takeRetainedValue() as? [String: String] ?? [:]
        var headers: [String: String] = [:]
        headers.reserveCapacity(fields.count)
        for (name, value) in fields { headers[asciiLowercased(name)] = value }
        if let coding = headers["transfer-encoding"] {
            guard isChunkedTransferCoding(coding) else { throw Refusal(reason: "Transfer-Encoding \(coding)") }
            // Both framings at once is the request-smuggling shape; refuse rather than pick one.
            guard headers["content-length"] == nil else { throw Refusal(reason: "chunked with Content-Length") }
        }
        if let coding = headers["content-encoding"] {
            guard isAllowedContentEncoding(coding) else {
                throw Refusal(reason: "Content-Encoding \(coding)")
            }
        }
        // CFHTTPMessage keeps one value per name, so a repeated Content-Length is counted in the
        // header block itself (one field name, no parsing).
        guard countContentLengthHeaders(in: headerBlock) <= 1 else { throw Refusal(reason: "repeated Content-Length") }
        var length: Int?
        if let value = headers["content-length"] {
            guard let parsed = parseContentLength(value) else { throw Refusal(reason: "Content-Length \(value)") }
            length = parsed
        }
        return (status, headers, length)
    }

    static func countContentLengthHeaders(in headerBlock: Data) -> Int {
        headerBlock.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var matches = 0
            var lineStart = 0
            while lineStart < count {
                if count - lineStart >= 15, matchesContentLengthPrefix(bytes, at: lineStart) {
                    matches += 1
                    if matches > 1 { return matches }
                }
                var i = lineStart
                var nextStart = count
                while i + 1 < count {
                    if bytes[i] == 0x0D && bytes[i + 1] == 0x0A {
                        nextStart = i + 2
                        break
                    }
                    i += 1
                }
                lineStart = nextStart
            }
            return matches
        }
    }

    @inline(__always)
    private static func matchesContentLengthPrefix(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> Bool {
        // "content-length:" (15 bytes)
        (bytes[offset] | 0x20) == 0x63 &&
        (bytes[offset + 1] | 0x20) == 0x6F &&
        (bytes[offset + 2] | 0x20) == 0x6E &&
        (bytes[offset + 3] | 0x20) == 0x74 &&
        (bytes[offset + 4] | 0x20) == 0x65 &&
        (bytes[offset + 5] | 0x20) == 0x6E &&
        (bytes[offset + 6] | 0x20) == 0x74 &&
        bytes[offset + 7] == 0x2D &&
        (bytes[offset + 8] | 0x20) == 0x6C &&
        (bytes[offset + 9] | 0x20) == 0x65 &&
        (bytes[offset + 10] | 0x20) == 0x6E &&
        (bytes[offset + 11] | 0x20) == 0x67 &&
        (bytes[offset + 12] | 0x20) == 0x74 &&
        (bytes[offset + 13] | 0x20) == 0x68 &&
        bytes[offset + 14] == 0x3A
    }

    private static func asciiLowercased(_ text: String) -> String {
        var copy = text
        var hasUpper = false
        let isASCII = copy.withUTF8 { bytes -> Bool in
            for b in bytes {
                if b >= 0x80 { return false }
                if b >= 0x41 && b <= 0x5A { hasUpper = true }
            }
            return true
        }
        if !isASCII { return text.lowercased() }
        if !hasUpper { return text }
        return copy.withUTF8 { src in
            String(unsafeUninitializedCapacity: src.count) { dst in
                for i in 0..<src.count {
                    let b = src[i]
                    dst[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                }
                return src.count
            }
        }
    }

    static func isChunkedTransferCoding(_ coding: String) -> Bool {
        var copy = coding
        return copy.withUTF8 { bytes in
            var start = 0
            var end = bytes.count
            while start < end, bytes[start] == 0x20 || bytes[start] == 0x09 { start += 1 }
            while end > start, bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09 { end -= 1 }
            guard start < end else { return false }
            if bytes[start] >= 0x80 || bytes[end - 1] >= 0x80 {
                return coding.trimmingCharacters(in: .whitespaces).lowercased() == "chunked"
            }
            return end - start == 7 && matchLower(bytes, start, "chunked")
        }
    }

    static func isAllowedContentEncoding(_ coding: String) -> Bool {
        var copy = coding
        return copy.withUTF8 { bytes in
            var start = 0
            var end = bytes.count
            while start < end, bytes[start] == 0x20 || bytes[start] == 0x09 { start += 1 }
            while end > start, bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09 { end -= 1 }
            guard start < end else { return false }
            if bytes[start] >= 0x80 || bytes[end - 1] >= 0x80 {
                return ["identity", "gzip", "x-gzip", "deflate", "br"].contains(coding.trimmingCharacters(in: .whitespaces).lowercased())
            }
            switch end - start {
            case 2: return matchLower(bytes, start, "br")
            case 4: return matchLower(bytes, start, "gzip")
            case 6: return matchLower(bytes, start, "x-gzip")
            case 7: return matchLower(bytes, start, "deflate")
            case 8: return matchLower(bytes, start, "identity")
            default: return false
            }
        }
    }

    static func parseContentLength(_ value: String) -> Int? {
        var copy = value
        return copy.withUTF8 { bytes in
            var start = 0
            var end = bytes.count
            while start < end, bytes[start] == 0x20 || bytes[start] == 0x09 { start += 1 }
            while end > start, bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09 { end -= 1 }
            guard start < end else { return nil }
            if bytes[start] >= 0x80 || bytes[end - 1] >= 0x80 {
                let text = value.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty, text.utf8.count <= 12, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
                return Int(text)
            }
            let len = end - start
            guard len <= 12 else { return nil }
            var parsed = 0
            for i in start..<end {
                let b = bytes[i]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                parsed = parsed * 10 + Int(b - 0x30)
            }
            return parsed
        }
    }

    @inline(__always)
    private static func matchLower(_ bytes: UnsafeBufferPointer<UInt8>, _ offset: Int, _ lower: StaticString) -> Bool {
        lower.withUTF8Buffer { expected in
            for i in 0..<expected.count {
                let raw = bytes[offset + i]
                let norm = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
                if norm != expected[i] { return false }
            }
            return true
        }
    }
}
