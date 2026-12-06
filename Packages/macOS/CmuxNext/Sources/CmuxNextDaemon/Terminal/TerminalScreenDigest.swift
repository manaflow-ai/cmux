public import Foundation

/// The host's idle drift check of a snapshot attach: `digest {generation, offset, version, sha256, screen}`
/// (cmux-tui `server/terminal_snapshot.rs`), sent two seconds after output goes idle, at the viewer's position in
/// the stream. `screen` is libghostty-vt's policy-free screen digest (`ghostty_terminal_screen_digest`, ghostty-next
/// `src/terminal/screen_digest.zig`): which screen is active, its grid, the cursor and one hash per active row over
/// codepoints, width markers and wrap flags, with no colors or cursor style. The view computes the same digest on
/// its own surface (`ghostty_surface_screen_digest`) at the same point of the stream and compares; `sha256` (of the
/// host's READY encoding) cannot be compared, because the view applies its own colors and cursor.
public struct TerminalScreenDigest: Sendable, Hashable {
    /// The host's grid generation and stream offset the digest describes.
    public var generation: UInt64
    public var offset: UInt64
    /// The screen digest's algorithm version (`screen.version`).
    public var version: UInt32
    /// The alternate screen is active (a full-screen program).
    public var alternate: Bool
    public var cols: Int
    public var rows: Int
    /// The cursor within the active area (not the viewport).
    public var cursorX: Int
    public var cursorY: Int
    /// One hash per active row, top to bottom.
    public var rowHashes: [UInt64]

    public init(generation: UInt64, offset: UInt64, version: UInt32, alternate: Bool, cols: Int, rows: Int,
                cursorX: Int, cursorY: Int, rowHashes: [UInt64]) {
        self.generation = generation
        self.offset = offset
        self.version = version
        self.alternate = alternate
        self.cols = cols
        self.rows = rows
        self.cursorX = cursorX
        self.cursorY = cursorY
        self.rowHashes = rowHashes
    }
}

extension TerminalScreenDigest {
    /// The `digest` line as the host sends it. Only `screen` matters to the view.
    struct Line: Decodable {
        var surface: SurfaceID?
        var generation: UInt64
        var offset: UInt64
        var screen: Screen?

        enum CodingKeys: String, CodingKey {
            case surface, generation, offset, screen
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            surface = try container.decodeIfPresent(SurfaceID.self, forKey: .surface)
            generation = try container.decode(UInt64.self, forKey: .generation)
            offset = try container.decode(UInt64.self, forKey: .offset)
            // A `screen` of another shape (a later host's format) is no digest to compare, not a broken line.
            screen = try? container.decodeIfPresent(Screen.self, forKey: .screen)
        }

        struct Screen: Decodable {
            var version: UInt32
            var alt: Bool
            var cols: Int
            var rows: Int
            var cursor: [Int]
            var rowHashes: [String]

            enum CodingKeys: String, CodingKey {
                case version, alt, cols, rows, cursor
                case rowHashes = "row_hashes"
            }
        }

        /// The digest, or nil for a host that sends no `screen` (older than the screen digest) or a malformed one:
        /// a cursor that is not two numbers, a row hash that is not 16 hex digits, or a row count other than the
        /// hashes'.
        var digest: TerminalScreenDigest? {
            guard let screen, screen.cursor.count == 2, screen.cols >= 0, screen.rows == screen.rowHashes.count
            else { return nil }
            var hashes: [UInt64] = []
            hashes.reserveCapacity(screen.rowHashes.count)
            for text in screen.rowHashes {
                guard text.utf8.count == 16, text.utf8.allSatisfy(\.isHexDigit), let hash = UInt64(text, radix: 16)
                else { return nil }
                hashes.append(hash)
            }
            return TerminalScreenDigest(generation: generation, offset: offset, version: screen.version,
                                        alternate: screen.alt, cols: screen.cols, rows: screen.rows,
                                        cursorX: screen.cursor[0], cursorY: screen.cursor[1], rowHashes: hashes)
        }
    }
}

private extension UInt8 {
    /// An ASCII hex digit (`0-9`, `a-f`, `A-F`): no sign, unlike `UInt64(_:radix:)`.
    var isHexDigit: Bool {
        (0x30...0x39).contains(self) || (0x41...0x46).contains(self) || (0x61...0x66).contains(self)
    }
}
