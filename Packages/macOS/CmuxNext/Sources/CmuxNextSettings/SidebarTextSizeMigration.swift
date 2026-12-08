import CmuxNextDesign

/// The retired `sidebar.textSize` (2026-12-08). No other area had a text size of its own, and Density
/// (`appearance.density`) already scales the sidebar's text, rows and icons with the rest of the app, so the
/// separate row went and the sidebar follows Density alone. A person who had picked a larger sidebar keeps a
/// larger sidebar: their Density moves up as many steps as the old size added points (Large one, Larger two),
/// at most Spacious, the nearest Density to what they saw.
nonisolated enum SidebarTextSizeMigration {
    /// The retired key's path.
    static let legacyPath = ["sidebar", "textSize"]

    /// Density steps an old `sidebar.textSize` value added: its points of text (Large 1, Larger 2); 0 for the
    /// default and anything unreadable.
    static func steps(_ value: JSONValue) -> Int {
        switch value.stringValue {
        case "large": 1
        case "larger": 2
        default: 0
        }
    }

    /// The density a file with `sidebar.textSize` `old` and `appearance.density` `density` moves to, or nil when it
    /// keeps its density: the default size, or a density that is no built-in (a custom density's id, whose sizes
    /// are the person's own), or one already at Spacious.
    ///
    /// ```swift
    /// SidebarTextSizeMigration.density(old: .string("large"), density: nil)                 // .comfortable
    /// SidebarTextSizeMigration.density(old: .string("larger"), density: .string("compact")) // .comfortable
    /// SidebarTextSizeMigration.density(old: .string("larger"), density: .string("spacious")) // nil
    /// ```
    static func density(old: JSONValue, density: JSONValue?) -> DensityPreset? {
        let steps = steps(old)
        guard steps > 0 else { return nil }
        let current: DensityPreset
        switch density {
        case nil: current = DensitySetting.fallback // unset: the default density
        case let value?:
            // A custom density's id keeps its own sizes.
            guard let preset = value.stringValue.flatMap(DensityPreset.init(rawValue:)) else { return nil }
            current = preset
        }
        let all = DensityPreset.allCases
        guard let index = all.firstIndex(of: current) else { return nil }
        let moved = all[min(index + steps, all.count - 1)]
        return moved == current ? nil : moved
    }
}

extension SettingsController {
    /// Moves a non-default `sidebar.textSize` into `appearance.density` (``SidebarTextSizeMigration``) and drops the
    /// key, in one write, once at launch. A managed density gets no edit (the old key still goes). Returns whether
    /// the file had the key.
    @discardableResult
    public func migrateSidebarTextSize() async throws -> Bool {
        guard let old = try await file.value(at: SidebarTextSizeMigration.legacyPath) else { return false }
        let path = DensitySetting.configPath
        if managedKeys[path.joined(separator: ".")] == nil,
           let moved = SidebarTextSizeMigration.density(old: old, density: try await file.value(at: path)) {
            try await file.apply([(SidebarTextSizeMigration.legacyPath, nil), (path, .string(moved.rawValue))])
            await reloadAfterWrite()
        } else {
            try await removePruning(SidebarTextSizeMigration.legacyPath)
        }
        return true
    }
}
