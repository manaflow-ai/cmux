package import Foundation

/// Each collection's answer, read into results. Only works the collection marks public domain
/// (CC0 at Cleveland), with an image on one of the source's own hosts, are kept.
nonisolated extension MuseumArtSearch {
    package static func results(_ source: MuseumArtSource, from data: Data) -> [MuseumArtResult] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let found: [MuseumArtResult?]
        switch source {
        case .artInstitute: found = artInstitute(json)
        case .cleveland: found = cleveland(json)
        case .commons: found = commons(json)
        }
        return found.compactMap { result in
            guard let result, isAllowed(result.image, for: source), isAllowed(result.thumbnail, for: source) else { return nil }
            return result
        }
    }

    private static func artInstitute(_ json: [String: Any]) -> [MuseumArtResult?] {
        let iiif = ((json["config"] as? [String: Any])?["iiif_url"] as? String) ?? "https://www.artic.edu/iiif/2"
        return ((json["data"] as? [[String: Any]]) ?? []).map { work in
            guard work["is_public_domain"] as? Bool == true, let id = work["id"] as? Int,
                  let imageID = work["image_id"] as? String, !imageID.isEmpty, !imageID.utf8.contains(0x2F),
                  let title = text(work["title"]),
                  let thumbnail = URL(string: "\(iiif)/\(imageID)/full/400,/0/default.jpg"),
                  let image = URL(string: "\(iiif)/\(imageID)/full/1686,/0/default.jpg"),
                  let page = URL(string: "https://www.artic.edu/artworks/\(id)") else { return nil }
            return MuseumArtResult(key: "\(MuseumArtSource.artInstitute.rawValue):\(id)", source: .artInstitute, title: title,
                                   artist: text(work["artist_title"]) ?? "", date: text(work["date_display"]) ?? "",
                                   thumbnail: thumbnail, image: image, page: page)
        }
    }

    private static func cleveland(_ json: [String: Any]) -> [MuseumArtResult?] {
        ((json["data"] as? [[String: Any]]) ?? []).map { work in
            let images = work["images"] as? [String: Any]
            func url(_ size: String) -> URL? {
                ((images?[size] as? [String: Any])?["url"] as? String).flatMap(URL.init(string:))
            }
            guard work["share_license_status"] as? String == "CC0", let id = work["id"] as? Int,
                  let title = text(work["title"]), let thumbnail = url("web"),
                  let page = (work["url"] as? String).flatMap(URL.init(string:)) else { return nil }
            // "Salvator Rosa (Italian, 1615–1673)": the name, without the note.
            let creator = ((work["creators"] as? [[String: Any]])?.first?["description"] as? String) ?? ""
            let artist = Self.creatorNameBeforeNote(creator)
            return MuseumArtResult(key: "\(MuseumArtSource.cleveland.rawValue):\(id)", source: .cleveland, title: title,
                                   artist: artist, date: text(work["creation_date"]) ?? "",
                                   thumbnail: thumbnail, image: url("print") ?? thumbnail, page: page)
        }
    }

    private static func commons(_ json: [String: Any]) -> [MuseumArtResult?] {
        let pages = ((json["query"] as? [String: Any])?["pages"] as? [String: Any]) ?? [:]
        return pages.values.compactMap { $0 as? [String: Any] }
            .sorted { ($0["index"] as? Int ?? .max) < ($1["index"] as? Int ?? .max) }
            .map { page in
                guard let id = page["pageid"] as? Int, let name = page["title"] as? String,
                      let info = (page["imageinfo"] as? [[String: Any]])?.first,
                      (info["mime"] as? String).map({ $0 == "image/jpeg" || $0 == "image/png" || $0 == "image/tiff" }) ?? true,
                      let full = (info["thumburl"] as? String ?? info["url"] as? String).flatMap(URL.init(string:)),
                      let described = (info["descriptionurl"] as? String).flatMap(URL.init(string:)) else { return nil }
                let metadata = (info["extmetadata"] as? [String: Any]) ?? [:]
                func field(_ key: String) -> String? { text((metadata[key] as? [String: Any])?["value"]) }
                guard field("LicenseShortName")?.localizedCaseInsensitiveContains("public domain") == true else { return nil }
                let thumbnail = commonsThumbnail(of: full) ?? full
                let fileTitle = URL(fileURLWithPath: String(name.dropFirst("File:".count))).deletingPathExtension().lastPathComponent
                return MuseumArtResult(key: "\(MuseumArtSource.commons.rawValue):\(id)", source: .commons,
                                       title: field("ObjectName") ?? fileTitle, artist: field("Artist") ?? "",
                                       date: field("DateTimeOriginal") ?? "", thumbnail: thumbnail, image: full, page: described)
            }
    }

    /// A 500-pixel Commons thumbnail of `url`. Commons answers the nearest standard width
    /// (".../thumb/a/ab/Name/3840px-Name") or, for a smaller file, the original
    /// (".../commons/a/ab/Name"), and serves only standard widths.
    package static func commonsThumbnail(of url: URL) -> URL? {
        let text = url.absoluteString
        if Self.containsUTF8(text, needle: "/thumb/") {
            return URL(string: Self.replaceThumbWidth(in: text))
        }
        let parts = url.path.split(separator: "/")
        guard parts.count >= 4, let name = parts.last,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.query = nil
        var path = ""
        path.reserveCapacity(url.path.utf8.count + name.utf8.count + 16)
        let prefixEnd = parts.count - 3
        for idx in 0..<prefixEnd {
            path.append("/")
            path.append(contentsOf: parts[idx])
        }
        path.append("/thumb")
        for idx in prefixEnd..<parts.count {
            path.append("/")
            path.append(contentsOf: parts[idx])
        }
        path.append("/500px-")
        path.append(contentsOf: name)
        components.path = path
        return components.url
    }

    /// Plain text from an API value: Commons metadata is HTML (links, hidden date markup), so tags
    /// and anything after a hidden "date QS" note go, whitespace collapses, and length is capped.
    package static func text(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let inputBytes: [UInt8]
        if let hidden = Self.findHiddenDateDiv(in: raw) {
            inputBytes = Array(raw.utf8[..<hidden])
        } else {
            inputBytes = Array(raw.utf8)
        }
        let n = inputBytes.count
        var out: [UInt8] = []
        out.reserveCapacity(min(n, 256))
        var i = 0
        var hasNonASCII = false
        var prevWasSpace = true

        @inline(__always) func appendSpace() {
            if !prevWasSpace {
                out.append(0x20)
                prevWasSpace = true
            }
        }

        @inline(__always) func appendByte(_ b: UInt8) {
            if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                appendSpace()
            } else {
                if b >= 0x80 { hasNonASCII = true }
                out.append(b)
                prevWasSpace = false
            }
        }

        while i < n {
            let b = inputBytes[i]
            if b == 0x3C {
                var j = i + 1
                while j < n && inputBytes[j] != 0x3E { j += 1 }
                if j < n && inputBytes[j] == 0x3E {
                    appendSpace()
                    i = j + 1
                    continue
                }
            } else if b == 0x26 {
                if i + 4 < n && inputBytes[i + 1] == 0x61 && inputBytes[i + 2] == 0x6D
                    && inputBytes[i + 3] == 0x70 && inputBytes[i + 4] == 0x3B {
                    let after = i + 5
                    if after + 4 < n && inputBytes[after] == 0x71 && inputBytes[after + 1] == 0x75
                        && inputBytes[after + 2] == 0x6F && inputBytes[after + 3] == 0x74 && inputBytes[after + 4] == 0x3B {
                        appendByte(0x22)
                        i = after + 5
                        continue
                    }
                    if after + 4 < n && inputBytes[after] == 0x6E && inputBytes[after + 1] == 0x62
                        && inputBytes[after + 2] == 0x73 && inputBytes[after + 3] == 0x70 && inputBytes[after + 4] == 0x3B {
                        appendSpace()
                        i = after + 5
                        continue
                    }
                    appendByte(0x26)
                    i = after
                    continue
                }
                if i + 5 < n && inputBytes[i + 1] == 0x71 && inputBytes[i + 2] == 0x75
                    && inputBytes[i + 3] == 0x6F && inputBytes[i + 4] == 0x74 && inputBytes[i + 5] == 0x3B {
                    appendByte(0x22)
                    i += 6
                    continue
                }
                if i + 5 < n && inputBytes[i + 1] == 0x6E && inputBytes[i + 2] == 0x62
                    && inputBytes[i + 3] == 0x73 && inputBytes[i + 4] == 0x70 && inputBytes[i + 5] == 0x3B {
                    appendSpace()
                    i += 6
                    continue
                }
                if i + 4 < n && inputBytes[i + 1] == 0x23 {
                    var j = i + 2
                    while j < n && inputBytes[j] == 0x30 { j += 1 }
                    if j + 2 < n && inputBytes[j] == 0x33 && inputBytes[j + 1] == 0x39 && inputBytes[j + 2] == 0x3B {
                        appendByte(0x27)
                        i = j + 3
                        continue
                    }
                }
            }
            appendByte(b)
            i += 1
        }
        if prevWasSpace && !out.isEmpty { out.removeLast() }
        guard !out.isEmpty else { return nil }
        var result = String(decoding: out, as: UTF8.self)
        if hasNonASCII {
            result = result.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            guard !result.isEmpty else { return nil }
        }
        if result.utf8.count <= 120 { return result }
        return result.count > 120 ? String(result.prefix(119)) + "…" : result
    }

    private static func creatorNameBeforeNote(_ creator: String) -> String {
        let utf8 = creator.utf8
        var i = utf8.startIndex
        while i < utf8.endIndex {
            if utf8[i] == 0x20 {
                let next = utf8.index(after: i)
                if next < utf8.endIndex && utf8[next] == 0x28 {
                    return String(creator[..<i])
                }
            }
            utf8.formIndex(after: &i)
        }
        return creator
    }

    private static func containsUTF8(_ haystack: String, needle: StaticString) -> Bool {
        let h = Array(haystack.utf8)
        let m = needle.utf8CodeUnitCount
        guard h.count >= m else { return false }
        return needle.withUTF8Buffer { nb in
            let limit = h.count - m
            var i = 0
            while i <= limit {
                if h[i] == nb[0] {
                    var ok = true
                    var k = 1
                    while k < m {
                        if h[i + k] != nb[k] { ok = false; break }
                        k += 1
                    }
                    if ok { return true }
                }
                i += 1
            }
            return false
        }
    }

    private static func findHiddenDateDiv(in text: String) -> String.UTF8View.Index? {
        guard text.utf8.contains(0x3C) else { return nil }
        return text.range(of: "<div style=\"display: none;\">")?.lowerBound
    }

    /// Replaces every `/[0-9]+px-` segment with `/500px-` in UTF-8.
    private static func replaceThumbWidth(in text: String) -> String {
        let bytes = Array(text.utf8)
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        var changed = false
        while i < n {
            if bytes[i] == 0x2F {
                var j = i + 1
                while j < n && bytes[j] >= 0x30 && bytes[j] <= 0x39 { j += 1 }
                if j > i + 1 && j + 2 < n && bytes[j] == 0x70 && bytes[j + 1] == 0x78 && bytes[j + 2] == 0x2D {
                    out.append(contentsOf: [0x2F, 0x35, 0x30, 0x30, 0x70, 0x78, 0x2D])
                    i = j + 3
                    changed = true
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return changed ? String(decoding: out, as: UTF8.self) : text
    }
}
