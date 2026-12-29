import Foundation
import Testing
@testable import CmuxNextHome

@Suite("Wave39CHomeDiagramsRuntimeParity")
nonisolated struct Wave39CHomeDiagramsRuntimeParityTests {
    private enum Baseline {
        static let textElement = try? NSRegularExpression(pattern: "<text((?:\\s[^>]*)?)>((?:<tspan[^>]*>[^<]*</tspan>)+)</text>")
        static let span = try? NSRegularExpression(pattern: "<tspan([^>]*)>([^<]*)</tspan>")
        static let position = try? NSRegularExpression(pattern: "\\s(x|y)=\"[^\"]*\"")

        static func flatten(_ svg: String) -> String {
            guard svg.contains("<tspan"), let textElement, let span, let position else { return svg }
            let ns = svg as NSString
            var out = ""
            var last = 0
            for match in textElement.matches(in: svg, range: NSRange(location: 0, length: ns.length)) {
                let attributes = ns.substring(with: match.range(at: 1))
                let content = ns.substring(with: match.range(at: 2))
                let parent = position.stringByReplacingMatches(in: attributes, range: NSRange(location: 0, length: (attributes as NSString).length), withTemplate: "")
                let cns = content as NSString
                var lines = ""
                var ok = true
                for sm in span.matches(in: content, range: NSRange(location: 0, length: cns.length)) {
                    let own = cns.substring(with: sm.range(at: 1))
                    guard own.contains(" x=\""), own.contains(" y=\""), !own.contains(" dx="), !own.contains(" dy=") else { ok = false; break }
                    lines += "<text\(parent)\(own)>\(cns.substring(with: sm.range(at: 2)))</text>"
                }
                guard ok else { continue }
                out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
                out += lines
                last = match.range.location + match.range.length
            }
            guard last > 0 else { return svg }
            return out + ns.substring(from: last)
        }
    }

    @Test func svgTextFlattenerDifferentialParity() {
        let flattener = SVGTextFlattener()
        let svgs: [String] = [
            "<svg></svg>",
            "<svg><text x=\"1\" y=\"2\">plain</text></svg>",
            "<svg><text class=\"l\" x=\"10\" y=\"20\" font-weight=\"bold\"><tspan x=\"0\" y=\"-5\">A</tspan><tspan x=\"0\" y=\"9\">B</tspan></text></svg>",
            "<svg><text><tspan x=\"1\" y=\"2\">One</tspan></text></svg>",
            "<svg><text class=\"a\"><tspan x=\"0\" dy=\"12\">Relative</tspan></text></svg>",
            "<svg><text class=\"a\"><tspan x=\"0\" y=\"5\" dx=\"2\">Shifted</tspan></text></svg>",
            "<svg><text class=\"a\"><tspan x=\"0\">NoY</tspan></text></svg>",
            "<svg><text class=\"a\">prefix<tspan x=\"0\" y=\"5\">Mixed</tspan></text></svg>",
            "<svg><text class=\"a\"><tspan x=\"0\" y=\"5\">Café 🚀</tspan><tspan x=\"0\" y=\"19\">日本語</tspan></text><text x=\"1\" y=\"2\">Keep</text></svg>",
            "<svg><textfoo><tspan x=\"0\" y=\"1\">NotText</tspan></textfoo></svg>",
            "<svg><text\n x=\"9\"\ty=\"8\" fill=\"#fff\"><tspan x=\"1\" y=\"2\">L1</tspan></text></svg>",
        ]
        for svg in svgs {
            #expect(flattener.flatten(svg) == Baseline.flatten(svg))
        }
    }

    @Test func svgColorAndCustomPropertyResolverParity() {
        let colorCases: [(String, SVGColor?)] = [
            ("white", SVGColor(red: 1, green: 1, blue: 1)),
            ("  WHITE  ", SVGColor(red: 1, green: 1, blue: 1)),
            ("black", SVGColor(red: 0, green: 0, blue: 0)),
            ("#fff", SVGColor(red: 1, green: 1, blue: 1)),
            ("#0f8", SVGColor(red: 0, green: 1, blue: 136.0 / 255.0)),
            ("#1234", SVGColor(red: 17.0 / 255.0, green: 34.0 / 255.0, blue: 51.0 / 255.0)),
            ("#ff0080", SVGColor(red: 1, green: 0, blue: 128.0 / 255.0)),
            ("#FF0080CC", SVGColor(red: 1, green: 0, blue: 128.0 / 255.0)),
            ("rgb(255, 128, 0)", SVGColor(red: 1, green: 128.0 / 255.0, blue: 0)),
            ("RGB(10 20 30)", SVGColor(red: 10.0 / 255.0, green: 20.0 / 255.0, blue: 30.0 / 255.0)),
            ("#12", nil),
            ("#12345", nil),
            ("#gggggg", nil),
            ("red", nil),
            ("rgb(1, 2)", nil),
            ("", nil),
        ]
        for (css, expected) in colorCases {
            #expect(SVGColor(css: css) == expected, "SVGColor mismatch for \(css)")
        }
        for i in 0..<256 {
            let c = SVGColor(red: Double(i) / 255.0, green: Double(255 - i) / 255.0, blue: Double((i * 37) % 256) / 255.0)
            let r = UInt8(i), g = UInt8(255 - i), b = UInt8((i * 37) % 256)
            let expectedHex = String(format: "#%02x%02x%02x", r, g, b)
            #expect(c.hex == expectedHex)
        }

        let resolver = SVGCustomPropertyResolver()
        let svg = "<svg style=\"max-width:100%;height:auto;color:var(--_fg);--_bg:var(--ondine-bg,#fff);--_fg:var(--ondine-fg,#000);--_mix:color-mix(in srgb, var(--_fg) 25%, var(--_bg));--_cycA:var(--_cycB);--_cycB:var(--_cycA)\"><rect fill=\"var(--_mix)\" stroke=\"var(--missing, #123456)\" data-cyc=\"var(--_cycA)\"/></svg>"
        let out = resolver.resolve(svg, overrides: ["--ondine-fg": "#ff0000", "--ondine-bg": "#0000ff"])
        #expect(!out.contains("var("))
        #expect(!out.contains("color-mix("))
        #expect(!out.contains("max-width"))
        #expect(!out.contains("height:auto"))
        #expect(out.contains("color:#ff0000"))
        #expect(out.contains("fill=\"#4000bf\""))
        #expect(out.contains("stroke=\"#123456\""))
        #expect(out.contains("data-cyc=\"\""))
    }
}
