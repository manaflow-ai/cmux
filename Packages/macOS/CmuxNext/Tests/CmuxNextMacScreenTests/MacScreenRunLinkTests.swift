import CmuxNextDevices
import Foundation
@testable import CmuxNextMacScreen
import Testing

/// A run's screen link (`acpmux share-host link`): `cmux://mac-screen?device=&display=[&control=1][&name=]`
/// and its web form `https://cmux.com/deeplink/screen?…` name one record, which round-trips through its
/// URL and its page tab route, and asks the host for that display in the cmux.rd/1 offer.
@MainActor
@Suite struct MacScreenRunLinkTests {
    static let device = "0f8e2c1a-3b4d-4e5f-8a9b-0c1d2e3f4a5b"

    @Test func aRunLinkParsesAndRoundTrips() throws {
        let url = try #require(URL(string: "cmux://mac-screen?device=\(Self.device.uppercased())&display=69734208&name=gui%20run"))
        let record = try #require(MacScreenRecord(url: url))
        #expect(record.deviceID == Self.device && record.display == 69_734_208 && !record.control && record.name == "gui run")
        #expect(record.isRunLink && record.scope == .view)
        #expect(MacScreenRecord(url: record.url) == record)
        #expect(record.url.absoluteString == "cmux://mac-screen?device=\(Self.device)&display=69734208&name=gui%20run")
        let control = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?device=\(Self.device)&display=1&control=1")!))
        #expect(control.control && control.scope == .full && MacScreenRecord(url: control.url) == control)
    }

    @Test func aPlainDeviceRecordIsUnchanged() throws {
        let record = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?device=\(Self.device)")!))
        #expect(record == MacScreenRecord(deviceID: Self.device) && !record.isRunLink && record.scope == .view)
        #expect(record.url.absoluteString == "cmux://mac-screen?device=\(Self.device)")
    }

    @Test func badDisplayIDsAndControlValuesAreDropped() throws {
        for bad in ["0", "-1", "abc", "4294967296", "1.5", "", "%D9%A1"] {
            let record = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?device=\(Self.device)&display=\(bad)")!))
            #expect(record.display == nil && record.deviceID == Self.device, "display=\(bad)")
        }
        let record = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?device=\(Self.device)&display=7&control=yes")!))
        #expect(!record.control)
        // No valid device: the home page, whatever else the link says.
        let home = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?device=nope&display=7&control=1&name=x")!))
        #expect(home.isHome && home.display == nil && !home.control && home.name == nil)
    }

    @Test func theWebFormNamesTheSameRecord() throws {
        let native = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?device=\(Self.device)&display=42")!))
        for web in ["https://cmux.com/deeplink/screen?device=\(Self.device)&display=42",
                    "https://www.cmux.com/deeplink/screen/?display=42&device=\(Self.device)",
                    "HTTPS://CMUX.COM/deeplink/screen?device=\(Self.device)&display=42"] {
            #expect(MacScreenRecord(link: try #require(URL(string: web))) == native, "\(web)")
        }
        #expect(try #require(MacScreenRecord(link: URL(string: "https://cmux.com/deeplink/screen")!)).isHome)
        for other in ["https://cmux.com/deeplink/agent?device=\(Self.device)", "http://cmux.com/deeplink/screen?device=\(Self.device)",
                      "https://evil.example/deeplink/screen?device=\(Self.device)", "https://cmux.com.evil.example/deeplink/screen"] {
            #expect(MacScreenRecord(link: try #require(URL(string: other))) == nil, "\(other)")
        }
        // The web form is a link, not an address a browser tab turns into a Mac Screen tab.
        #expect(MacScreenRecord(url: URL(string: "https://cmux.com/deeplink/screen?device=\(Self.device)")!) == nil)
    }

    @Test func thisBuildsLinkSchemeOpensTheSameRecord() throws {
        let link = try #require(URL(string: "cmux-dev://mac-screen?device=\(Self.device)&display=5"))
        #expect(MacScreenRecord(link: link, linkScheme: "cmux-dev")?.display == 5)
        #expect(MacScreenRecord(link: link, linkScheme: "cmux") == nil)
        #expect(MacScreenRecord(link: URL(string: "cmux-dev://agent?id=x")!, linkScheme: "cmux-dev") == nil)
    }

