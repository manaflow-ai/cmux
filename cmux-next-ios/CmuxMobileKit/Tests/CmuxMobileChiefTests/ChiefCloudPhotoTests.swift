import CmuxConversationCore
import Foundation
import Testing
@testable import CmuxMobileChief

/// A photo in a Cloud Chief message is named by hash only (`attachment` part); its bytes come
/// from a signed URL the service signs on request. Before I27 the Cloud backend never asked, so
/// every photo row was an empty gray balloon sized for the photo (Aziz's TestFlight, 2026-12-02).
@Suite(.serialized) struct ChiefCloudPhotoTests {
    static let conversation = "conv_photo"
    static let hash = String(repeating: "ab", count: 32)
    /// A 1x1 PNG.
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    /// Answers the Cloud reads, the URL signing and the signed GET; counts each.
    final class Cloud: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var seen: [String] = []
        nonisolated(unsafe) static var signRefused = false
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let path = request.url?.path ?? ""
            Self.lock.withLock { Self.seen.append(path) }
            let (status, body): (Int, Data) = switch path {
            case "/v1/read":
                (200, Self.snapshot)
            case "/v1/home/attachments/url":
                Self.lock.withLock { Self.signRefused }
                    ? (404, Data(#"{"ok":false,"error":{"code":"attachment.not_found","message":"gone"}}"#.utf8))
                    : (200, Data(#"{"ok":true,"value":{"url":"https://cloud.test/v1/home/attachments/conv_photo/obj1?s=sig","expires_at":1}}"#.utf8))
            case "/v1/home/attachments/conv_photo/obj1":
                (200, ChiefCloudPhotoTests.png)
            default:
                (404, Data("{}".utf8))
            }
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil, headerFields: nil)
            if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}

        static func reset(signRefused: Bool = false) {
            lock.withLock {
                seen = []
                self.signRefused = signRefused
            }
        }

        static func count(_ path: String) -> Int { lock.withLock { seen.filter { $0 == path }.count } }

        /// The newest page: Aziz's shape, a photo alone, then a link with a question.
        static var snapshot: Data {
            let photo: [String: Any] = [
                "id": "msg_photo", "seq": 1, "author": "user_me", "created_at": "2026-12-02T05:04:00.000Z",
                "parts": [["type": "attachment", "hash": ChiefCloudPhotoTests.hash, "name": "IMG_1.png",
                           "mime_type": "image/png", "byte_count": ChiefCloudPhotoTests.png.count, "width": 1179, "height": 2556]],
            ]
            let link: [String: Any] = [
                "id": "msg_link", "seq": 2, "author": "user_me", "created_at": "2026-12-02T05:04:01.000Z",
                "parts": [["type": "text", "text": "https://x.com/eastdakota/status/1 is this something we need to act on?"]],
            ]
            let value: [String: Any] = [
                "state": ["last_seq": 2],
                "rows": ["table": "msg", "rows": [["row": photo], ["row": link]]],
            ]
            return try! JSONSerialization.data(withJSONObject: ["ok": true, "value": value])
        }
    }

    static func backend() throws -> ChiefCloudBackend {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Cloud.self]
        let http = ChiefCloudHTTP(base: try #require(URL(string: "https://cloud.test")), accessToken: { _ in "token" },
                                  session: URLSession(configuration: configuration))
        let name = "chief-photo-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return ChiefCloudBackend(http: http, conversationID: conversation, identity: ChiefIdentity(meID: "user_me"),
                                 preferences: ChiefPreferences(defaults: defaults))
    }

    @Test func aPhotoInTheNewestPageArrivesWithItsBytes() async throws {
        Cloud.reset()
        let backend = try Self.backend()
        defer { backend.close() }
        let page = try await backend.history(beforeSeq: nil, limit: 50)
        let photo = try #require(page.messages.first { $0.id == "msg_photo" })
        let attachment = try #require(photo.attachments.first { $0.kind == .image })
        // The bubble is sized from width/height; without bytes it draws empty.
        #expect(attachment.width == 1179 && attachment.height == 2556)
        #expect(attachment.localData == Self.png)
        #expect(Cloud.count("/v1/home/attachments/url") == 1)
        #expect(Cloud.count("/v1/home/attachments/conv_photo/obj1") == 1)

        // A second read of the same page downloads nothing again.
        _ = try await backend.history(beforeSeq: nil, limit: 50)
        #expect(Cloud.count("/v1/home/attachments/url") == 1)
    }

    @Test func aPhotoTheServiceWontSignStillDecodesAndIsNotAskedAgainAtOnce() async throws {
        Cloud.reset(signRefused: true)
        let backend = try Self.backend()
        defer { backend.close() }
        let page = try await backend.history(beforeSeq: nil, limit: 50)
        let photo = try #require(page.messages.first { $0.id == "msg_photo" })
        #expect(photo.attachments.first { $0.kind == .image }?.localData == nil)
        #expect(page.messages.count == 2)
        _ = try await backend.history(beforeSeq: nil, limit: 50)
        #expect(Cloud.count("/v1/home/attachments/url") == 1)
    }

    @Test func photoBytesStayWithinTheirBudget() {
        var bytes = ChiefPhotoBytes()
        let chunk = Data(count: ChiefPhotoBytes.budget / 3 + 1)
        for index in 0..<4 { bytes.keep(chunk, hash: "h\(index)") }
        #expect(bytes.bytes["h0"] == nil)
        #expect(bytes.bytes["h3"] != nil)
        #expect(bytes.bytes.values.reduce(0) { $0 + $1.count } <= ChiefPhotoBytes.budget)
        #expect(!bytes.wants("h3", now: Date()))
        bytes.failed("x", at: Date(timeIntervalSince1970: 0))
        #expect(!bytes.wants("x", now: Date(timeIntervalSince1970: 1)))
        #expect(bytes.wants("x", now: Date(timeIntervalSince1970: ChiefPhotoBytes.retryAfter)))
    }
}
