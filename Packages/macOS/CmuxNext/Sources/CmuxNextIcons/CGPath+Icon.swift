public import CoreGraphics

/// Parses the pack's path data: absolute M, L, C and Z, numbers separated by
/// spaces or commas. Anything else (relative commands, arcs, quadratics)
/// returns nil.
public nonisolated extension CGPath {
    /// The path for pack path data, or nil when it is not in the pack format.
    static func icon(_ d: String) -> CGPath? {
        let utf8 = d.utf8
        let path = CGMutablePath()
        var command: UInt8 = 0
        var a0: CGFloat = 0, a1: CGFloat = 0, a2: CGFloat = 0
        var a3: CGFloat = 0, a4: CGFloat = 0, a5: CGFloat = 0
        var argCount = 0
        var started = false
        var numberStart: String.UTF8View.Index?
        var prevByte: UInt8 = 0

        func commitNumber(endingAt end: String.UTF8View.Index) -> Bool {
            guard let start = numberStart else { return true }
            numberStart = nil
            guard command != 0, command != 0x5A, let value = Double(d[start..<end]) else { return false }
            let coord = CGFloat(value)
            switch argCount {
            case 0: a0 = coord
            case 1: a1 = coord
            case 2: a2 = coord
            case 3: a3 = coord
            case 4: a4 = coord
            default: a5 = coord
            }
            argCount += 1
            let needed = command == 0x43 ? 6 : 2
            guard argCount == needed else { return true }
            switch command {
            case 0x4D: // M
                path.move(to: CGPoint(x: a0, y: a1))
                started = true
                command = 0x4C // implicit L
            case 0x4C: // L
                guard started else { return false }
                path.addLine(to: CGPoint(x: a0, y: a1))
            default: // C
                guard started else { return false }
                path.addCurve(to: CGPoint(x: a4, y: a5), control1: CGPoint(x: a0, y: a1), control2: CGPoint(x: a2, y: a3))
            }
            argCount = 0
            return true
        }

        var index = utf8.startIndex
        while index < utf8.endIndex {
            let byte = utf8[index]
            switch byte {
            case 0x4D, 0x4C, 0x43, 0x5A: // M, L, C, Z
                guard commitNumber(endingAt: index), argCount == 0 else { return nil }
                command = byte
                if byte == 0x5A {
                    guard started else { return nil }
                    path.closeSubpath()
                }
            case 0x20, 0x2C, 0x09, 0x0A, 0x0D: // space, comma, tab, LF, CR
                guard commitNumber(endingAt: index) else { return nil }
            case 0x2D: // '-'
                if numberStart != nil, prevByte != 0x65, prevByte != 0x45 {
                    guard commitNumber(endingAt: index) else { return nil }
                }
                if numberStart == nil { numberStart = index }
            case 0x30...0x39, 0x2E, 0x2B, 0x65, 0x45: // 0-9, ., +, e, E
                if numberStart == nil { numberStart = index }
            default:
                return nil
            }
            prevByte = byte
            utf8.formIndex(after: &index)
        }
        guard commitNumber(endingAt: utf8.endIndex) else { return nil }
        return started && argCount == 0 ? path : nil
    }
}
