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
    /// Font directives scanned in a single pass across Ghostty's loaded config files.
    nonisolated struct Summary: Equatable, Sendable {
        var families: [String]
        var hasCodepointMap: Bool

        init(families: [String] = [], hasCodepointMap: Bool = false) {
            self.families = families
            self.hasCodepointMap = hasCodepointMap
        }
    }

    /// The family `paths` name, read in order.
    nonisolated static func family(inFiles paths: [String]) -> String? {
        families(inFiles: paths).first
    }

    /// Every `font-family` entry in the loaded config, in Ghostty's precedence
    /// order. An empty entry resets the list, just as Ghostty does.
    nonisolated static func families(inFiles paths: [String]) -> [String] {
        summary(inFiles: paths).families
    }

    /// Scans `font-family` and `font-codepoint-map` directives across `paths` in
    /// Ghostty's load order in a single pass. Empty values reset each directive,
    /// matching Ghostty's repeatable-key semantics.
    nonisolated static func summary(inFiles paths: [String]) -> Summary {
        var result = Summary()
        for path in paths {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            result = fontConfigSummary(configText: text, after: result)
        }
        return result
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
        fontConfigSummary(configText: text, after: Summary(families: families)).families
    }

    /// `summary` after the `font-family` and `font-codepoint-map` lines of one config file's `text`.
    nonisolated static func fontConfigSummary(configText text: String, after summary: Summary = .init()) -> Summary {
        var result = summary
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard key == "font-family" || key == "font-codepoint-map" else { continue }
            let rawValue = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if key == "font-family" {
                var value = rawValue
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    value = decodeQuotedValue(String(value.dropFirst().dropLast()))
                }
                if value.isEmpty { result.families = [] } else { result.families.append(value) }
            } else {
                result.hasCodepointMap = !rawValue.isEmpty && rawValue != "\"\""
            }
        }
        return result
    }

    /// Ghostty config strings use backslash escapes for a quote and a literal
    /// backslash. Decode only those two escapes so an unknown escape remains
    /// unchanged instead of silently changing a configured family name.
    private nonisolated static func decodeQuotedValue(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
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
