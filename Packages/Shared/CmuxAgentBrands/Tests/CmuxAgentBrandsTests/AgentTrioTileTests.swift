#if canImport(CoreGraphics)
import CoreGraphics
import Testing
@testable import CmuxAgentBrands

/// New Agent Chat's trio (``AgentTrio``) draws every agent on the same square: the same side,
/// corners and border, whatever the brand. Aziz 2026-12-21, of Codex, Claude and a third agent in
/// the iPhone's + menu: "all the squares should be equal dims but codex's is clearly smaller making
/// it look so tight".
@Suite struct AgentTrioTileTests {
    /// One of every way a tile is painted: a one-colour brand on its colour (Claude, Gemini), a
    /// black-and-white brand on black (Codex, Amp, Cursor, Copilot), a multicolour mark on white
    /// (OpenCode, Antigravity), a brand with its own tile (Kiro, Rovo Dev, Groq) and an agent with no
    /// logo (its letter on grey).
    static let agents = [
        "claude", "codex", "gemini", "opencode", "amp", "cursor", "copilot", "antigravity", "kiro", "rovodev", "groq",
        "my-agent",
    ]

    /// What a picture covers: its opaque pixels' bounds and how much ink it lays down in all.
    struct Footprint: Equatable {
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        var coverage: Double = 0
    }

    /// The trio drawn at `scale` into a transparent bitmap, rows top first.
    static func pixels(_ trio: AgentTrio, size: CGFloat, scale: CGFloat, dark: Bool) throws -> (width: Int, height: Int, rgba: [UInt8]) {
        let box = trio.boxSize(size: size)
        let width = Int((box.width * scale).rounded(.up)), height = Int((box.height * scale).rounded(.up))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        try rgba.withUnsafeMutableBytes { raw in
            let context = try #require(CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.scaleBy(x: scale, y: scale)
            trio.draw(in: context, size: size, dark: dark, flipped: false)
        }
        return (width, height, rgba)
    }

    static func footprint(_ trio: AgentTrio, size: CGFloat, scale: CGFloat, dark: Bool,
                          columns: Range<Int>? = nil) throws -> Footprint {
        let (width, height, rgba) = try pixels(trio, size: size, scale: scale, dark: dark)
        var out = Footprint()
        for y in 0..<height {
            for x in columns ?? 0..<width {
                let alpha = rgba[(y * width + x) * 4 + 3]
                out.coverage += Double(alpha) / 255
                guard alpha >= 128 else { continue }
                out.minX = min(out.minX, x); out.maxX = max(out.maxX, x)
                out.minY = min(out.minY, y); out.maxY = max(out.maxY, y)
            }
        }
        return out
    }

