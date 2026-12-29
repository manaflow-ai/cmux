import Foundation
import UniformTypeIdentifiers

extension PageSchemeHandler {
    private nonisolated static let mimeTokenMaskLo: UInt64 = {
        var mask: UInt64 = 0
        for b in UInt8(0x30)...UInt8(0x39) { mask |= 1 << UInt64(b) }
        for b in [UInt8(0x21), 0x23, 0x24, 0x26, 0x2B, 0x2D, 0x2E] { mask |= 1 << UInt64(b) }
        return mask
    }()
    private nonisolated static let mimeTokenMaskHi: UInt64 = {
        var mask: UInt64 = 0
        for b in UInt8(0x41)...UInt8(0x5A) { mask |= 1 << UInt64(b - 64) }
        for b in UInt8(0x61)...UInt8(0x7A) { mask |= 1 << UInt64(b - 64) }
        mask |= 1 << UInt64(0x5E - 64) // ^
        mask |= 1 << UInt64(0x5F - 64) // _
        return mask
    }()
    private nonisolated static let charsetMaskLo: UInt64 = {
        var mask: UInt64 = 0
        for b in UInt8(0x30)...UInt8(0x39) { mask |= 1 << UInt64(b) }
        mask |= (1 << UInt64(0x2D)) | (1 << UInt64(0x2E)) // - .
        return mask
    }()
    private nonisolated static let charsetMaskHi: UInt64 = {
        var mask: UInt64 = 0
        for b in UInt8(0x41)...UInt8(0x5A) { mask |= 1 << UInt64(b - 64) }
        for b in UInt8(0x61)...UInt8(0x7A) { mask |= 1 << UInt64(b - 64) }
        mask |= 1 << UInt64(0x5F - 64) // _
        return mask
    }()

    @inline(__always)
    private nonisolated static func isMIMETokenByte(_ b: UInt8) -> Bool {
        if b < 64 { return (mimeTokenMaskLo & (1 &<< UInt64(b))) != 0 }
        if b < 128 { return (mimeTokenMaskHi & (1 &<< UInt64(b - 64))) != 0 }
        return false
    }

    @inline(__always)
    private nonisolated static func isCharsetByte(_ b: UInt8) -> Bool {
        if b < 64 { return (charsetMaskLo & (1 &<< UInt64(b))) != 0 }
        if b < 128 { return (charsetMaskHi & (1 &<< UInt64(b - 64))) != 0 }
        return false
    }

    /// `type` when it is a plain `type/subtype` with an optional `charset` (no header injection),
    /// else nil.
    nonisolated static func validMIMEType(_ type: String) -> String? {
        var copy = type
        let valid: Bool = copy.withUTF8 { buf in
            let count = buf.count
            guard count >= 3 else { return false }
            var i = 0
            while i < count, isMIMETokenByte(buf[i]) { i += 1 }
            guard i > 0, i < count, buf[i] == 0x2F else { return false } // '/'
            i += 1
            let subStart = i
            while i < count, isMIMETokenByte(buf[i]) { i += 1 }
            guard i > subStart else { return false }
            if i == count { return true }
            guard buf[i] == 0x3B else { return false } // ';'
            i += 1
            if i < count, buf[i] == 0x20 { i += 1 }
            guard i + 8 < count,
                  buf[i] == 0x63, buf[i + 1] == 0x68, buf[i + 2] == 0x61, buf[i + 3] == 0x72,
                  buf[i + 4] == 0x73, buf[i + 5] == 0x65, buf[i + 6] == 0x74, buf[i + 7] == 0x3D
            else { return false } // "charset="
            i += 8
            let csStart = i
            while i < count, isCharsetByte(buf[i]) { i += 1 }
            return i > csStart && i == count
        }
        return valid ? type : nil
    }

    nonisolated static func mimeType(forExtension pathExtension: String) -> String {
        var copy = pathExtension
        let fast: String? = copy.withUTF8 { buf in
            let count = buf.count
            if count == 0 { return "application/octet-stream" }
            guard count <= 5 else { return nil }
            var key: UInt64 = 0
            for b in buf {
                guard b > 0 && b < 0x80 else { return nil }
                let lower = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                key = (key << 8) | UInt64(lower)
            }
            // Module scripts need a JavaScript type, and UTType does not know every extension (.mjs).
            switch key {
            case 0x6A73, 0x6D6A73: return "text/javascript"              // js, mjs
            case 0x637373: return "text/css"                             // css
            case 0x68746D6C, 0x68746D: return "text/html"                // html, htm
            case 0x6A736F6E: return "application/json"                   // json
            case 0x7761736D: return "application/wasm"                   // wasm
            case 0x737667: return "image/svg+xml"                        // svg
            case 0x706E67: return "image/png"                            // png
            case 0x6A7067, 0x6A706567: return "image/jpeg"               // jpg, jpeg
            case 0x77656270: return "image/webp"                         // webp
            case 0x676966: return "image/gif"                            // gif
            case 0x69636F: return "image/vnd.microsoft.icon"             // ico
            case 0x776F666632: return "font/woff2"                       // woff2
            case 0x747466: return "font/ttf"                             // ttf
            case 0x6F7466: return "font/otf"                             // otf
            case 0x747874: return "text/plain"                           // txt
            case 0x706466: return "application/pdf"                      // pdf
            default: return nil
            }
        }
        if let fast { return fast }
        return UTType(filenameExtension: pathExtension.lowercased())?.preferredMIMEType ?? "application/octet-stream"
    }
}
