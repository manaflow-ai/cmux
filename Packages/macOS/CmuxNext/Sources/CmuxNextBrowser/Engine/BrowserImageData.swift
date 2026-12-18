public import AppKit
import CmuxEgress
import CmuxNextCompat
public import Foundation

/// Loads the image behind a browser right-click's Copy Image action (`browser.image.copy`).
///
/// - `file://`: reads local regular files directly off the main actor (respecting ``limit``).
/// - `data:`: decodes inline RFC 2397 data URIs directly (base64 or percent-encoded, respecting ``limit``).
/// - `http://` / `https://`: loads via `CmuxEgress.named` (or an injected test session), respecting ``limit``.
/// - `blob:`, SVGs (which `NSImage(data:)` cannot decode directly), and cookie-gated `http(s)` images:
///   reads or canvas-rasterizes the image in the live ``BrowserTab`` page.
public struct BrowserImageData {
    public init() {}
    public nonisolated static let limit = 64 << 20

    /// Loads raw bytes for `url` without touching a browser page.
    /// Supports `file://`, `data:`, `http://`, and `https://`.
    public static func load(_ url: URL, session: URLSession? = nil) async throws -> Data {
        switch url.scheme?.lowercased() {
        case "file":
            return try await loadFile(url)
        case "data":
            return try decodeDataURL(url)
        case "http", "https":
            let (data, response) = try await (session ?? CmuxEgress.named(url, site: "CmuxNextBrowser.BrowserImageData")).data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
            return data
        default:
            throw URLError(.unsupportedURL)
        }
    }

    /// Loads a decoded `NSImage` for `url`, falling back to `page` when the scheme requires the
    /// renderer (`blob:`), when direct loading fails (e.g. cookie-authenticated `https://`), or
    /// when `NSImage(data:)` cannot decode the raw bytes directly (e.g. SVG).
    public static func loadImage(_ url: URL, page: (any BrowserTab)? = nil, session: URLSession? = nil) async -> NSImage? {
        var rawData: Data?
        if let data = try? await load(url, session: session) {
            if let image = decodeImage(data) { return image }
            rawData = data
        }
        guard let page else { return nil }
        // If we already have raw SVG bytes (e.g. from file:// or cross-origin https://), pass an
        // untainted base64 data: URL to the page so canvas rasterization never hits SecurityError.
        let pageSource: String
        if let rawData, looksLikeSVG(rawData, url: url) {
            pageSource = "data:image/svg+xml;base64,\(rawData.base64EncodedString())"
        } else {
            pageSource = url.absoluteString
        }
        guard let data = await loadFromPage(source: pageSource, in: page) else { return nil }
        return decodeImage(data)
    }

    // MARK: Local files

