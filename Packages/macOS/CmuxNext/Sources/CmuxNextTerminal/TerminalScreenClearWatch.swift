import Foundation

/// Which parsed output chunks hold a full clear of the screen (``TerminalOutputLane``): ED 2 (ESC `[` `2` `J`), or ED 0
/// (ESC `[` `J`, ESC `[` `0` `J`) with the cursor at home (ESC `[` `H`, ESC `[` `1` `;` `1` `H`, or the same with `f`)
/// and nothing printed since, as Ghostty counts a full clear (docs/ghostty-fork.md, "A clear does not draw the grid").
/// A program that draws its own picture on the primary screen (an inline agent TUI) answers each new grid with one,
/// then repaints. A shell's prompt redraw is no full clear: it erases from where its prompt is.
///
/// A PTY read can cut a sequence anywhere: its start is carried to the next chunk. One `memchr` to each ESC, so output
/// with no escapes is one scan.
nonisolated struct TerminalScreenClearWatch {
    /// What the scan is inside: nothing, an escape after its ESC, or a CSI after its `[`.
    private static let ground: UInt8 = 0, escape: UInt8 = 1, csi: UInt8 = 2

    /// The escape the last chunk ended inside (``ground``, ``escape`` or ``csi``).
    private var inside = TerminalScreenClearWatch.ground
    /// The parameter and intermediate bytes of the CSI that is open: the last four, and how many came.
    private var parameters: UInt32 = 0
    private var parameterCount = 0
    /// The cursor is at home: a cursor home was parsed and nothing since moved the cursor or printed.
    private var atHome = false

    /// Whether `data`, parsed after the chunks given before it, holds a full clear of the screen.
    mutating func clears(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return false }
            var cleared = false
            var index = 0
            while index < bytes.count {
                if inside == Self.ground {
                    // To the next ESC. What is printed on the way moves the cursor from home.
                    guard let found = memchr(base + index, 0x1B, bytes.count - index) else {
                        atHome = false
                        break
                    }
                    let escape = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
                    if escape > index { atHome = false }
                    index = escape + 1
                    inside = Self.escape
                    continue
                }
                let byte = bytes[index]
                index += 1
                if inside == Self.escape {
                    if byte == 0x5B {
                        inside = Self.csi
                        parameters = 0
                        parameterCount = 0
                    } else if byte != 0x1B { // ESC again: the newer one counts
                        // Another escape (a title, a charset, a cursor save): the cursor may have moved.
                        inside = Self.ground
                        atHome = false
                    }
                } else if byte >= 0x20, byte <= 0x3F {
                    parameters = parameters << 8 | UInt32(byte)
                    parameterCount += 1
                } else if byte == 0x1B {
                    // The CSI was cut off by a new escape.
                    inside = Self.escape
                    atHome = false
                } else {
                    inside = Self.ground
                    if ends(with: byte) { cleared = true }
                }
            }
            return cleared
        }
    }

    /// The CSI that is open ends with `ending`: whether it is a full clear of the screen. Keeps where the cursor is.
    private mutating func ends(with ending: UInt8) -> Bool {
        switch ending {
        case 0x4A: // J, erase in display: the cursor stays where it is
            if has("2") { return true }
            return (parameterCount == 0 || has("0")) && atHome
        case 0x48, 0x66: // H and f, cursor position
            atHome = parameterCount == 0 || has("1") || has(";") || has("1;1") || has(";1") || has("1;")
            return false
        case 0x6D, 0x68, 0x6C: // m, h, l: colours and modes leave the cursor where it is
            return false
        default:
            atHome = false
            return false
        }
    }

    /// Whether the open CSI's parameter bytes are exactly `text` (at most four bytes).
    private func has(_ text: StaticString) -> Bool {
        guard parameterCount == text.utf8CodeUnitCount, parameterCount <= 4 else { return false }
        var wanted: UInt32 = 0
        text.withUTF8Buffer { for byte in $0 { wanted = wanted << 8 | UInt32(byte) } }
        return parameters == wanted
    }
}

/// Which new grid a terminal's program answered by clearing its primary screen: the output lane's side of what a zoom
/// keeps a terminal's picture for (``TerminalFramePresenter/keepsForRepaint(_:of:age:)``). Output is read for a clear
/// only for ``length`` after a grid went, and until one is found, so output at rest costs the lane one comparison a
/// chunk. Touched only on the lane's queue.
nonisolated struct TerminalClearAfterGrid {
    /// How long after a new grid a full clear counts as the program's answer to it (ns of uptime): one second.
    static let length: UInt64 = 1_000_000_000

    private var watch = TerminalScreenClearWatch()
    /// The grid (the time it went) whose answer is read, and whether its reading is over.
    private var reading: UInt64 = 0
    private var over = false

    /// After the lane parsed `data`: whether it holds the program's full clear of the primary screen in answer to the
    /// grid that went at `went` (ns of uptime; 0: none went yet). True once a grid at most.
    /// - Parameters:
    ///   - alternateScreen: A full-screen program draws the screen after `data` (``TerminalOutputLane``): its clears
    ///     are its own, and no size waits for it.
    ///   - now: The uptime now (ns); read only while a grid's answer is read.
    mutating func answers(_ data: Data, gridWentAt went: UInt64, alternateScreen: Bool, now: () -> UInt64) -> Bool {
        guard went != 0 else { return false }
        if reading != went {
            watch = TerminalScreenClearWatch()
            reading = went
            over = false
        }
        guard !over else { return false }
        let time = now()
        guard time < went || time - went <= Self.length else {
            over = true
            return false
        }
        guard watch.clears(data), !alternateScreen else { return false }
        over = true
        return true
    }
}
