import CmuxNextDesign
import Foundation

/// The Ghostty config's own `font-family`: the face the terminal draws in when cmux.json sets
/// none (`terminal.fontFamily`). Pages that show code (diff, markdown, editor) follow it, as the
/// terminal does (`WebTheme.Terminal.fontFamily`). libghostty has no getter for a repeatable key,
/// so this reads the files the loaded config came from (`loadedConfigFiles`: the config files and
/// their `config-file` includes, in load order) and applies their `font-family` lines in order.
///
/// ```swift
/// GhosttyConfigFontFamily.family(inFiles: GhosttyRuntime.loadedFiles(configFile: path)) // "Fira Code"
/// ```
enum GhosttyConfigFontFamily {
    /// The family `paths` name, read in order.
    nonisolated static func family(inFiles paths: [String]) -> String? {
        families(inFiles: paths).first
    }

    /// Every `font-family` entry in the loaded config, in Ghostty's precedence
    /// order. An empty entry resets the list, just as Ghostty does.
    nonisolated static func families(inFiles paths: [String]) -> [String] {
        var families: [String] = []
        for path in paths {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            families = fontFamilies(configText: text, after: families)
        }
        return families
    }

    private static var loads = 0

    /// A load of the user's own config (`GhosttyConfigBackground.overrideLines`; only the shared
    /// runtime loads it): reads its family off the main actor, records it in
    /// `DesignSettings.terminalConfigFontFamily`, which repaints pages when the terminal's face
    /// changed (`WebTheme.Terminal`). Only the latest load's read applies.
    static func recordLoad() {
        loads += 1
        let load = loads
        Task { // task-owner: one short file read per config load; a later load supersedes it by `loads`
            // After the load finished: the runtime's config is the one just loaded.
            let paths = GhosttyRuntime.shared.loadedConfigFiles
            // The size the terminals draw at (`terminal.fontSize` over the files'), for the iPhone.
            let size = GhosttyRuntime.shared.configuredFontSize
            let families = await Task.detached { Self.families(inFiles: paths) }.value
            let family = families.first
            guard load == loads else { return }
            let settings = DesignSettings.shared
            if family != settings.terminalConfigFontFamily { settings.terminalConfigFontFamily = family }
            if families != settings.terminalConfigFontFamilies { settings.terminalConfigFontFamilies = families }
            if size != settings.terminalFontSize { settings.terminalFontSize = size }
        }
    }

    /// `families` after the `font-family` lines of one config file's `text`.
    nonisolated static func fontFamilies(configText text: String, after families: [String] = []) -> [String] {
        var copy = text
        let fast: [String]? = copy.withUTF8 { buf in
            if GhosttyConfigLineScanner.hasNonASCIINewline(buf) { return nil }
            let count = buf.count
            var result = families
            var i = 0
            while i < count {
                while i < count, GhosttyConfigLineScanner.isASCIINewline(buf[i]) { i += 1 }
                if i >= count { break }
                let lineStart = i
                while i < count, !GhosttyConfigLineScanner.isASCIINewline(buf[i]) { i += 1 }
                let lineEnd = i
                guard let (lo, hi) = GhosttyConfigLineScanner.trimASCIIWhitespaces(buf, lo: lineStart, hi: lineEnd) else { return nil }
                guard hi - lo >= 12, buf[lo] == 0x66 else { continue } // 'f' ("font-family=")
                guard let eq = GhosttyConfigLineScanner.findByte(buf, lo: lo, hi: hi, byte: 0x3D) else { continue }
                guard let (kLo, kHi) = GhosttyConfigLineScanner.trimASCIIWhitespaces(buf, lo: lo, hi: eq) else { return nil }
                guard GhosttyConfigLineScanner.equals(buf, lo: kLo, hi: kHi, "font-family") else { continue }
                guard let (rawVLo, rawVHi) = GhosttyConfigLineScanner.trimASCIIWhitespaces(buf, lo: eq + 1, hi: hi) else { return nil }
                var vLo = rawVLo, vHi = rawVHi
                var value: String
                if vHi - vLo >= 2, buf[vLo] == 0x22, buf[vHi - 1] == 0x22 {
                    vLo += 1; vHi -= 1
                    let raw = GhosttyConfigLineScanner.decode(buf, lo: vLo, hi: vHi)
                    value = GhosttyConfigLineScanner.findByte(buf, lo: vLo, hi: vHi, byte: 0x5C) != nil ? decodeQuotedValue(raw) : raw
                } else {
                    value = GhosttyConfigLineScanner.decode(buf, lo: vLo, hi: vHi)
                }
                if value.isEmpty { result = [] } else { result.append(value) }
            }
            return result
        }
        if let fast { return fast }
        var result = families
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            guard line[..<equals].trimmingCharacters(in: .whitespaces) == "font-family" else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = decodeQuotedValue(String(value.dropFirst().dropLast()))
            }
            if value.isEmpty { result = [] } else { result.append(value) }
        }
        return result
    }

    /// Ghostty config strings use backslash escapes for a quote and a literal
    /// backslash. Decode only those two escapes so an unknown escape remains
    /// unchanged instead of silently changing a configured family name.
    private nonisolated static func decodeQuotedValue(_ value: String) -> String {
        guard value.utf8.contains(0x5C) else { return value }
        var result = ""
        result.reserveCapacity(value.utf8.count)
        var escaping = false
        for character in value {
            if escaping {
                if character == "\"" || character == "\\" {
                    result.append(character)
                } else {
                    result.append("\\")
                    result.append(character)
                }
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        if escaping { result.append("\\") }
        return result
    }
}