    @concurrent
    static func loadFile(_ url: URL) async throws -> Data {
        guard url.isFileURL else { throw URLError(.unsupportedURL) }
        if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
            throw URLError(.unsupportedURL)
        }
        let fileURL = URL(fileURLWithPath: url.path(percentEncoded: false)).resolvingSymlinksInPath()
        let values = try fileURL.blockingResourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw URLError(.cannotOpenFile) }
        if let fileSize = values.fileSize, fileSize > limit {
            throw URLError(.dataLengthExceedsMaximum)
        }
        let data = try Data(blockingContentsOf: fileURL, options: .mappedIfSafe)
        guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return data
    }

    // MARK: Data URIs

    nonisolated static func decodeDataURL(_ url: URL) throws -> Data {
        try decodeDataURLString(url.absoluteString)
    }

    nonisolated static func decodeDataURLString(_ raw: String) throws -> Data {
        guard raw.lowercased().hasPrefix("data:"), let comma = raw.firstIndex(of: ",") else {
            throw URLError(.badURL)
        }
        let header = raw[raw.index(raw.startIndex, offsetBy: 5)..<comma]
        let payload = String(raw[raw.index(after: comma)...])
        // Quick upper-bound check before allocating decoded bytes.
        guard payload.utf8.count <= limit * 4 else { throw URLError(.dataLengthExceedsMaximum) }
        let tokens = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let isBase64 = tokens.last == "base64"
        let data: Data
        if isBase64 {
            let unescaped = payload.removingPercentEncoding ?? payload
            if let decoded = Data(base64Encoded: unescaped, options: .ignoreUnknownCharacters) {
                data = decoded
            } else {
                let compact = String(unescaped.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
                let rem = compact.count % 4
                let padded = rem == 0 ? compact : compact + String(repeating: "=", count: 4 - rem)
                guard let decoded = Data(base64Encoded: padded, options: .ignoreUnknownCharacters) else {
                    throw URLError(.cannotDecodeRawData)
                }
                data = decoded
            }
        } else {
            guard let decoded = payload.removingPercentEncoding else {
                throw URLError(.cannotDecodeRawData)
            }
            data = Data(decoded.utf8)
        }
        guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return data
    }

    // MARK: Live page extraction (blob:, SVG, cookie-gated http(s))

    static func loadFromPage(source: String, in page: any BrowserTab) async -> Data? {
        let script = pageExtractScript(for: source)
        guard case .string(let dataURL)? = try? await page.evaluateAsync(script) else { return nil }
        return try? decodeDataURLString(dataURL)
    }

    nonisolated static func pageExtractScript(for source: String) -> String {
        """
        const target = \(BrowserScriptLiteral.string(source));
        const limit = \(limit);
        const isSvgMime = (t) => typeof t === 'string' && t.toLowerCase().includes('svg');
        const isSvgURL = (u) => /^data:image\\/svg\\+xml\\b/i.test(u) || /\\.svg(?:[?#]|$)/i.test(u);
        const drawToPng = (img) => {
          try {
            let w = img.naturalWidth || 0;
            let h = img.naturalHeight || 0;
            if (!w || !h) {
              const r = img.getBoundingClientRect ? img.getBoundingClientRect() : null;
              const dpr = window.devicePixelRatio || 1;
              w = Math.round((r && r.width ? r.width : 256) * dpr);
              h = Math.round((r && r.height ? r.height : 256) * dpr);
            }
            const maxDim = 8192;
            if (w > maxDim || h > maxDim) {
              const scale = maxDim / Math.max(w, h);
              w = Math.max(1, Math.round(w * scale));
              h = Math.max(1, Math.round(h * scale));
            }
            if (w <= 0 || h <= 0) return null;
            const canvas = document.createElement('canvas');
            canvas.width = w;
            canvas.height = h;
            const ctx = canvas.getContext('2d');
            if (!ctx) return null;
            ctx.drawImage(img, 0, 0, w, h);
            return canvas.toDataURL('image/png');
          } catch (_) { return null; }
        };
        const findImg = (root) => {
          if (!root || !root.querySelectorAll) return null;
          for (const img of root.querySelectorAll('img')) {
            if (img.currentSrc === target || img.src === target) return img;
          }
          for (const el of root.querySelectorAll('*')) {
            if (el.shadowRoot) {
              const hit = findImg(el.shadowRoot);
              if (hit) return hit;
            }
          }
          for (const frame of root.querySelectorAll('iframe')) {
            try {
              const hit = findImg(frame.contentDocument);
              if (hit) return hit;
            } catch (_) {}
          }
          return null;
        };
        const blobToDataURL = (blob) => new Promise((resolve) => {
          const reader = new FileReader();
          reader.onload = () => resolve(typeof reader.result === 'string' ? reader.result : null);
          reader.onerror = () => resolve(null);
          reader.readAsDataURL(blob);
        });
        const decodeImageURL = (src) => new Promise((resolve) => {
          let done = false;
          const finish = (v) => { if (!done) { done = true; resolve(v); } };
          const timer = setTimeout(() => finish(null), 5000);
          const img = new Image();
          img.onload = () => { clearTimeout(timer); finish(drawToPng(img)); };
          img.onerror = () => { clearTimeout(timer); finish(null); };
          img.src = src;
        });
        if (isSvgURL(target)) {
          const domImg = findImg(document);
          if (domImg && domImg.complete && (domImg.naturalWidth > 0 || domImg.naturalHeight > 0)) {
            const out = drawToPng(domImg);
            if (out) return out;
          }
          return await decodeImageURL(target);
        }
        try {
          const res = await fetch(target, { credentials: 'include' });
          if (res.ok) {
            const blob = await res.blob();
            if (blob.size > 0 && blob.size <= limit) {
              if (isSvgMime(blob.type)) {
                const dataUrl = await blobToDataURL(blob);
                if (dataUrl) {
                  const png = await decodeImageURL(dataUrl);
                  if (png) return png;
                }
              } else {
                const dataUrl = await blobToDataURL(blob);
                if (dataUrl) return dataUrl;
              }
            }
          }
        } catch (_) {}
        const domImg = findImg(document);
        if (domImg && domImg.complete && domImg.naturalWidth > 0 && domImg.naturalHeight > 0) {
          const out = drawToPng(domImg);
          if (out) return out;
        }
        return null;
        """
    }

    // MARK: Decoding helpers

    private static func decodeImage(_ data: Data) -> NSImage? {
        guard !data.isEmpty, let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        return image
    }

    nonisolated static func looksLikeSVG(_ data: Data, url: URL) -> Bool {
        if url.pathExtension.lowercased() == "svg" { return true }
        if url.absoluteString.lowercased().hasPrefix("data:image/svg+xml") { return true }
        let prefix = String(decoding: data.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return prefix.hasPrefix("<svg") || (prefix.hasPrefix("<?xml") && prefix.contains("<svg"))
    }
}
