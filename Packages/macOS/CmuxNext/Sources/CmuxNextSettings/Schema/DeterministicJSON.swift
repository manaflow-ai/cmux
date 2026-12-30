import Foundation

/// A JSON writer whose output does not depend on the toolchain, for the files
/// the exports check in (`schemas/settings/settings-schema.json`,
/// `docs/mdm/com.manaflow.cmux.json`). Foundation's `JSONSerialization`
/// prints doubles differently across Xcode releases (`0.1` on Xcode 26,
/// `0.10000000000000001` on Xcode 27), which made those files stale on one
/// toolchain or the other. This writer formats every number itself, in the
/// shortest form that reads back to the same `Double`, and keeps the layout
/// `JSONSerialization` used (`"key" : value`, two-space indent, sorted keys,
/// unescaped slashes), so the files change only where a number was long.
public struct DeterministicJSON {
    public init() {}

    public nonisolated enum Failure: Error, Equatable {
        /// JSON has no form for NaN or infinity.
        case nonFiniteNumber
        /// A value that is not a JSON type (the name of its type).
        case unsupportedValue(String)
    }

    /// `object` (Foundation JSON types: dictionaries with `String` keys,
    /// arrays, `String`, `Bool`, integers, `Double`, `NSNull`) as JSON text.
    /// Keys are sorted by `keyOrder`. `pretty` uses the
    /// `JSONSerialization` `.prettyPrinted` layout.
    private static let hexDigits: [UInt8] = [
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
        0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
    ]
    private static let indentLines: [[UInt8]] = (0...16).map { depth in
        var bytes = [UInt8](repeating: 0x20, count: 1 + depth * 2)
        bytes[0] = 0x0A
        return bytes
    }
    private static let nullBytes: [UInt8] = [0x6E, 0x75, 0x6C, 0x6C]
    private static let trueBytes: [UInt8] = [0x74, 0x72, 0x75, 0x65]
    private static let falseBytes: [UInt8] = [0x66, 0x61, 0x6C, 0x73, 0x65]
    private static let prettyColonBytes: [UInt8] = [0x20, 0x3A, 0x20]

    public func string(_ object: Any, pretty: Bool) throws -> String {
        var out: [UInt8] = []
        out.reserveCapacity(256)
        try writeBytes(object, pretty: pretty, indent: 0, into: &out)
        return String(decoding: out, as: UTF8.self)
    }

    /// The shortest decimal text that reads back to `value` (Swift's
    /// round-trip `description`, which the standard library computes the same
    /// way on every platform). Whole numbers below 1e15 print without a
    /// fraction (`1`, not `1.0`); exponents drop the sign and padding Swift
    /// adds (`1e-7`, not `1e-07`).
    public func number(_ value: Double) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(24)
        try writeNumberBytes(value, into: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    private func writeNumberBytes(_ value: Double, into out: inout [UInt8]) throws {
        guard value.isFinite else { throw Failure.nonFiniteNumber }
        if value == value.rounded(), abs(value) < 1e15 {
            Self.writeInt64(Int64(value), into: &out)
            return
        }
        let text = value.description
        let utf8 = text.utf8
        var expIndex: String.UTF8View.Index?
        var idx = utf8.startIndex
        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b == 0x65 || b == 0x45 {
                expIndex = idx
                break
            }
            utf8.formIndex(after: &idx)
        }
        guard let e = expIndex, let exponent = Int(text[text.index(after: e)...]) else {
            out.append(contentsOf: utf8)
            return
        }
        out.append(contentsOf: utf8[..<e])
        out.append(0x65) // 'e'
        Self.writeInt64(Int64(exponent), into: &out)
    }

    private static func writeInt64(_ value: Int64, into out: inout [UInt8]) {
        if value == 0 {
            out.append(0x30)
            return
        }
        var mag: UInt64
        if value < 0 {
            out.append(0x2D)
            mag = value.magnitude
        } else {
            mag = UInt64(value)
        }
        var digits = [UInt8](repeating: 0, count: 20)
        var count = 0
        while mag > 0 {
            digits[count] = UInt8(0x30 + (mag % 10))
            mag /= 10
            count += 1
        }
        var i = count - 1
        while i >= 0 {
            out.append(digits[i])
            i -= 1
        }
    }