    /// Each agent alone is one tile: every one covers exactly the same pixels' bounds and, to a
    /// tenth of a percent, the same ink, so none has a smaller or squarer square. This failed for
    /// Kiro and Groq, whose own tiles have squarer corners than the trio's, before their art was
    /// clipped to the shared square.
    @Test(arguments: [false, true], [15.0, 30.0])
    func everyAgentsTileIsTheSameSquare(dark: Bool, size: Double) throws {
        let reference = try Self.footprint(AgentTrio(["claude"]), size: size, scale: 3, dark: dark)
        #expect(reference.maxX - reference.minX + 1 == Int(size * 3))
        #expect(reference.maxY - reference.minY + 1 == Int(size * 3))
        for agent in Self.agents {
            let tile = try Self.footprint(AgentTrio([agent]), size: size, scale: 3, dark: dark)
            #expect(tile.minX == reference.minX && tile.maxX == reference.maxX, "\(agent): width differs")
            #expect(tile.minY == reference.minY && tile.maxY == reference.maxY, "\(agent): height differs")
            #expect(abs(tile.coverage - reference.coverage) / reference.coverage < 0.001,
                    "\(agent): covers \(tile.coverage) px, Claude \(reference.coverage) px")
        }
    }

    /// In a trio every tile is the same size, and the two tiles behind reach exactly as far out as
    /// each other, left and right, top and bottom, whichever agents they are (Codex's black tile
    /// behind on the left and a grey letter tile on the right, as in the report).
    @Test(arguments: [
        ["claude", "codex", "my-agent"], ["codex", "claude", "gemini"], ["claude", "kiro", "groq"],
        ["opencode", "amp", "cursor"], ["gemini", "rovodev", "codex"],
    ])
    func tilesBehindMirrorEachOther(agents: [String]) throws {
        let trio = AgentTrio(agents)
        #expect(Set(trio.logos(size: 15).map(\.side)) == [15])
        for dark in [false, true] {
            let (width, _, _) = try Self.pixels(trio, size: 15, scale: 3, dark: dark)
            let whole = try Self.footprint(trio, size: 15, scale: 3, dark: dark)
            let center = Double(whole.minX + whole.maxX) / 2
            let left = try Self.footprint(trio, size: 15, scale: 3, dark: dark, columns: 0..<Int(center))
            let right = try Self.footprint(trio, size: 15, scale: 3, dark: dark, columns: Int(center.rounded(.up))..<width)
            #expect(abs((center - Double(left.minX)) - (Double(right.maxX) - center)) <= 1, "\(agents) dark: \(dark)")
            #expect(abs(left.maxY - right.maxY) <= 1, "\(agents) dark: \(dark): bottoms differ")
            #expect(abs(left.minY - right.minY) <= 1, "\(agents) dark: \(dark): tops differ")
        }
    }

    /// A tile behind shows most of itself past the front tile and its ring, at every size the
    /// buttons use and Dynamic Type's largest, so it reads as the same square, not a sliver.
    @Test(arguments: [13.0, 15.0, 16.0, 20.0, 28.0, 44.0, 60.0])
    func tilesBehindShowMostOfThemselves(size: Double) {
        #expect(AgentTrio.shown(size: size) >= 0.8)
    }

    /// Every logo sits in the middle of its tile, in front or behind, left or right, so its margins
    /// are even (Aziz 2026-12-21: "i dislike how the margins around the icon in the square differ
    /// based on whether it's placed in the left or right"). A logo behind stays at least
    /// ``AgentTrio/clearance`` clear of the front tile's ring, and is the front's size unless that
    /// could not fit.
    @Test(arguments: [13.0, 15.0, 16.0, 20.0, 28.0, 44.0, 60.0])
    func logosSitInTheMiddleOfTheirTiles(size: Double) {
        let shown = size * AgentTrio.shown(size: size)
        let room = size * AgentTrio.clearance - 1e-9
        for agent in Self.agents {
            let front = AgentTrio.markRect(agent: agent, size: size, behind: false)
            let back = AgentTrio.markRect(agent: agent, size: size, behind: true)
            for mark in [front, back] {
                #expect(abs(mark.midX) < 1e-9 && abs(mark.midY) < 1e-9, "\(agent) at \(size): off center")
            }
            // The edge of the part that shows, nearest the front tile, in the tile's frame.
            #expect(back.maxX <= size / 2 - (size - shown) - room, "\(agent) at \(size): under the front tile")
            #expect(back.width <= front.width + 1e-9)
            if front.width <= size - 2 * ((size - shown) + size * AgentTrio.clearance) {
                #expect(abs(back.width - front.width) < 1e-9, "\(agent) at \(size): its logo shrank behind with room to spare")
            }
        }
        // The usual mark is the same size behind as in front at every size.
        #expect(AgentTrio.markRect(agent: "codex", size: size, behind: true) == AgentTrio.markRect(agent: "codex", size: size, behind: false))
    }

    /// One border for every tile: its colour and width depend on the surface and the size, never
    /// on the agent.
    @Test func everyTileSharesOneBorder() {
        #expect(AgentTrio.borderWidth(size: 15) == 0.5)
        #expect(AgentTrio.borderWidth(size: 60) == 2)
        #expect(AgentTrio.border(dark: true) != AgentTrio.border(dark: false))
    }
}
#endif