    @Test func theRouteKeepsTheRunsDisplay() throws {
        let record = MacScreenRecord(deviceID: Self.device, display: 9, control: true, name: "a&b+c=d #run")
        #expect(MacScreenRecord(url: record.url) == record)
        let route = MacScreenPages.route(of: record)
        #expect(route.hasPrefix("device:\(Self.device)?display=9&control=1&name="))
        #expect(MacScreenPages.record(route: route) == record)
        #expect(MacScreenPages.route(of: MacScreenRecord(deviceID: Self.device)) == "device:\(Self.device)")
        #expect(MacScreenPages.record(route: "device:\(Self.device)") == MacScreenRecord(deviceID: Self.device))
        #expect(MacScreenPages.record(route: "device:\(Self.device)?display=nope") == MacScreenRecord(deviceID: Self.device))
        #expect(MacScreenPages.record(route: "device:nope?display=9") == nil)
    }

    @Test func aRunsNameIsOneShortLine() {
        #expect(MacScreenRecord(deviceID: Self.device, name: "  two\nlines  ").name == "two lines")
        #expect(MacScreenRecord(deviceID: Self.device, name: "   ").name == nil)
        #expect(MacScreenRecord(deviceID: Self.device, name: String(repeating: "x", count: 200)).name?.count == 80)
    }

    @Test func theOfferNamesTheDisplayAndTheAnswerListsTheIDs() throws {
        var offer = MacScreenRdDocument(key: String(repeating: "ab", count: 32))
        offer.displayID = 69_734_208
        #expect(offer.text.contains("a=cmux-rd-display-id:69734208\r\n"))
        #expect(MacScreenRdDocument(text: offer.text)?.displayID == 69_734_208)
        var answer = MacScreenRdDocument(key: String(repeating: "cd", count: 32))
        answer.displays = [CGSize(width: 3024, height: 1964), CGSize(width: 1920, height: 1080)]
        answer.displayIDs = [1, 69_734_208]
        answer.currentDisplay = 1
        let parsed = try #require(MacScreenRdDocument(text: answer.text))
        #expect(parsed.displayIDs == [1, 69_734_208] && parsed.currentDisplay == 1)
        #expect(!parsed.lacksDisplay(69_734_208) && parsed.lacksDisplay(7))
        // An older host's answer lists no ids.
        answer.displayIDs = []
        #expect(try #require(MacScreenRdDocument(text: answer.text)).displayIDs.isEmpty)
        #expect(!answer.text.contains("display-ids"))
        // So an older host never says the run's display is gone: it shows its main display and no note.
        #expect(!(try #require(MacScreenRdDocument(text: answer.text))).lacksDisplay(69_734_208))
    }
}

@Suite struct MacScreenRuntimeParityTests {
    static let uuidA = "0F8E2C1A-3B4D-4E5F-8A9B-0C1D2E3F4A5B"
    static let uuidALower = "0f8e2c1a-3b4d-4e5f-8a9b-0c1d2e3f4a5b"

    @Test func recordURLAndLinkParsingMatchesReferenceSemantics() throws {
        let cases: [(String, String?)] = [
            ("cmux://mac-screen", nil),
            ("CMUX://MAC-SCREEN?local=1&window=4242", nil),
            ("cmux://mac-screen?local=1&window=0", nil),
            ("cmux://mac-screen?device=\(Self.uuidA)&display=69734208&control=1&name=a%26b%2Bc%3Dd%20%23run&window=99", nil),
            ("cmux://mac-screen?device=\(Self.uuidA)&device=00000000-0000-0000-0000-000000000000&display=7&display=8", nil),
            ("cmux://mac-screen?mac=\(Self.uuidA)", nil),
            ("cmux://mac-screen?device=%20\(Self.uuidA)%20&name=line1%0Aline2%0D%0Aline3", nil),
            ("cmux-dev://mac-screen?device=\(Self.uuidA)&display=5&name=caf%C3%A9", "cmux-dev"),
            ("https://WWW.CMUX.COM/deeplink/screen///?device=\(Self.uuidA)&display=12&control=1#frag", nil),
            ("https://cmux.com/deeplink/screen?device=invalid", nil),
            ("https://cmux.com/deeplink/other?device=\(Self.uuidA)", nil),
        ]
        for (raw, scheme) in cases {
            let url = try #require(URL(string: raw))
            let record = MacScreenRecord(link: url, linkScheme: scheme)
            if raw.contains("/deeplink/other") {
                #expect(record == nil)
                continue
            }
            let r = try #require(record, "expected record for \(raw)")
            let rt = try #require(MacScreenRecord(url: r.url))
            #expect(rt == r, "round-trip mismatch for \(raw)")
        }
        // Duplicate key: first occurrence wins (even if invalid)
        let dup = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?device=bad&device=\(Self.uuidALower)")!))
        #expect(dup.isHome)
        // Percent-encoding parity against CharacterSet.urlQueryAllowed - "&=+#"
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#"))
        let tricky = "hello world & = + # % / ? : @ ! $ ' ( ) * , ; ~ café 🚀"
        let rec = MacScreenRecord(deviceID: Self.uuidALower, display: 1, control: true, name: tricky)
        let expectedEncoded = try #require(tricky.addingPercentEncoding(withAllowedCharacters: allowed))
        #expect(rec.url.absoluteString == "cmux://mac-screen?device=\(Self.uuidALower)&display=1&control=1&name=\(expectedEncoded)")
        #expect(MacScreenRecord(url: rec.url) == rec)
    }

