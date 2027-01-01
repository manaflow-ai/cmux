import Foundation

public extension JSONValue {
    /// Parses strict UTF-8 JSON bytes (including top-level fragments) directly into ``JSONValue``
    /// without allocating an intermediate `JSONSerialization` Objective-C object graph or running
    /// Swift dynamic casts (`tryCast`).
    nonisolated static func parseUTF8(_ buffer: UnsafeBufferPointer<UInt8>) throws -> JSONValue {
        var parser = UTF8JSONParser(buffer: buffer)
        let value = try parser.parseRoot()
        return value
    }

    /// Parses strict JSON text directly from its UTF-8 buffer without copying to `Data`.
    nonisolated static func parse(utf8 text: String) throws -> JSONValue {
        var copy = text
        return try copy.withUTF8 { try parseUTF8($0) }
    }
}

private nonisolated struct UTF8JSONParser {
    private static let maxDepth = 512

    private let buffer: UnsafeBufferPointer<UInt8>
    private let count: Int
    private var index = 0

    init(buffer: UnsafeBufferPointer<UInt8>) {
        self.buffer = buffer
        self.count = buffer.count
    }

    mutating func parseRoot() throws -> JSONValue {
        if count >= 3 && buffer[0] == 0xEF && buffer[1] == 0xBB && buffer[2] == 0xBF {
            index = 3
        }
        skipWhitespace()
        guard index < count else { throw Self.corrupt() }
        let value = try parseValue(depth: 0)
        skipWhitespace()
        guard index == count else { throw Self.corrupt() }
        return value
    }

    private mutating func parseValue(depth: Int) throws -> JSONValue {
        guard depth <= Self.maxDepth else { throw Self.corrupt() }
        skipWhitespace()
        guard index < count else { throw Self.corrupt() }
        switch buffer[index] {
        case 0x7B: // {
            return try parseObject(depth: depth + 1)
        case 0x5B: // [
            return try parseArray(depth: depth + 1)
        case 0x22: // "
            return .string(try parseString())
        case 0x74: // t
            try expectBytes(0x74, 0x72, 0x75, 0x65) // true
            return .bool(true)
        case 0x66: // f
            try expectBytes(0x66, 0x61, 0x6C, 0x73, 0x65) // false
            return .bool(false)
        case 0x6E: // n
            try expectBytes(0x6E, 0x75, 0x6C, 0x6C) // null
            return .null
        case 0x2D, 0x30...0x39: // - or 0..9
            return .number(try parseNumber())
        default:
            throw Self.corrupt()
        }
    }

    private mutating func parseObject(depth: Int) throws -> JSONValue {
        guard depth <= Self.maxDepth else { throw Self.corrupt() }
        index += 1 // consume {
        skipWhitespace()
        guard index < count else { throw Self.corrupt() }
        if buffer[index] == 0x7D { // }
            index += 1
            return .object([:])
        }
        var members: [String: JSONValue] = [:]
        while index < count {
            skipWhitespace()
            guard index < count, buffer[index] == 0x22 else { throw Self.corrupt() }
            let key = try parseString()
            skipWhitespace()
            guard index < count, buffer[index] == 0x3A else { throw Self.corrupt() } // :
            index += 1
            members[key] = try parseValue(depth: depth)
            skipWhitespace()
            guard index < count else { throw Self.corrupt() }
            let delim = buffer[index]
            if delim == 0x2C { // ,
                index += 1
                continue
            }
            if delim == 0x7D { // }
                index += 1
                return .object(members)
            }
            throw Self.corrupt()
        }
        throw Self.corrupt()
    }

    private mutating func parseArray(depth: Int) throws -> JSONValue {
        guard depth <= Self.maxDepth else { throw Self.corrupt() }
        index += 1 // consume [
        skipWhitespace()
        guard index < count else { throw Self.corrupt() }
        if buffer[index] == 0x5D { // ]
            index += 1
            return .array([])
        }
        var items: [JSONValue] = []
        while index < count {
            items.append(try parseValue(depth: depth))
            skipWhitespace()
            guard index < count else { throw Self.corrupt() }
            let delim = buffer[index]
            if delim == 0x2C { // ,
                index += 1
                continue
            }
            if delim == 0x5D { // ]
                index += 1
                return .array(items)
            }
            throw Self.corrupt()
        }
        throw Self.corrupt()
    }

    private mutating func parseString() throws -> String {
        index += 1 // consume opening "
        let start = index
        var asciiMask: UInt8 = 0
        while index < count {
            let b = buffer[index]
            if b == 0x22 { // closing "
                let slice = UnsafeBufferPointer(rebasing: buffer[start..<index])
                index += 1
                return try Self.decodeUTF8(slice, asciiOnly: (asciiMask & 0x80) == 0)
            }
            if b == 0x5C { // backslash escape
                return try parseEscapedString(start: start, firstEscape: index, asciiMask: asciiMask)
            }
            if b < 0x20 { throw Self.corrupt() }
            asciiMask |= b
            index += 1
        }
        throw Self.corrupt()
    }

    private mutating func parseEscapedString(start: Int, firstEscape: Int, asciiMask initialMask: UInt8) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(max(64, (firstEscape - start) + 32))
        var asciiMask = initialMask
        var spanStart = start
        index = firstEscape
        while index < count {
            let b = buffer[index]
            if b == 0x22 { // closing "
                if spanStart < index {
                    bytes.append(contentsOf: buffer[spanStart..<index])
                }
                index += 1
                return try bytes.withUnsafeBufferPointer { try Self.decodeUTF8($0, asciiOnly: (asciiMask & 0x80) == 0) }
            }
            if b == 0x5C { // escape
                if spanStart < index {
                    bytes.append(contentsOf: buffer[spanStart..<index])
                }
                index += 1
                guard index < count else { throw Self.corrupt() }
                let esc = buffer[index]
                index += 1
                switch esc {
                case 0x22: bytes.append(0x22) // "
                case 0x5C: bytes.append(0x5C) // \
                case 0x2F: bytes.append(0x2F) // /
                case 0x62: bytes.append(0x08) // b
                case 0x66: bytes.append(0x0C) // f
                case 0x6E: bytes.append(0x0A) // n
                case 0x72: bytes.append(0x0D) // r
                case 0x74: bytes.append(0x09) // t
                case 0x75: // uXXXX
                    let code = try parseHex4()
                    let scalar: UInt32
                    if code >= 0xD800 && code <= 0xDBFF {
                        guard index + 1 < count, buffer[index] == 0x5C, buffer[index + 1] == 0x75 else {
                            throw Self.corrupt()
                        }
                        index += 2
                        let low = try parseHex4()
                        guard low >= 0xDC00 && low <= 0xDFFF else { throw Self.corrupt() }
                        scalar = 0x10000 &+ ((UInt32(code) &- 0xD800) << 10) &+ (UInt32(low) &- 0xDC00)
                    } else if code >= 0xDC00 && code <= 0xDFFF {
                        throw Self.corrupt()
                    } else {
                        scalar = UInt32(code)
                    }
                    if scalar >= 0x80 { asciiMask |= 0x80 }
                    Self.appendUTF8(scalar: scalar, to: &bytes)
                default:
                    throw Self.corrupt()
                }
                spanStart = index
                continue
            }
            if b < 0x20 { throw Self.corrupt() }
            asciiMask |= b
            index += 1
        }
        throw Self.corrupt()
    }

    private mutating func parseHex4() throws -> UInt16 {
        guard index + 4 <= count else { throw Self.corrupt() }
        var result: UInt16 = 0
        for _ in 0..<4 {
            let b = buffer[index]
            index += 1
            let nibble: UInt16
            if b >= 0x30 && b <= 0x39 {
                nibble = UInt16(b &- 0x30)
            } else if b >= 0x41 && b <= 0x46 {
                nibble = UInt16(b &- 0x41 &+ 10)
            } else if b >= 0x61 && b <= 0x66 {
                nibble = UInt16(b &- 0x61 &+ 10)
            } else {
                throw Self.corrupt()
            }
            result = (result << 4) | nibble
        }
        return result
    }

    private mutating func parseNumber() throws -> Double {
        let start = index
        let negative = buffer[index] == 0x2D
        if negative {
            index += 1
            guard index < count else { throw Self.corrupt() }
        }
        let first = buffer[index]
        guard first >= 0x30 && first <= 0x39 else { throw Self.corrupt() }
        var intAccum: UInt64 = 0
        var intDigits = 0
        if first == 0x30 {
            index += 1
            intDigits = 1
            if index < count && buffer[index] >= 0x30 && buffer[index] <= 0x39 {
                throw Self.corrupt()
            }
        } else {
            while index < count {
                let d = buffer[index]
                guard d >= 0x30 && d <= 0x39 else { break }
                intDigits += 1
                if intDigits <= 18 {
                    intAccum = intAccum &* 10 &+ UInt64(d &- 0x30)
                }
                index += 1
            }
        }
        var isFloat = false
        if index < count && buffer[index] == 0x2E { // .
            isFloat = true
            index += 1
            let fracStart = index
            while index < count && buffer[index] >= 0x30 && buffer[index] <= 0x39 {
                index += 1
            }
            guard index > fracStart else { throw Self.corrupt() }
        }
        if index < count && (buffer[index] == 0x65 || buffer[index] == 0x45) { // e or E
            isFloat = true
            index += 1
            if index < count && (buffer[index] == 0x2B || buffer[index] == 0x2D) {
                index += 1
            }
            let expStart = index
            while index < count && buffer[index] >= 0x30 && buffer[index] <= 0x39 {
                index += 1
            }
            guard index > expStart else { throw Self.corrupt() }
        }
        if !isFloat && intDigits <= 18 {
            return negative ? -Double(intAccum) : Double(intAccum)
        }
        let text = String(decoding: buffer[start..<index], as: UTF8.self)
        guard let value = Double(text), value.isFinite else { throw Self.corrupt() }
        return value
    }

    @inline(__always)
    private mutating func skipWhitespace() {
        while index < count {
            let b = buffer[index]
            if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                index += 1
            } else {
                break
            }
        }
    }

    private mutating func expectBytes(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) throws {
        guard index + 4 <= count,
              buffer[index] == b0, buffer[index + 1] == b1,
              buffer[index + 2] == b2, buffer[index + 3] == b3 else {
            throw Self.corrupt()
        }
        index += 4
    }

    private mutating func expectBytes(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8, _ b4: UInt8) throws {
        guard index + 5 <= count,
              buffer[index] == b0, buffer[index + 1] == b1,
              buffer[index + 2] == b2, buffer[index + 3] == b3, buffer[index + 4] == b4 else {
            throw Self.corrupt()
        }
        index += 5
    }

    @inline(__always)
    private static func decodeUTF8(_ slice: UnsafeBufferPointer<UInt8>, asciiOnly: Bool) throws -> String {
        if asciiOnly {
            return String(decoding: slice, as: UTF8.self)
        }
        if #available(macOS 15.0, *) {
            guard let str = String(validating: slice, as: UTF8.self) else {
                throw corrupt()
            }
            return str
        }
        guard let str = String(bytes: slice, encoding: .utf8) else {
            throw corrupt()
        }
        return str
    }

    @inline(__always)
    private static func appendUTF8(scalar: UInt32, to bytes: inout [UInt8]) {
        if scalar < 0x80 {
            bytes.append(UInt8(scalar))
        } else if scalar < 0x800 {
            bytes.append(UInt8(0xC0 | (scalar >> 6)))
            bytes.append(UInt8(0x80 | (scalar & 0x3F)))
        } else if scalar < 0x10000 {
            bytes.append(UInt8(0xE0 | (scalar >> 12)))
            bytes.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
            bytes.append(UInt8(0x80 | (scalar & 0x3F)))
        } else {
            bytes.append(UInt8(0xF0 | (scalar >> 18)))
            bytes.append(UInt8(0x80 | ((scalar >> 12) & 0x3F)))
            bytes.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
            bytes.append(UInt8(0x80 | (scalar & 0x3F)))
        }
    }

    @inline(__always)
    private static func corrupt() -> CocoaError {
        CocoaError(.propertyListReadCorrupt)
    }
}
