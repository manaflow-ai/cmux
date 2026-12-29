package import Foundation

/// The page a browser tab shows for a web video its server sends as a generic file
/// (`application/octet-stream`, as raw.githubusercontent.com serves every .mp4): without it the
/// tab downloads the file, where a server that says `video/mp4` gets the engine's own player.
/// A response marked as an attachment still downloads.
package nonisolated struct RemoteVideoPage {
    package nonisolated init() {}
    /// The video names a tab plays this way.
    package static let extensions: Set<String> = ["mp4", "m4v", "mov", "webm", "ogv"]

    /// Whether a main-frame response for `url` that would download plays here instead.
    package static func plays(_ url: URL) -> Bool {
        guard var scheme = url.scheme else { return false }
        let isHTTP = scheme.withUTF8 { b -> Bool in
            if b.count == 4 {
                return (b[0] | 0x20) == 0x68 && (b[1] | 0x20) == 0x74 &&
                       (b[2] | 0x20) == 0x74 && (b[3] | 0x20) == 0x70
            }
            if b.count == 5 {
                return (b[0] | 0x20) == 0x68 && (b[1] | 0x20) == 0x74 &&
                       (b[2] | 0x20) == 0x74 && (b[3] | 0x20) == 0x70 && (b[4] | 0x20) == 0x73
            }
            return false
        }
        guard isHTTP else { return false }
        var ext = url.pathExtension
        return ext.withUTF8 { b -> Bool in
            switch b.count {
            case 3:
                let c0 = b[0] | 0x20
                let c1 = b[1] | 0x20
                let c2 = b[2] | 0x20
                if c0 == 0x6D && c1 == 0x70 && b[2] == 0x34 { return true } // mp4
                if c0 == 0x6D && b[1] == 0x34 && c2 == 0x76 { return true } // m4v
                if c0 == 0x6D && c1 == 0x6F && c2 == 0x76 { return true }   // mov
                if c0 == 0x6F && c1 == 0x67 && c2 == 0x76 { return true }   // ogv
                return false
            case 4:
                return (b[0] | 0x20) == 0x77 && (b[1] | 0x20) == 0x65 &&
                       (b[2] | 0x20) == 0x62 && (b[3] | 0x20) == 0x6D // webm
            default:
                return false
            }
        }
    }

    /// The player: the video alone, fitted to the tab on black, with the system's controls.
    package static func html(for url: URL) -> String {
        let source = escaped(url.absoluteString), title = escaped(url.lastPathComponent)
        return """
        <!doctype html><meta charset="utf-8"><title>\(title)</title>
        <style>html,body{margin:0;height:100%;background:#000}\
        video{display:block;width:100%;height:100%;object-fit:contain}</style>
        <video src="\(source)" controls autoplay playsinline></video>
        """
    }

    private static func escaped(_ text: String) -> String {
        var copy = text
        return copy.withUTF8 { src in
            var extra = 0
            for b in src {
                switch b {
                case 0x26: extra += 4 // & -> &amp;
                case 0x22: extra += 5 // " -> &quot;
                case 0x3C, 0x3E: extra += 3 // < > -> &lt; &gt;
                default: break
                }
            }
            if extra == 0 { return text }
            return String(unsafeUninitializedCapacity: src.count + extra) { dst in
                var di = 0
                for b in src {
                    switch b {
                    case 0x26:
                        dst[di] = 0x26; dst[di + 1] = 0x61; dst[di + 2] = 0x6D; dst[di + 3] = 0x70; dst[di + 4] = 0x3B
                        di += 5
                    case 0x22:
                        dst[di] = 0x26; dst[di + 1] = 0x71; dst[di + 2] = 0x75; dst[di + 3] = 0x6F; dst[di + 4] = 0x74; dst[di + 5] = 0x3B
                        di += 6
                    case 0x3C:
                        dst[di] = 0x26; dst[di + 1] = 0x6C; dst[di + 2] = 0x74; dst[di + 3] = 0x3B
                        di += 4
                    case 0x3E:
                        dst[di] = 0x26; dst[di + 1] = 0x67; dst[di + 2] = 0x74; dst[di + 3] = 0x3B
                        di += 4
                    default:
                        dst[di] = b
                        di += 1
                    }
                }
                return di
            }
        }
    }
}
