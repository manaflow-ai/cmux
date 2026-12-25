import CmuxNextCompat
import Foundation

/// What waits behind a file or image paste that still uploads to this terminal: typed keys and pasted text, so
/// `cp ⌘V folder⏎` reaches the program in the order it was typed. Resizes, focus and mouse reports never wait, and
/// neither does another terminal: each session's writer owns one. No clock of its own: the transfer client gives an
/// upload that stopped up (30 s without an answer), and Ctrl-C ends one at once.
nonisolated struct TerminalPasteHold {
    /// What the writer does next, in order.
    enum Step {
        /// `echoes`: predictive local echo hears of these bytes only now (``TerminalOutgoing/keysBehindPaste(_:)``).
        case write(Data, echoes: Bool)
        /// Starts this paste; it ends with ``ended(_:failed:)`` and the same number.
        case start(TerminalOutgoing, id: Int)
        /// Ends the running paste: its end is not reported any more.
        case cancel
        /// This many pastes are over: done, failed, cancelled or dropped (``TerminalPastesUnderway``).
        case over(Int)
        /// The typed tail no longer says what the program's input holds.
        case forgetTyped
    }

    private var running: Int?
    private var lastID = 0
    private var held: [TerminalOutgoing] = []

    /// Whether a paste uploads: without one, bytes go straight out.
    var isHolding: Bool { running != nil }
    /// What waits behind the running paste.
    var waiting: [TerminalOutgoing] { held }

    /// Typed bytes for the program, or a paste.
    mutating func take(_ item: TerminalOutgoing) -> [Step] {
        guard running != nil else { return begin(item) }
        if let (data, echoes) = item.typed, TerminalKeyBytes.isInterrupt(data) {
            // As a person expects of Ctrl-C: the upload and everything typed behind it are gone.
            let pastes = 1 + held.count(where: { $0.typed == nil })
            running = nil
            held = []
            return [.cancel, .over(pastes), .forgetTyped, .write(data, echoes: echoes)]
        }
        held.append(item)
        return []
    }

    /// Paste `id` ended. After a failed one only the text up to the first Return goes out: the line whose file never
    /// came must not run, and what was typed after it was for whatever that line would have left behind.
    mutating func ended(_ id: Int, failed: Bool) -> [Step] {
        guard id == running else { return [] }
        running = nil
        let waiting = failed ? TerminalKeyBytes.beforeReturn(held) : held
        var steps: [Step] = [.over(1 + held.count(where: { $0.typed == nil }) - waiting.count(where: { $0.typed == nil }))]
        if failed { steps.append(.forgetTyped) }
        held = []
        for item in waiting {
            if running == nil { steps += begin(item) } else { held.append(item) }
        }
        return steps
    }

    private mutating func begin(_ item: TerminalOutgoing) -> [Step] {
        if let (data, echoes) = item.typed { return [.write(data, echoes: echoes)] }
        lastID += 1
        running = lastID
        return [.start(item, id: lastID)]
    }
}

/// How many pastes this terminal was handed that are not over. Read on the main thread, where keys and pastes both
/// start, so a key typed after a paste sees it; the session's writer counts down.
nonisolated final class TerminalPastesUnderway: Sendable {
    private let count = Atomic<Int>(0)

    /// What the writer holds behind the running paste, for a view that is replaced meanwhile. Written only while a paste
    /// runs: a key typed without one never comes here.
    private let waiting = Mutex<[TerminalOutgoing]>([])

    var any: Bool { count.load(ordering: .relaxed) > 0 }
    func holds(_ items: [TerminalOutgoing]) { waiting.withLock { $0 = items } }
    /// The text behind the running paste that may still go out although its file never came: up to the first Return, as
    /// after a failed one (``TerminalPasteHold/ended(_:failed:)``), and up to the next paste.
    var textWithoutPaste: [Data] {
        TerminalKeyBytes.beforeReturn(waiting.withLock { $0 }).prefix { $0.typed != nil }.compactMap { $0.typed?.data }
    }
    func began() { _ = count.add(1, ordering: .relaxed) }
    func over(_ pastes: Int) { _ = count.subtract(pastes, ordering: .relaxed) }
}

private nonisolated extension TerminalOutgoing {
    /// What a person typed or pasted as text, and whether local echo has yet to hear of it; nil for a paste.
    var typed: (data: Data, echoes: Bool)? {
        switch self {
        case .bytes(let data): (data, false)
        case .keysBehindPaste(let data): (data, true)
        default: nil
        }
    }
}

