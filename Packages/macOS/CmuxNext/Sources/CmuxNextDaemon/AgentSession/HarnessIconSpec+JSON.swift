public import Foundation

extension HarnessIconSpec {
    /// The `iconSpec` JSON object this spec reads from (``init(json:)``): `HarnessIconSpec(json: spec.json) == spec`.
    /// A kept copy (`KeptChatFaces`) writes it so the next launch draws the same icon before the agent server answers.
    public var json: [String: Any] {
        let source = isOwn ? "profile" : "harness"
        switch self {
        case .brand(let brand, _): return ["kind": "brand", "brand": brand, "source": source]
        case .glyph(let name, _): return ["kind": "glyph", "name": name, "source": source]
        case .emoji(let text, _): return ["kind": "emoji", "text": text, "source": source]
        case .symbol(let name, let letters, let hue, _):
            return ["kind": "symbol", "name": name, "text": letters, "hue": hue, "source": source]
        case .image(let data, let mime, _): return ["kind": "image", "mime": mime, "data": data.base64EncodedString(), "source": source]
        case .monogram(let letters, let hue, _): return ["kind": "monogram", "text": letters, "hue": hue, "source": source]
        }
    }

    /// The bytes ``json`` takes in a file: an image icon's are its encoded file, every other kind a few dozen.
    public var keptBytes: Int {
        if case .image(let data, _, _) = self { return data.count * 4 / 3 + 64 }
        return 64
    }
}
