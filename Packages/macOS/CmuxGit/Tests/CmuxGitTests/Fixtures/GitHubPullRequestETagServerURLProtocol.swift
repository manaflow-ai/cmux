import Foundation

/// A stub GitHub that honors conditional requests the way api.github.com does: the first GET of a
/// path answers 200 with an ETag (charged), and a GET whose `If-None-Match` carries that ETag
/// answers 304 (free). It counts both, so a test reads how many polls GitHub would have charged.
/// Its own storage: the other suites' queued stubs are never consumed here.
final class GitHubPullRequestETagServerURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var charged = 0
    nonisolated(unsafe) private static var notModified = 0
    nonisolated(unsafe) private static var bodyBytes = 2

    static func reset(bodyBytes: Int = 2) {
        lock.lock()
        charged = 0
        notModified = 0
        self.bodyBytes = max(2, bodyBytes)
        lock.unlock()
    }

    static func counts() -> (charged: Int, notModified: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (charged, notModified)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let url = request.url!
        let etag = "\"e-\(url.absoluteString.hashValue)\""
        let conditional = request.value(forHTTPHeaderField: "If-None-Match") == etag
        Self.lock.lock()
        if conditional { Self.notModified += 1 } else { Self.charged += 1 }
        let size = Self.bodyBytes
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: url,
            statusCode: conditional ? 304 : 200,
            httpVersion: nil,
            headerFields: ["ETag": etag, "x-ratelimit-remaining": "4000"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !conditional {
            // `[]` padded to the asked size with spaces: a valid JSON array of that many bytes.
            var body = Data("[".utf8)
            body.append(Data(repeating: 0x20, count: size - 2))
            body.append(Data("]".utf8))
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
