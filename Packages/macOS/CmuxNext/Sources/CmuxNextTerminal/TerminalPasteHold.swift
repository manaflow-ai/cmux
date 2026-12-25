import Foundation

/// What waits behind a file or image paste that still uploads to this terminal: typed keys and pasted text, so
/// `cp ⌘V folder⏎` reaches the program in the order it was typed. Resizes, focus and mouse reports never wait, and
/// neither does another terminal: each session's writer owns one. No clock of its own: the transfer client gives an
/// upload that stopped up (30 s without an answer), and Ctrl-C ends one at once.
nonisolated struct TerminalPasteHold {
    /// What the writer does next, in order.
    enum Step {
        case write(Data)
        /// Starts this paste; it ends with ``ended(_:failed:)`` and the same number.
        case start(TerminalOutgoing, id: Int)
        /// Ends the running paste: its end is not reported any more.
        case cancel
        /// The typed tail no longer says what the program's input holds.
        case forgetTyped
    }

    private var running: Int?
    private var lastID = 0
    private var held: [TerminalOutgoing] = []

    /// Whether a paste uploads: without one, bytes go straight out.
    var isHolding: Bool { running != nil }

    /// Bytes for the program (``TerminalOutgoing/bytes(_:)``) or a paste.
    mutating func take(_ item: TerminalOutgoing) -> [Step] {
        guard running != nil else { return begin(item) }
        if case .bytes(let data) = item {
            if TerminalInputBytes.isReport(data) { return [.write(data)] }
            if TerminalInputBytes.isInterrupt(data) {
                // As a person expects of Ctrl-C: the upload and everything typed behind it are gone.
                running = nil
                held = []
                return [.cancel, .forgetTyped, .write(data)]
            }
        }
        held.append(item)
        return []
    }

    /// Paste `id` ended. After a failed one the held keys go out without their Returns: a line whose file never came
    /// must not run.
    mutating func ended(_ id: Int, failed: Bool) -> [Step] {
        guard id == running else { return [] }
        running = nil
        let waiting = failed ? TerminalInputBytes.withoutReturns(held) : held
        held = []
        var steps: [Step] = failed && !waiting.isEmpty ? [.forgetTyped] : []
        for item in waiting {
            if running == nil { steps += begin(item) } else { held.append(item) }
        }
        return steps
    }

    private mutating func begin(_ item: TerminalOutgoing) -> [Step] {
        if case .bytes(let data) = item { return [.write(data)] }
        lastID += 1
        running = lastID
        return [.start(item, id: lastID)]
    }
}

/// Reads what Ghostty encoded for the program, only while a paste uploads.
nonisolated enum TerminalInputBytes {
    /// A mouse report (X10, SGR, urxvt) or a focus report, alone: nothing a person typed.
    static func isReport(_ data: Data) -> Bool {
        var rest = Array(data)[...]
        guard !rest.isEmpty else { return false }
        while !rest.isEmpty {
            guard rest.starts(with: [0x1B, 0x5B]) else { return false }
            rest = rest.dropFirst(2)
            switch rest.first {
            case UInt8(ascii: "I"), UInt8(ascii: "O"): rest = rest.dropFirst()
            case UInt8(ascii: "M"):
                guard rest.count >= 4 else { return false }
                rest = rest.dropFirst(4)
            default:
                let sgr = rest.first == UInt8(ascii: "<")
                if sgr { rest = rest.dropFirst() }
                let numbers = rest.prefix { $0 == UInt8(ascii: ";") || digits.contains($0) }
                rest = rest.dropFirst(numbers.count)
                guard numbers.split(separator: UInt8(ascii: ";")).count == 3, let end = rest.first,
                      end == UInt8(ascii: "M") || (sgr && end == UInt8(ascii: "m")) else { return false }
                rest = rest.dropFirst()
            }
        }
        return true
    }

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

    /// `items` with no Return left that would run a line. One inside a bracketed paste is text and stays.
    static func withoutReturns(_ items: [TerminalOutgoing]) -> [TerminalOutgoing] {
        var bracketed = false
        return items.compactMap { item in
            guard case .bytes(let data) = item else { return item }
            var kept = Data()
            var rest = Array(data)[...]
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
                    case UInt8(ascii: "u"): isReturn = first == 13 || first == 57414 // Return, keypad Enter
                    default: isReturn = false
                    }
                } else if rest.starts(with: [0x1B, 0x0D]) || rest.starts(with: [0x1B, 0x0A]) {
                    (length, isReturn) = (2, true) // Option-Return
                } else if rest.starts(with: [0x1B, 0x4F, 0x4D]) {
                    (length, isReturn) = (3, true) // keypad Enter, application mode
                }
                if !isReturn || bracketed { kept.append(contentsOf: rest.prefix(length)) }
                rest = rest.dropFirst(length)
            }
            return kept.isEmpty ? nil : .bytes(kept)
        }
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
