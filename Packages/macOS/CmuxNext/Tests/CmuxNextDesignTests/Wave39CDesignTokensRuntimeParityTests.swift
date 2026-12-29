import Foundation
import Testing
@testable import CmuxNextDesignTokens

@Suite("Wave39CDesignTokensRuntimeParity")
nonisolated struct Wave39CDesignTokensRuntimeParityTests {
    private enum Baseline {
        static let thumbWidthRegex = try? NSRegularExpression(pattern: "/[0-9]+px-")
        static let htmlTagRegex = try? NSRegularExpression(pattern: "<[^>]*>")
        static let apostropheEntityRegex = try? NSRegularExpression(pattern: "&#0*39;")

        static func museumText(_ value: Any?) -> String? {
            guard var text = value as? String else { return nil }
            if let hidden = text.range(of: "<div style=\"display: none;\">") { text = String(text[..<hidden.lowerBound]) }
            text = htmlTagRegex?.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ") ?? text
            text = apostropheEntityRegex?.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "'") ?? text
            for (entity, character) in [("&amp;", "&"), ("&quot;", "\""), ("&nbsp;", " ")] {
                text = text.replacingOccurrences(of: entity, with: character)
            }
            text = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            guard !text.isEmpty else { return nil }
            return text.count > 120 ? String(text.prefix(119)) + "…" : text
        }

        static func thumbResize(_ url: URL) -> URL? {
            let text = url.absoluteString
            if text.contains("/thumb/") {
                let resized = thumbWidthRegex?.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "/500px-") ?? text
                return URL(string: resized)
            }
            return nil
        }

        static func placementText(_ p: BackdropPlacement) -> String {
            func number(_ value: Double) -> String {
                var text = String(format: "%.3f", value)
                while text.hasSuffix("0") { text.removeLast() }
                if text.hasSuffix(".") { text.removeLast() }
                return text == "-0" ? "0" : text
            }
            var out = p.mode.rawValue
            if p.x != 0.5 || p.y != 0.5 || p.zoom != 1 { out += " \(number(p.x)) \(number(p.y))" }
            if p.zoom != 1 { out += " \(number(p.zoom))" }
            return out
        }

        static func placementKey(_ id: String) -> String? {
            let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !["none", "daily", "appearance", "schedule"].contains(id),
                  !id.hasPrefix("folder:"), !id.hasPrefix("appearance:") else { return nil }
            guard id.hasPrefix("system:"), let cut = id.range(of: "|frame:", options: .backwards),
                  cut.lowerBound >= id.index(id.startIndex, offsetBy: "system:".count) else { return id }
            let moment = id[cut.upperBound...]
            let frame = moment.hasSuffix("|light") ? moment.dropLast(6) : moment.hasSuffix("|dark") ? moment.dropLast(5) : nil
            guard let frame, !frame.isEmpty, frame.allSatisfy({ $0.isASCII && $0.isNumber }) else { return id }
            return String(id[..<cut.lowerBound])
        }
    }

    @Test func museumArtTextAndThumbParity() throws {
        let samples: [String] = [
            "",
            "   \n\t  ",
            "Plain painting title",
            "<p>Starry Night</p><div style=\"display: none;\">date QS:P571,+1889</div>",
            "<i>L&#39;Atelier</i> &amp; &quot;Studio&quot; &nbsp; &#00039;1890&#039;",
            "Chained &amp;quot;quoted&amp;nbsp;space&amp;amp;end",
            "<b>A</b><br/><i>B</i>   \t\n   C",
            "Unclosed <tag stays &amp; intact",
            "Empty <> brackets",
            "Unicode\u{00A0}NBSP\u{2003}EMSPACE café &amp; naïve",
            String(repeating: "Long museum title words ", count: 10),
            String(repeating: "🎨 ", count: 70),
        ]
        for s in samples {
            #expect(MuseumArtSearch.text(s) == Baseline.museumText(s), "Mismatch on: \(s.debugDescription)")
        }
        #expect(MuseumArtSearch.text(nil) == nil)
        #expect(MuseumArtSearch.text(42) == nil)

        let thumbURLs = [
            "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Name.jpg/3840px-Name.jpg",
            "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Name.jpg/1px-Name.jpg",
            "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Name.jpg/px-Name.jpg",
            "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/100px-Dir/2000px-Name.jpg",
        ]
        for raw in thumbURLs {
            let url = try #require(URL(string: raw))
            #expect(MuseumArtSearch.commonsThumbnail(of: url) == Baseline.thumbResize(url))
        }
    }

    @Test func themeSpecDifferentialParity() {
        let validInputs = [
            "Nord",
            "  Rose Pine  ",
            "light:Rose Pine Dawn,dark:Rose Pine",
            "LIGHT:Day Theme, DARK:Night Theme",
            "dark:OnlyDark",
            "light:OnlyLight",
            "  light: Spaced Light , dark: Spaced Dark  ",
            "light:Same,dark:Same",
            "Theme With Café",
        ]
        for raw in validInputs {
            let spec = ThemeSpec(raw)
            #expect(spec != nil, "Expected valid ThemeSpec for \(raw)")
            if let spec {
                let expectedPair = spec.raw.lowercased().contains("light:") || spec.raw.lowercased().contains("dark:")
                #expect(spec.isPair == expectedPair)
            }
        }
        let invalidInputs = [
            "", "   ", "Nord #comment", "key=value", "\"quoted\"", "line1\nline2",
            "foo:bar", "light : Spaced Light", "light:", "dark:  ", "light:A,unknown:B", "A,B",
            String(repeating: "a", count: 201), "a\u{0000}b", "a\u{007F}b",
        ]
        for raw in invalidInputs {
            #expect(ThemeSpec(raw) == nil, "Expected nil ThemeSpec for \(raw.debugDescription)")
        }
    }

    @Test func backdropPlacementParity() {
        var checked = 0
        for i in 0...500 {
            let x = Double(i) / 500.0
            let y = Double((i * 7) % 1001) / 1000.0
            let z = 1.0 + Double(i % 301) / 100.0
            let p = BackdropPlacement(mode: BackdropPlacement.Mode.allCases[i % 4], x: x, y: y, zoom: z)
            #expect(p.text == Baseline.placementText(p))
            checked += 1
        }
        for tie in [0.0005, 0.0015, 0.0025, 0.0085, 0.0095, 0.1255, 0.25, 0.5, 0.9995, 1.0] {
            let p = BackdropPlacement(mode: .fit, x: tie, y: 1.0 - tie, zoom: 1.0 + tie)
            #expect(p.text == Baseline.placementText(p))
            checked += 1
        }
        let keys = [
            "", "  ", "none", "daily", "appearance", "schedule",
            "folder:/tmp", "appearance:foo", "custom:123",
            "system:/Library/A.heic|frame:0|dark",
            "system:/Library/A.heic|frame:12|light",
            "system:|frame:0|dark",
            "system:/Library/A|frame:1|frame:2|dark",
            "system:/Library/A|frame:abc|dark",
            "system:/Library/A|frame:1|other",
            "  system:/Library/A.heic|frame:7|light  ",
        ]
        for k in keys {
            #expect(BackdropPlacement.key(picture: k) == Baseline.placementKey(k))
            checked += 1
        }
        #expect(checked >= 520)
    }
}