/// Reads typed keys as Ghostty encoded them, only while a paste uploads.
nonisolated enum TerminalKeyBytes {
    /// Ctrl-C alone, as the program asked for its keys: a control byte, the Kitty protocol, or xterm's
    /// `modifyOtherKeys`.
    static func isInterrupt(_ data: Data) -> Bool {
        let bytes = Array(data)
        if bytes == [0x03] { return true }
        guard let (key, end) = sequence(bytes[...]), key.length == bytes.count else { return false }
        let control = { (field: [Int?]?) in
            // The field is 1 + the modifiers; the locks do not matter. A second number is the event: a press only.
            guard let modifiers = field?.first ?? nil else { return false }
            return (modifiers - 1) & 0b11_1111 == 0b100 && ((field?.dropFirst().first ?? nil) ?? 1) == 1
        }
        switch end {
        case UInt8(ascii: "u"):
            let codes = key.fields.first ?? []
            // The key itself, or the one at its place on a Latin keyboard (the third number).
            return (codes.first == 99 || (codes.count > 2 && codes[2] == 99)) && control(key.fields.dropFirst().first)
        case UInt8(ascii: "~"):
            return key.fields.count == 3 && key.fields[0] == [27] && key.fields[2] == [99] && control(key.fields[1])
        default: return false
        }
    }

    /// `items` up to the first Return that would run a line, without it and without what follows, pastes included. A
    /// Return inside a bracketed paste is text and stays.
    static func beforeReturn(_ items: [TerminalOutgoing]) -> [TerminalOutgoing] {
        var bracketed = false
        var kept: [TerminalOutgoing] = []
        for item in items {
            guard let data = item.typed?.data else {
                kept.append(item)
                continue
            }
            guard let end = returnOffset(in: Array(data), bracketed: &bracketed) else {
                kept.append(item)
                continue
            }
            if end > 0 {
                let text = data.prefix(end)
                if case .bytes = item { kept.append(.bytes(text)) } else { kept.append(.keysBehindPaste(text)) }
            }
            break
        }
        return kept
    }

    /// Where the first Return outside a bracketed paste starts.
    private static func returnOffset(in bytes: [UInt8], bracketed: inout Bool) -> Int? {
        var rest = bytes[...]
        while let byte = rest.first {
            var length = 1, isReturn = byte == 0x0D || byte == 0x0A
            if let (key, end) = sequence(rest) {
                length = key.length
                let first = key.fields.first?.first ?? nil
                switch end {
                case UInt8(ascii: "~"):
                    if first == 200 { bracketed = true }
                    if first == 201 { bracketed = false }
                    isReturn = first == 27 && key.fields.count == 3 && key.fields[2] == [13]
                case UInt8(ascii: "u"):
                    // Return or the keypad's Enter: a press or a repeat (the second field's second number), no release.
                    let modifiers = key.fields.dropFirst().first ?? []
                    isReturn = (first == 13 || first == 57414) && (modifiers.count < 2 || modifiers[1] != 3)
                default: isReturn = false
                }
            } else if rest.starts(with: [0x1B, 0x0D]) || rest.starts(with: [0x1B, 0x0A]) {
                (length, isReturn) = (2, true) // Option-Return
            } else if rest.starts(with: [0x1B, 0x4F, 0x4D]) {
                (length, isReturn) = (3, true) // keypad Enter, application mode
            }
            if isReturn, !bracketed { return rest.startIndex }
            rest = rest.dropFirst(length)
        }
        return nil
    }

    private static let digits = UInt8(ascii: "0")...UInt8(ascii: "9")

    /// The `ESC [ … u` or `ESC [ … ~` key that `bytes` starts with: its length, and its numbers by `;` and `:`.
    private static func sequence(_ bytes: ArraySlice<UInt8>) -> (key: (length: Int, fields: [[Int?]]), end: UInt8)? {
        guard bytes.starts(with: [0x1B, 0x5B]) else { return nil }
        let body = bytes.dropFirst(2).prefix { digits.contains($0) || $0 == UInt8(ascii: ";") || $0 == UInt8(ascii: ":") }
        guard let end = bytes.dropFirst(2 + body.count).first, end == UInt8(ascii: "u") || end == UInt8(ascii: "~") else { return nil }
        let fields = body.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false).map { field in
            field.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false).map { Int(String(decoding: $0, as: UTF8.self)) }
        }
        return ((body.count + 3, fields), end)
    }
}