    private static func appendNewlineIndent(_ depth: Int, into out: inout [UInt8]) {
        if depth >= 0 && depth < indentLines.count {
            out.append(contentsOf: indentLines[depth])
        } else {
            out.append(0x0A)
            if depth > 0 {
                out.append(contentsOf: repeatElement(0x20, count: depth * 2))
            }
        }
    }

    func write(_ value: Any, pretty: Bool, indent: Int, into out: inout String) throws {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        try writeBytes(value, pretty: pretty, indent: indent, into: &bytes)
        out.append(String(decoding: bytes, as: UTF8.self))
    }

    private func writeBytes(_ value: Any, pretty: Bool, indent: Int, into out: inout [UInt8]) throws {
        switch value {
        case let text as String:
            Self.quoteBytes(text, into: &out)
        case is NSNull:
            out.append(contentsOf: Self.nullBytes)
        case let members as [String: Any]:
            out.append(0x7B) // '{'
            if members.isEmpty {
                if pretty {
                    out.append(0x0A)
                    Self.appendNewlineIndent(indent, into: &out)
                }
            } else {
                var keys = Array(members.keys)
                if keys.count > 1 {
                    keys.sort(by: keyOrder)
                }
                let innerIndent = indent + 1
                var first = true
                for key in keys {
                    if !first { out.append(0x2C) }
                    first = false
                    if pretty { Self.appendNewlineIndent(innerIndent, into: &out) }
                    Self.quoteBytes(key, into: &out)
                    if pretty {
                        out.append(contentsOf: Self.prettyColonBytes)
                    } else {
                        out.append(0x3A)
                    }
                    if let member = members[key] {
                        try writeBytes(member, pretty: pretty, indent: innerIndent, into: &out)
                    } else {
                        try writeBytes(members[key] as Any, pretty: pretty, indent: innerIndent, into: &out)
                    }
                }
                if pretty { Self.appendNewlineIndent(indent, into: &out) }
            }
            out.append(0x7D) // '}'
        case let items as [Any]:
            out.append(0x5B) // '['
            if items.isEmpty {
                if pretty {
                    out.append(0x0A)
                    Self.appendNewlineIndent(indent, into: &out)
                }
            } else {
                let innerIndent = indent + 1
                var first = true
                for item in items {
                    if !first { out.append(0x2C) }
                    first = false
                    if pretty { Self.appendNewlineIndent(innerIndent, into: &out) }
                    try writeBytes(item, pretty: pretty, indent: innerIndent, into: &out)
                }
                if pretty { Self.appendNewlineIndent(indent, into: &out) }
            }
            out.append(0x5D) // ']'
        default:
            try writeScalarBytes(value, into: &out)
        }
    }

