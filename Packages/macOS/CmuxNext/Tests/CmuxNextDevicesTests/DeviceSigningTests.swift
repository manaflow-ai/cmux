import CryptoKit
@testable import CmuxNextDevices
import Foundation
import Testing

@Suite struct DeviceSigningTests {
    @Test func canonicalStringIsMethodPathTimestampAndBodyHash() {
        let body = Data(#"{"scope":"view"}"#.utf8)
        let canonical = DeviceRequestSigner.canonical(method: "put", pathAndQuery: "/v1/permissions/h/v", timestamp: 1_800_000_000, body: body)
        #expect(canonical == "PUT\n/v1/permissions/h/v\n1800000000\n1994f92bb196794929460c76aba830d42b5158bf62cd96a3561f4256fb7bcc3c")
    }

    @Test func canonicalBodyLineIsEmptyWithoutABody() {
        #expect(DeviceRequestSigner.canonical(method: "GET", pathAndQuery: "/v1/audit?limit=5", timestamp: 7, body: nil)
            == "GET\n/v1/audit?limit=5\n7\n")
        #expect(DeviceRequestSigner.canonical(method: "DELETE", pathAndQuery: "/v1/relays/r", timestamp: 7, body: Data())
            == "DELETE\n/v1/relays/r\n7\n")
    }

    @Test func pathAndQueryKeepsPercentEncodingAndQuery() {
        let url = URL(string: "wss://hub.example/v1/sessions/s%201/ws?ticket=a.b.c")!
        #expect(DeviceRequestSigner.pathAndQuery(of: url) == "/v1/sessions/s%201/ws?ticket=a.b.c")
        #expect(DeviceRequestSigner.pathAndQuery(of: URL(string: "https://hub.example")!) == "/")
    }

    @Test func headersVerifyWithTheRegisteredKey() throws {
        let identity = DeviceIdentity.software()
        let signer = DeviceRequestSigner(identity: identity, now: fixedNow)
        let body = Data(#"{"shared":true}"#.utf8)
        let headers = try signer.headers(method: "PUT", pathAndQuery: "/v1/devices/x/mac-screen", body: body)
        #expect(headers["X-Device-Id"] == "6f1c2a4e-0d3b-4c5a-9e7f-112233445566")
        #expect(headers["X-Device-Ts"] == "1800000000")
        let signature = try #require(headers["X-Device-Sig"])
        #expect(Data(base64Encoded: signature)?.count == 64)
        let canonical = DeviceRequestSigner.canonical(method: "PUT", pathAndQuery: "/v1/devices/x/mac-screen", timestamp: 1_800_000_000, body: body)
        #expect(DeviceIdentity.verify(signature: signature, of: Data(canonical.utf8), signingKey: identity.signingKey))
        // Another request's canonical string, or another key, does not verify.
        let other = DeviceRequestSigner.canonical(method: "PUT", pathAndQuery: "/v1/devices/y/mac-screen", timestamp: 1_800_000_000, body: body)
        #expect(!DeviceIdentity.verify(signature: signature, of: Data(other.utf8), signingKey: identity.signingKey))
        #expect(!DeviceIdentity.verify(signature: signature, of: Data(canonical.utf8), signingKey: DeviceIdentity.software().signingKey))
    }

    @Test func publicKeysAreX963AndTheFingerprintIsTheKeysSHA256() throws {
        let identity = DeviceIdentity.software()
        #expect(Data(base64Encoded: identity.signingKey)?.count == 65)
        #expect(Data(base64Encoded: identity.agreementKey)?.first == 0x04)
        let fingerprint = identity.fingerprint
        let expected = SHA256.hash(data: Data(base64Encoded: identity.signingKey)!).map { String(format: "%02x", $0) }.joined()
        #expect(fingerprint == expected)
        #expect(DeviceIdentity.fingerprint(signingKey: identity.signingKey) == fingerprint)
        #expect(DeviceIdentity.fingerprint(signingKey: "not a key") == nil)
        let display = DeviceIdentity.displayFingerprint(fingerprint)
        #expect(display.split(separator: " ").count == 8)
        #expect(display.replacingOccurrences(of: " ", with: "") == String(expected.uppercased().prefix(32)))
    }

    @Test func displayFingerprintPathAndQueryISO8601AndPushParity() throws {
        func refDisplay(_ fp: String) -> String {
            let hex = Array(fp.uppercased().prefix(32))
            return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0 ..< min($0 + 4, hex.count)]) }.joined(separator: " ")
        }
        for sample in ["", "a", "abcd", "abcde", "a1b2c3d4e5f60718293a4b5c6d7e8f90ffff",
                       "caf\u{00E9}1234", String(repeating: "a", count: 32) + "\u{0301}", "ab\r\ncd"] {
            #expect(DeviceIdentity.displayFingerprint(sample) == refDisplay(sample), "fp=\(sample)")
        }
        let randomID = UUID()
        let identity = DeviceIdentity.software(randomID.uuidString)
        #expect(identity.id == randomID.uuidString.lowercased())

        func refPathAndQuery(_ url: URL) -> String {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
            var path = components?.percentEncodedPath ?? url.path
            if path.isEmpty { path = "/" }
            guard let query = components?.percentEncodedQuery else { return path }
            return path + "?" + query
        }
        let base = try #require(URL(string: "https://hub.cmux.com/v1/"))
        let urls: [URL] = [
            "https://hub.cmux.com", "https://hub.cmux.com/", "https://hub.cmux.com?a=1",
            "https://hub.cmux.com/?a=1&b=2#frag", "https://hub.cmux.com/v1/devices/id%201?x=y%2Fz#h",
            "https://hub.cmux.com/v1/me#top", "http://[::1]:8080/test?k=v",
        ].compactMap(URL.init(string:)) + [try #require(URL(string: "devices?limit=1", relativeTo: base))]
        for url in urls {
            #expect(DeviceRequestSigner.pathAndQuery(of: url) == refPathAndQuery(url), "url=\(url)")
        }
        #expect(DeviceRequestSigner.canonical(method: "post", pathAndQuery: "/v1", timestamp: 10, body: nil)
                == DeviceRequestSigner.canonical(method: "POST", pathAndQuery: "/v1", timestamp: 10, body: nil))

        let fFrac = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let fWhole = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        for ts in ["2026-12-29T14:10:28Z", "2026-12-29T14:10:28.5Z", "2026-12-29T14:10:28.123Z",
                   "2026-12-29T14:10:28.123456Z", "2026-12-29T14:10:28.123456789Z",
                   "2026-12-29T14:10:28+05:30", "2026-12-29T14:10:28.250-08:00", "2026-12-29T14:10:28+0000",
                   "1970-01-01T00:00:00Z", "1969-12-31T23:59:59.500Z", "2024-02-29T12:00:00Z",
                   "2023-02-29T12:00:00Z", "2026-12-29t14:10:28z", "", "not-a-date"] {
            let ref = (try? fFrac.parse(ts)) ?? (try? fWhole.parse(ts))
            #expect(DeviceHubISO8601.parse(ts) == ref, "ts=\(ts)")
        }

        #expect(DeviceHubPush(text: #"{"type":"pong"}"#) == .pong)
        #expect(DeviceHubPush(text: #"  { "type" : "devices.changed" , "seq" : 42, "ok": true }  "#) == .devicesChanged)
        #expect(DeviceHubPush(text: #"{"type":"permissions.changed","hostId":null}"#) == .permissionsChanged(hostID: nil))
        #expect(DeviceHubPush(text: #"{"type":"permissions.changed","hostId":"h-1"}"#) == .permissionsChanged(hostID: "h-1"))
        #expect(DeviceHubPush(text: #"{"type":"session.revoked","sessionId":"s1","reason":"approve_failed","step":"relay"}"#)
                == .sessionRevoked(sessionID: "s1", reason: "approve_failed:relay"))
        #expect(DeviceHubPush(text: #"{"type":"session.ended","sessionId":"s1","reason":"moved","movedTo":"s2"}"#)
                == .sessionEnded(sessionID: "s1", reason: "moved", movedTo: "s2"))
        #expect(DeviceHubPush(text: #"{"type":"future.event","extra":{"nested":[1,2]}}"#) == .unknown("future.event"))
        #expect(DeviceHubPush(text: #"{"type":"session.revoked","sessionId":"s1","reason":"a\nb"}"#)
                == .sessionRevoked(sessionID: "s1", reason: "a\nb"))
        #expect(DeviceHubPush(text: #"{}"#) == nil)
        // Matches Foundation JSONDecoder fallback behavior on trailing commas and unreferenced numbers:
        #expect(DeviceHubPush(text: #"{"type":"pong",}"#) == .pong)
        #expect(DeviceHubPush(text: #"{"type":"pong","n":1.2.3}"#) == .pong)
        #expect(DeviceHubPush(text: "not-json") == nil)
        #expect(DeviceHubPush(text: "[]") == nil)
        #expect(DeviceHubPush(text: #"{"type":"permissions.changed","hostId":123}"#) == nil)
        #expect(DeviceHubPush(text: #"{"type":"session.denied"}"#) == nil)
        #expect(DeviceHubPush(text: #"{"type":"pong"} trailing"#) == nil)

        let devices = [
            HubDevice(id: "MAC-1", name: "A", platform: .macos, online: true),
            HubDevice(id: "mac-1", name: "Dup", platform: .macos, online: false),
            HubDevice(id: "LIN-2", name: "L", platform: .linux, online: false),
            HubDevice(id: "IOS-3", name: "P", platform: .ios, online: true),
        ]
        #expect(HubDevice.macScreenAvailability(in: devices) == ["mac-1": true, "lin-2": false])
    }
}
