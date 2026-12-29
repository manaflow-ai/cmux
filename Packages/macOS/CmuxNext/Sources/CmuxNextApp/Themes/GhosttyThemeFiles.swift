import CmuxNextDesign; import Foundation

/// Theme files in the user's Ghostty themes folder (cx-wqn5.1): Save as Ghostty Theme writes a theme
/// with the user's edits there, and Import Theme File copies one in, so every picker lists it once the
/// catalog reloads. A theme file is Ghostty config, so only color keys are written or copied: an
/// imported `command =` or `config-file =` never reaches Ghostty. Shipped themes are never shadowed
/// and a user theme is replaced only when asked. File I/O: call off the main thread.
nonisolated enum GhosttyThemeFiles {
    enum Refusal: Error, Equatable {
        /// Refusals: invalid file name, clashes with shipped theme, existing user theme without replace, unknown base, or non-theme file.
        case invalidName, shippedName, exists, unknownBase, notATheme
    }

    /// `$XDG_CONFIG_HOME/ghostty/themes`, else `~/.config/ghostty/themes` (where Ghostty looks).
    static func userFolder(home: URL, environment: [String: String]) -> URL {
        let configHome = environment["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appending(path: ".config")
        return configHome.appending(path: "ghostty").appending(path: "themes")
    }

    /// Whether `name` can be a theme file's name: one theme spec name exactly (no pair, no `#`, `=`,
    /// `"` or control characters), no `/`, no leading dot, no surrounding spaces, at most 255 bytes
    /// (the file-name limit).
    static func isValidName(_ name: String) -> Bool {
        var copy = name
        let ok = copy.withUTF8 { b -> Bool in
            guard b.count > 0, b.count <= 255 else { return false }
            let f = b[0], l = b[b.count &- 1]
            if f == 0x2E || f == 0x20 || f == 0x09 || l == 0x20 || l == 0x09 { return false }
            for i in 0..<b.count where b[i] == 0x2F { return false }
            return ((f & 0x80) == 0 && (l & 0x80) == 0) || name == name.trimmingCharacters(in: .whitespaces)
        }
        guard ok, let spec = ThemeSpec(name) else { return false }
        return spec.light == name && spec.dark == name
    }

    /// Writes `base`'s colors with `edits` (`ThemeEdits` tokens to `#rrggbb`) as the user theme `name`.
    @discardableResult
    static func save(name: String, base: String, edits: [String: String], resources: String?, home: URL,
                     environment: [String: String], replace: Bool) throws -> URL {
        // The base is a theme name too, never a path to some other file.
        guard isValidName(base) else { throw Refusal.unknownBase }
        let target = try destination(name, resources: resources, home: home, environment: environment, replace: replace)
        let user = userFolder(home: home, environment: environment)
        let shipped = resources.map { URL(fileURLWithPath: $0).appending(path: "themes") }
        guard let file = [user.appending(path: base), shipped?.appending(path: base)].compactMap(\.self)
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }),
            let text = try? String(contentsOf: file, encoding: .utf8) else { throw Refusal.unknownBase }
        let themeEdits = ThemeEdits([base: edits])
        // The accent is no Ghostty color: a comment line Ghostty skips and cmux reads back.
        let edited = themeEdits.configLines(for: base) + (themeEdits.accent(for: base).map { [ThemeFileColors.accentLine($0)] } ?? [])
        let lines = merge(ThemeFileColors.colorLines(text), edited)
        try write(["# \(name): \(base) with edits, saved by cmux"] + lines, to: target); return target
    }

    /// Copies the theme file at `url` into the user folder, colors only; its name is the file's
    /// (without a `.conf` or `.theme` extension). Returns the name.
    static func importTheme(at url: URL, resources: String?, home: URL, environment: [String: String],
                            replace: Bool) throws -> String {
        let name = ThemeFileColors.importedName(url)
        guard let data = try? Data(contentsOf: url), data.count <= ThemeCatalog.maximumThemeFileBytes else { throw Refusal.notATheme }
        let text = String(decoding: data, as: UTF8.self)
        var lines = ThemeFileColors.colorLines(text)
        if !lines.contains(where: { !$0.hasPrefix("#") }) { lines = ThemeFileColors.base16ThemeLines(text) }
        guard lines.contains(where: { !$0.hasPrefix("#") }) else { throw Refusal.notATheme }
        let target = try destination(name, resources: resources, home: home, environment: environment, replace: replace)
        try write(["# \(name): imported by cmux from \(url.lastPathComponent)"] + lines, to: target); return name
    }

    /// The user file for `name`, after the name, shipped and replace checks.
    private static func destination(_ name: String, resources: String?, home: URL, environment: [String: String],
                                    replace: Bool) throws -> URL {
        guard isValidName(name) else { throw Refusal.invalidName }
        if let resources, FileManager.default.fileExists(atPath: URL(fileURLWithPath: resources).appending(path: "themes").appending(path: name).path) { throw Refusal.shippedName }
        let target = userFolder(home: home, environment: environment).appending(path: name)
        if !replace, FileManager.default.fileExists(atPath: target.path) { throw Refusal.exists }
        return target
    }

    /// `base` with each of `edits` replacing the line it sets (a palette edit, that index's line);
    /// an edit the base does not set is added at the end.
    static func merge(_ base: [String], _ edits: [String]) -> [String] {
        guard !edits.isEmpty else { return base }
        var editBySlot = [String: String](minimumCapacity: edits.count), editOrder: [String] = [], hadDistinct: Set<String> = []
        editOrder.reserveCapacity(edits.count)
        for edit in edits {
            let key = slot(edit)
            if let prev = editBySlot[key] { if prev != edit { hadDistinct.insert(key) } } else { editOrder.append(key) }
            editBySlot[key] = edit
        }
        var lines: [String] = [], replaced = Set<String>(minimumCapacity: editBySlot.count)
        lines.reserveCapacity(base.count + editOrder.count)
        for line in base {
            let key = slot(line)
            if let finalEdit = editBySlot[key] {
                if replaced.insert(key).inserted { lines.append(finalEdit) }
                else if line == finalEdit && !hadDistinct.contains(key) { lines.append(line) }
            } else { lines.append(line) }
        }
        for key in editOrder where !replaced.contains(key) { if let edit = editBySlot[key] { lines.append(edit) } }
        return lines
    }

    /// What a line sets: its key, and for `palette` its index (`palette 4`).
    static func slot(_ line: String) -> String {
        var copy = line
        let fast: String? = copy.withUTF8 { b in
            let n = b.count; for i in 0..<n where (b[i] & 0x80) != 0 { return nil }
            var i = 0; while i < n && b[i] == 0x3D { i &+= 1 }; if i >= n { return line }
            var s0 = i; while i < n && b[i] != 0x3D { i &+= 1 }; var e0 = i
            while s0 < e0 && (b[s0] == 0x20 || b[s0] == 0x09) { s0 &+= 1 }
            while e0 > s0 && (b[e0 &- 1] == 0x20 || b[e0 &- 1] == 0x09) { e0 &-= 1 }
            let isPal = (e0 &- s0) == 7 && b[s0] == 0x70 && b[s0 &+ 1] == 0x61 && b[s0 &+ 2] == 0x6C && b[s0 &+ 3] == 0x65 && b[s0 &+ 4] == 0x74 && b[s0 &+ 5] == 0x74 && b[s0 &+ 6] == 0x65
            if !isPal { return (s0 == 0 && e0 == n) ? line : String(decoding: UnsafeBufferPointer(rebasing: b[s0..<e0]), as: UTF8.self) }
            while i < n && b[i] == 0x3D { i &+= 1 }; if i >= n { return "palette" }
            var s1 = i; while i < n && b[i] != 0x3D { i &+= 1 }; var e1 = i
            while s1 < e1 && (b[s1] == 0x20 || b[s1] == 0x09) { s1 &+= 1 }
            while e1 > s1 && (b[e1 &- 1] == 0x20 || b[e1 &- 1] == 0x09) { e1 &-= 1 }
            let len1 = e1 &- s1
            return String(unsafeUninitializedCapacity: 8 &+ len1) { buf in
                buf[0] = 0x70; buf[1] = 0x61; buf[2] = 0x6C; buf[3] = 0x65; buf[4] = 0x74; buf[5] = 0x74; buf[6] = 0x65; buf[7] = 0x20
                for k in 0..<len1 { buf[8 &+ k] = b[s1 &+ k] }
                return 8 &+ len1
            }
        }
        if let fast { return fast }
        let parts = line.split(separator: "=", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.first == "palette", parts.count > 1 else { return parts.first ?? line }
        return "palette \(parts[1])"
    }

    private static func write(_ lines: [String], to target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: target, options: .atomic)
    }
}