    /// Case-insensitive order, ties broken by exact scalar order: the order
    /// `JSONSerialization` `.sortedKeys` gave the checked-in files
    /// (`DisableAutoUpdate` sorts among the `d` keys), computed here with
    /// locale-free Swift string operations so it cannot move either.
    func keyOrder(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.utf8
        let b = rhs.utf8
        var i = a.startIndex
        var j = b.startIndex
        let aEnd = a.endIndex
        let bEnd = b.endIndex
        var tieBreak: Int8 = 0
        while i < aEnd && j < bEnd {
            let ba = a[i]
            let bb = b[j]
            if ba >= 0x80 || bb >= 0x80 {
                let (la, lb) = (lhs.lowercased(), rhs.lowercased())
                if la != lb { return la.unicodeScalars.lexicographicallyPrecedes(lb.unicodeScalars) }
                return lhs.unicodeScalars.lexicographicallyPrecedes(rhs.unicodeScalars)
            }
            if tieBreak == 0 && ba != bb {
                tieBreak = ba < bb ? -1 : 1
            }
            let la = (ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba
            let lb = (bb >= 0x41 && bb <= 0x5A) ? (bb | 0x20) : bb
            if la != lb { return la < lb }
            a.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        if i != aEnd || j != bEnd {
            return i == aEnd
        }
        return tieBreak < 0
    }

    /// Exact native types first: on Darwin `as? Bool` also matches a boxed
    /// number, so the type is compared, not cast.
    func scalar(_ value: Any) throws -> String {
        var bytes: [UInt8] = []
        try writeScalarBytes(value, into: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    private func writeScalarBytes(_ value: Any, into out: inout [UInt8]) throws {
        switch ObjectIdentifier(type(of: value)) {
        case ObjectIdentifier(Bool.self):
            if let flag = value as? Bool {
                out.append(contentsOf: flag ? Self.trueBytes : Self.falseBytes)
                return
            }
        case ObjectIdentifier(Int.self):
            if let intVal = value as? Int {
                Self.writeInt64(Int64(intVal), into: &out)
                return
            }
        case ObjectIdentifier(Double.self):
            if let double = value as? Double {
                try writeNumberBytes(double, into: &out)
                return
            }
        case ObjectIdentifier(Float.self):
            if let float = value as? Float {
                try writeNumberBytes(Double(float), into: &out)
                return
            }
        case ObjectIdentifier(CGFloat.self):
            if let cgFloat = value as? CGFloat {
                try writeNumberBytes(Double(cgFloat), into: &out)
                return
            }
        default: break
        }
        if let integer = value as? any BinaryInteger {
            out.append(contentsOf: String(describing: integer).utf8)
            return
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                out.append(contentsOf: number.boolValue ? Self.trueBytes : Self.falseBytes)
                return
            }
            if CFNumberIsFloatType(number) {
                try writeNumberBytes(number.doubleValue, into: &out)
            } else {
                out.append(contentsOf: number.stringValue.utf8)
            }
            return
        }
        throw Failure.unsupportedValue(String(describing: type(of: value)))
    }

    func quote(_ text: String, into out: inout String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count + 2)
        Self.quoteBytes(text, into: &bytes)
        out.append(String(decoding: bytes, as: UTF8.self))
    }

    private static func quoteBytes(_ text: String, into out: inout [UInt8]) {
        out.append(0x22) // '"'
        let utf8 = text.utf8
        let usedFast = utf8.withContiguousStorageIfAvailable { buf -> Bool in
            var spanStart = 0
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b == 0x22 || b == 0x5C || b < 0x20 {
                    if i > spanStart {
                        out.append(contentsOf: buf[spanStart..<i])
                    }
                    appendEscapedControl(b, into: &out)
                    spanStart = i + 1
                }
                i += 1
            }
            if spanStart < count {
                out.append(contentsOf: buf[spanStart..<count])
            }
            return true
        }
        if usedFast != true {
            var spanStart = utf8.startIndex
            var i = spanStart
            let end = utf8.endIndex
            while i < end {
                let b = utf8[i]
                if b == 0x22 || b == 0x5C || b < 0x20 {
                    if i > spanStart {
                        out.append(contentsOf: utf8[spanStart..<i])
                    }
                    appendEscapedControl(b, into: &out)
                    utf8.formIndex(after: &i)
                    spanStart = i
                } else {
                    utf8.formIndex(after: &i)
                }
            }
            if spanStart < end {
                out.append(contentsOf: utf8[spanStart..<end])
            }
        }
        out.append(0x22) // '"'
    }

    private static func appendEscapedControl(_ byte: UInt8, into out: inout [UInt8]) {
        out.append(0x5C) // '\'
        switch byte {
        case 0x22: out.append(0x22)
        case 0x5C: out.append(0x5C)
        case 0x0A: out.append(0x6E)
        case 0x0D: out.append(0x72)
        case 0x09: out.append(0x74)
        case 0x08: out.append(0x62)
        case 0x0C: out.append(0x66)
        default:
            out.append(0x75) // 'u'
            out.append(0x30)
            out.append(0x30)
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
    }
}
