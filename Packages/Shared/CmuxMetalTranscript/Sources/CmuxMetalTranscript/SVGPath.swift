import CoreGraphics

/// SVG path data as a path, y down. Every command but an arc, which ends it (KaTeX's outlines have none).
enum SVGPath {
    static func path(_ data: String) -> CGPath {
        let path = CGMutablePath(), bytes = Array(data.utf8)
        var at = 0, point = CGPoint.zero, start = CGPoint.zero
        /// The last command, and its last control point, which `S` and `T` go on from.
        var command = UInt8(ascii: "M"), control = CGPoint.zero, last = UInt8(0)

        func skip() { while at < bytes.count, bytes[at] == 32 || bytes[at] == 44 || (9...13).contains(bytes[at]) { at += 1 } }
        /// A number, which may touch the one before it (`1.5.5-2`).
        func number() -> CGFloat? {
            skip()
            let from = at
            var dotted = false
            if at < bytes.count, bytes[at] == 45 || bytes[at] == 43 { at += 1 }
            while at < bytes.count {
                let byte = bytes[at]
                if byte == 46, !dotted { dotted = true } else if byte | 32 == 101, at > from {
                    if at + 1 < bytes.count, bytes[at + 1] == 45 || bytes[at + 1] == 43 { at += 1 }
                    dotted = true
                } else if !(48...57).contains(byte) { break }
                at += 1
            }
            return Double(String(decoding: bytes[from..<at], as: UTF8.self)).map { CGFloat($0) }
        }
        func numbers(_ count: Int) -> [CGFloat]? {
            var out: [CGFloat] = []
            for _ in 0..<count { guard let next = number() else { return nil }; out.append(next) }
            return out
        }

        while true {
            skip()
            guard at < bytes.count else { return path }
            if (bytes[at] | 32 >= 97) && (bytes[at] | 32 <= 122) { command = bytes[at]; at += 1 } else if command | 32 == UInt8(ascii: "z") { return path }
            let relative = command >= 97, base = relative ? point : .zero, kind = command | 32
            func place(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: base.x + x, y: base.y + y) }
            /// The last control point, mirrored, after a curve of the same kind.
            func mirrored(_ kinds: [Character]) -> CGPoint {
                kinds.contains { $0.asciiValue == last } ? CGPoint(x: 2 * point.x - control.x, y: 2 * point.y - control.y) : point
            }
            switch Character(Unicode.Scalar(kind)) {
            case "m":
                guard let to = numbers(2) else { return path }
                point = place(to[0], to[1])
                start = point
                path.move(to: point)
                // More pairs are lines.
                command = relative ? UInt8(ascii: "l") : UInt8(ascii: "L")
            case "l":
                guard let to = numbers(2) else { return path }
                point = place(to[0], to[1])
                path.addLine(to: point)
            case "h":
                guard let x = number() else { return path }
                point.x = base.x + x
                path.addLine(to: point)
            case "v":
                guard let y = number() else { return path }
                point.y = base.y + y
                path.addLine(to: point)
            case "c", "s":
                guard let to = numbers(kind == UInt8(ascii: "c") ? 6 : 4) else { return path }
                let first = to.count == 6 ? place(to[0], to[1]) : mirrored(["c", "s"]), rest = to.suffix(4).map { $0 }
                control = place(rest[0], rest[1])
                point = place(rest[2], rest[3])
                path.addCurve(to: point, control1: first, control2: control)
            case "q", "t":
                guard let to = numbers(kind == UInt8(ascii: "q") ? 4 : 2) else { return path }
                control = to.count == 4 ? place(to[0], to[1]) : mirrored(["q", "t"])
                point = to.count == 4 ? place(to[2], to[3]) : place(to[0], to[1])
                path.addQuadCurve(to: point, control: control)
            case "z":
                path.closeSubpath()
                point = start
            default: return path
            }
            last = kind
        }
    }
}
