public import Foundation

/// Tells what the person did in a terminal view (a key, a paste, a click) from what the view sends by
/// itself: focus reports, the pointer moving over it with no button held, and its answers to the
/// program's queries (colors, cursor position, device attributes, modes). A viewer's size rule reads it
/// (``TerminalAttachMachine``):
/// the viewer attaches with no size and never sizes the terminal because it was opened, shown, focused or
/// resized. It takes the size when the person types, pastes or clicks in it or uses Take over, keeps it as
/// any view does until another client sizes the terminal, and after a new attach needs input again.
public nonisolated enum TerminalPersonInput {
    /// Whether `data` holds anything the person did.
    public static func isFromPerson(_ data: Data) -> Bool {
        var rest = [UInt8](data)[...]
        while !rest.isEmpty {
            guard let length = ownReport(rest) else { return true }
            rest = rest.dropFirst(length)
        }
        return false
    }

    /// The length of the report `bytes` starts with, nil when it starts with anything else.
    private static func ownReport(_ bytes: ArraySlice<UInt8>) -> Int? {
        let bytes = Array(bytes)
        guard bytes.count > 2, bytes[0] == 0x1B else { return nil }
        switch bytes[1] {
        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"): return stringEnd(bytes)
        case UInt8(ascii: "["): break
        default: return nil
        }
        guard let end = bytes.indices.dropFirst(2).first(where: { (0x40...0x7E).contains(bytes[$0]) }) else { return nil }
        let parameters = String(decoding: bytes[2..<end], as: UTF8.self)
        let isReport = switch bytes[end] {
        case UInt8(ascii: "I"), UInt8(ascii: "O"): parameters.isEmpty
        case UInt8(ascii: "c"), UInt8(ascii: "n"), UInt8(ascii: "t"), UInt8(ascii: "y"): true
        // `row;column`; Shift-F3 and its like are `1;modifier`, which no answer needs told apart here.
        case UInt8(ascii: "R"): parameters.contains(";")
        case UInt8(ascii: "u"): parameters.hasPrefix("?")
        case UInt8(ascii: "M"): isHover(parameters)
        default: false
        }
        return isReport ? end + 1 : nil
    }

    /// An OSC, DCS or APC string through its end (BEL or ST).
    private static func stringEnd(_ bytes: [UInt8]) -> Int? {
        for index in bytes.indices.dropFirst(2) {
            if bytes[index] == 0x07 { return index + 1 }
            if bytes[index] == 0x1B, index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "\\") { return index + 2 }
        }
        return nil
    }

    /// An SGR mouse report (`<button;column;row`) of motion with no button held.
    private static func isHover(_ parameters: String) -> Bool {
        guard parameters.hasPrefix("<"), let button = parameters.dropFirst().split(separator: ";").first.flatMap({ Int($0) }) else { return false }
        return button & 32 != 0 && button & 3 == 3 && button & 64 == 0
    }
}
