import Foundation
import Testing
@testable import CmuxNextChromiumRuntime

/// The pin an app build ships (`cef-runtime.json`): what it accepts, and what
/// it refuses before anything is downloaded.
struct ChromiumRuntimePinTests {
    static let valid = """
    {"schema": 1, "key": "0123456789abcdef", "cef": "154.0.28", "chromium": "154.0.8037.58",
     "shim_abi": "abi-1", "sha256": "\(String(repeating: "ab", count: 32))", "size": 1000,
     "url": "https://files-next.cmux.com/cef-runtime/0123456789abcdef/cef-runtime.tar.xz",
     "team_id": "ABCDE12345", "folder": "cmux NIGHTLY Chromium"}
    """

    @Test func decodesTheReleaseShape() throws {
        let pin = try ChromiumRuntimePin.decode(Data(Self.valid.utf8))
        #expect(pin.key == "0123456789abcdef")
        #expect(pin.shimABI == "abi-1")
        #expect(pin.teamID == "ABCDE12345")
        #expect(pin.folder == "cmux NIGHTLY Chromium")
        #expect(pin.size == 1000)
    }

    @Test(arguments: [
        ("\"key\": \"0123456789abcdef\"", "\"key\": \"../../../etc\"", ChromiumRuntimePin.Invalid.key),
        ("\"sha256\": \"\(String(repeating: "ab", count: 32))\"", "\"sha256\": \"short\"", .sha256),
        ("\"size\": 1000", "\"size\": 0", .size),
        ("https://files-next.cmux.com", "http://files-next.cmux.com", .url),
        ("https://files-next.cmux.com", "file:///tmp", .url),
        ("\"folder\": \"cmux NIGHTLY Chromium\"", "\"folder\": \"../Chromium\"", .folder),
        ("\"folder\": \"cmux NIGHTLY Chromium\"", "\"folder\": \".hidden\"", .folder),
        ("\"folder\": \"cmux NIGHTLY Chromium\"", "\"folder\": \"cmux Chromium.app\"", .folder),
        ("\"team_id\": \"ABCDE12345\"", "\"team_id\": \"abc; rm\"", .teamID),
        ("\"schema\": 1", "\"schema\": 2", .schema(2)),
    ])
    func refusesABadValue(original: String, replacement: String, expected: ChromiumRuntimePin.Invalid) throws {
        let text = Self.valid.replacingOccurrences(of: original, with: replacement)
        #expect(text != Self.valid)
        #expect(throws: expected) { try ChromiumRuntimePin.decode(Data(text.utf8)) }
    }

    @Test func plainHTTPOnlyToLoopback() throws {
        let text = Self.valid.replacingOccurrences(of: "https://files-next.cmux.com", with: "http://127.0.0.1:8123")
        #expect(try ChromiumRuntimePin.decode(Data(text.utf8)).url.port == 8123)
    }

    @Test func aDevPackHasNoTeam() throws {
        let text = Self.valid.replacingOccurrences(of: "\"team_id\": \"ABCDE12345\", ", with: "")
        #expect(try ChromiumRuntimePin.decode(Data(text.utf8)).teamID == nil)
    }

    @Test func bundledReadsTheResourcesFolder() throws {
        let folder = try TemporaryFolder()
        #expect(ChromiumRuntimePin.bundled(in: folder.url) == nil)
        try Data(Self.valid.utf8).write(to: folder.url.appending(path: ChromiumRuntimePin.resourceName))
        #expect(ChromiumRuntimePin.bundled(in: folder.url)?.key == "0123456789abcdef")
    }

    @Test func decodeAndValidateMatchFoundationReferenceParity() throws {
        // Escaped JSON, null team_id, extra unknown field, uppercase HTTPS, loopback http://::1 / localhost
        let escaped = Self.valid
            .replacingOccurrences(of: "\"team_id\": \"ABCDE12345\"", with: "\"team_id\": null, \"extra\": 1")
            .replacingOccurrences(of: "https://files-next.cmux.com", with: "HTTPS://files-next.cmux.com")
            .replacingOccurrences(of: "abi-1", with: "abi\\u002d1")
        let pin = try ChromiumRuntimePin.decode(Data(escaped.utf8))
        #expect(pin.teamID == nil && pin.shimABI == "abi-1")

        let localhost = Self.valid.replacingOccurrences(of: "https://files-next.cmux.com", with: "HTTP://localhost:9000")
        #expect(try ChromiumRuntimePin.decode(Data(localhost.utf8)).url.host() == "localhost")

        // Unicode folder edge cases: combining dot, 128-char Unicode vs 129-char, combining mark in teamID, uppercase hex
        let base = try ChromiumRuntimePin.decode(Data(Self.valid.utf8))
        var upperKey = base; upperKey.key = "0123456789ABCDEF"
        #expect(throws: ChromiumRuntimePin.Invalid.key) { _ = try upperKey.validated() }
        var badTeam = base; badTeam.teamID = "A\u{0301}BC"
        #expect(throws: ChromiumRuntimePin.Invalid.teamID) { _ = try badTeam.validated() }
        var emptyTeam = base; emptyTeam.teamID = ""
        #expect(throws: ChromiumRuntimePin.Invalid.teamID) { _ = try emptyTeam.validated() }
        var combiningDot = base; combiningDot.folder = ".\u{0301}Chromium"
        #expect((try? combiningDot.validated()) != nil) // matches Swift Character.hasPrefix(".") == false
        var unicode128 = base; unicode128.folder = String(repeating: "日", count: 128)
        #expect((try? unicode128.validated()) != nil)
        var unicode129 = base; unicode129.folder = String(repeating: "日", count: 129)
        #expect(throws: ChromiumRuntimePin.Invalid.folder) { _ = try unicode129.validated() }

        // Malformed JSON still throws DecodingError
        #expect(throws: (any Error).self) { _ = try ChromiumRuntimePin.decode(Data("{not json}".utf8)) }

        // stripPartialSuffix parity vs replacingOccurrences
        for name in ["abc.tar.xz.partial", "abc", "a.tar.xz.partial.tar.xz.partial", ".tar.xz.partial", "x.tar.xz.partial.bak"] {
            #expect(ChromiumRuntimeStore.stripPartialSuffix(name) == name.replacingOccurrences(of: ".tar.xz.partial", with: ""))
        }
    }
}
