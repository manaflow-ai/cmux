import CmuxNextCompat
import CryptoKit
import Foundation
import Testing
@testable import CmuxNextMobile

@Suite("Wave50BMobileRuntimeParityTests")
struct Wave50BMobileRuntimeParityTests {
    private static func refJSONLine(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }

    private static func refComponent(of owner: String) -> String {
        let allowed = owner.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
        if !owner.isEmpty, owner.count <= 64, allowed, owner.allSatisfy(\.isASCII) { return owner }
        return HexEncoding.lowercase(SHA256.hash(data: Data(owner.utf8)))
    }

    @Test func lineSplitterMatchesReferenceAcrossChunkBoundariesAndLimits() throws {
        let payload = Data("first\n\nsecond\r\nthird\npartial".utf8)
        for step in [1, 2, 3, 5, 7, 13, payload.count] {
            var splitter = LineSplitter(maximumLineBytes: 64)
            var got: [Data] = []
            var offset = 0
            while offset < payload.count {
                let end = min(offset + step, payload.count)
                got += try splitter.append(payload.subdata(in: offset..<end))
                offset = end
            }
            got += try splitter.append(Data("\n".utf8))
            #expect(got == [Data("first".utf8), Data("second\r".utf8), Data("third".utf8), Data("partial".utf8)])
        }

        var exact = LineSplitter(maximumLineBytes: 4)
        #expect(try exact.append(Data("1234\n".utf8)) == [Data("1234".utf8)])
        #expect(try exact.append(Data("1234".utf8)) == [])
        #expect(try exact.append(Data("\n".utf8)) == [Data("1234".utf8)])

        var tooLongLine = LineSplitter(maximumLineBytes: 4)
        #expect(throws: LineSplitter.Failure.lineTooLong(limit: 4)) {
            _ = try tooLongLine.append(Data("12345\n".utf8))
        }
        var tooLongPartial = LineSplitter(maximumLineBytes: 4)
        #expect(throws: LineSplitter.Failure.lineTooLong(limit: 4)) {
            _ = try tooLongPartial.append(Data("12345".utf8))
        }
    }

    @Test func deviceIdentityComponentAndPairingSealDigestMatchReference() {
        let owners = [
            "", "9a7c1f0e-1b2c-4d3e-8f90-123456789abc", "user_01-ABC",
            String(repeating: "a", count: 64), String(repeating: "a", count: 65),
            "../escape", "owner with space", "café", "🚀", "a/b", "a.b",
        ]
        for owner in owners {
            #expect(MobileHostDeviceIdentity.component(of: owner) == Self.refComponent(of: owner))
        }
        for payload in [Data(), Data([0x00]), Data("paired-devices".utf8), Data(repeating: 0x5A, count: 4096)] {
            let expected = Data(SHA256.hash(data: Data("cmux-paired-devices-seal-v1".utf8) + Data([0]) + payload))
            #expect(MobileHostPairingSeal.digest(payload) == expected)
        }
    }

    @Test func mobileHostLaunchControlLinesMatchJSONSerializationByteForByte() throws {
        let tricky = "a\"b\\c/d\u{0008}\u{000C}\n\r\t\u{0000}\u{001F}日本語🚀"
        #expect(MobileHostLaunch.tokenLine(tricky) == Self.refJSONLine(["type": "token", "token": tricky]))
        let url = try #require(URL(string: "http://127.0.0.1:8080/acpmux/v1?a=1&b=2"))
        #expect(MobileHostLaunch.acpmuxLine(url: url, token: tricky)
            == Self.refJSONLine(["type": "acpmux", "url": url.absoluteString, "token": tricky]))
        #expect(MobileHostLaunch.dropPhoneLine(tricky) == Self.refJSONLine(["type": "drop_phone", "phone_device_id": tricky]))
        for reason in MobileHostOfflineReason.allCases {
            #expect(MobileHostLaunch.goingOfflineLine(reason)
                == Self.refJSONLine(["type": "going_offline", "reason": reason.rawValue]))
        }
        for allowed in [false, true] {
            #expect(MobileHostLaunch.sessionExposureLine(sessionID: tricky, allowed: allowed)
                == Self.refJSONLine(["type": "session_exposure", "session_id": tricky, "allowed": allowed]))
        }
        for req in [UInt64(0), 1, 42, UInt64.max] {
            #expect(MobileHostLaunch.browserLine(request: req, port: 4567, secret: tricky)
                == Self.refJSONLine(["type": "browser", "request": req, "addr": "127.0.0.1:4567", "secret": tricky]))
            #expect(MobileHostLaunch.browserFailedLine(request: req, reason: tricky)
                == Self.refJSONLine(["type": "browser_failed", "request": req, "reason": tricky]))
            #expect(MobileHostLaunch.surfaceLine(request: req, port: 65535, secret: tricky)
                == Self.refJSONLine(["type": "surface", "request": req, "addr": "127.0.0.1:65535", "secret": tricky]))
            #expect(MobileHostLaunch.surfaceFailedLine(request: req, reason: tricky)
                == Self.refJSONLine(["type": "surface_failed", "request": req, "reason": tricky]))
        }
        #expect(MobileHostLaunch.browserGoneLine(tab: tricky) == Self.refJSONLine(["type": "browser_gone", "tab": tricky]))
        #expect(MobileHostLaunch.surfaceGoneLine(tab: tricky) == Self.refJSONLine(["type": "surface_gone", "tab": tricky]))
        #expect(MobileHostLaunch.standbyLine(enabled: true) == Self.refJSONLine(["type": "standby", "enabled": true]))
        #expect(MobileHostLaunch.standbyLine(enabled: false) == Self.refJSONLine(["type": "standby", "enabled": false]))
        #expect(MobileHostLaunch.line(["z": tricky, "a": "", "m": "hello"])
            == Self.refJSONLine(["z": tricky, "a": "", "m": "hello"]))
    }
}