    @Test func normalizedNameDisplayIDAndDeviceIDParity() {
        for sample in ["  two\nlines  ", "a\r\nb", "a\rb", "\u{0B}a\u{0C}b", "   \t\n ", "café\nline", String(repeating: "z", count: 100)] {
            let refLine = sample.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let expected: String? = refLine.isEmpty ? nil : String(refLine.prefix(80))
            #expect(MacScreenRecord.normalizedName(sample) == expected, "name mismatch for \(sample.debugDescription)")
        }
        for id in ["0", "1", "000000000001", "4294967295", "4294967296", "-1", "abc", "", "12a", "١"] {
            let ref: UInt32? = (!id.isEmpty && id.allSatisfy(\.isASCII) && id.allSatisfy(\.isNumber)) ? UInt32(id).flatMap { $0 == 0 ? nil : $0 } : nil
            #expect(MacScreenRecord.displayID(id) == ref, "displayID mismatch for \(id)")
        }
        for dev in [Self.uuidA, "  \(Self.uuidA)\t", "\u{00A0}\(Self.uuidA)", "not-a-uuid", "0f8e2c1a3b4d4e5f8a9b0c1d2e3f4a5b", "0f8e2c1a-3b4d-4e5f-8a9b-0c1d2e3f4a5g"] {
            let ref = UUID(uuidString: dev.trimmingCharacters(in: .whitespaces)).map { $0.uuidString.lowercased() }
            #expect(MacScreenRecord.normalizedDeviceID(dev) == ref, "deviceID mismatch for \(dev)")
        }
    }

    @Test func rdDocumentRoundTripAndEdgeCases() throws {
        var doc = MacScreenRdDocument(key: String(repeating: "AB", count: 32))
        doc.candidates = ["host 192.168.1.4:51000", "srflx 1.2.3.4:40000"]
        doc.display = 1
        doc.displayID = 69_734_208
        doc.maxWidth = 1920
        doc.maxFps = 120
        doc.maxKbps = 5000
        doc.cursor = false
        doc.encodeProfile = "ultra"
        doc.displays = [CGSize(width: 3342, height: 2160), CGSize(width: 1920, height: 1080)]
        doc.displayIDs = [1, 69_734_208]
        doc.currentDisplay = 0
        doc.window = 4242
        doc.windows = [
            MacScreenRdDocument.Window(id: 10, size: CGSize(width: 1280, height: 720), title: "Terminal — zsh 100%"),
            MacScreenRdDocument.Window(id: 20, size: CGSize(width: 800, height: 600), title: "café\nline"),
            MacScreenRdDocument.Window(id: 30, size: CGSize(width: 640, height: 480), title: ""),
        ]
        let serialized = doc.text
        let parsed = try #require(MacScreenRdDocument(text: serialized))
        var expected = doc
        expected.key = doc.key.lowercased()
        #expect(parsed == expected)
        // Window.line percent-encoding parity
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: " ")
        allowed.remove(charactersIn: "%\r\n")
        for w in doc.windows {
            let refTitle = w.title.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            #expect(w.line == "\(w.id) \(Int(w.size.width))x\(Int(w.size.height)) \(refTitle)")
        }
        // Invalid documents
        #expect(MacScreenRdDocument(text: "wrong\r\na=fingerprint:cmux-rd-key \(expected.key)\r\n") == nil)
        #expect(MacScreenRdDocument(text: "cmux.rd/1\r\na=fingerprint:cmux-rd-key short\r\n") == nil)
        #expect(MacScreenRdDocument(text: "cmux.rd/1\r\na=fingerprint:cmux-rd-key \(String(repeating: "zz", count: 32))\r\n") == nil)
        #expect(MacScreenRdDocument.Window(line: "10 800x600 bad%ZZ") == nil)
        #expect(MacScreenRdDocument.Window(line: "10 800x600")?.title == "")
    }
}
