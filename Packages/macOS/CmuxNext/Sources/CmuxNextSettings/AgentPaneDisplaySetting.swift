/// The agent chat's look as the chat page gets it (the `display` page event; plans/cmux-next/chat-display-settings-DESIGN.md):
/// every `agentPane.display.*` value cmux.json holds that its row accepts, and the Markdown viewer
/// values the chat follows when its own is unset (`markdown.font.preset`, `markdown.code.family`,
/// `markdown.code.scale`), and cmux's Minimal Mode (`sidebar.minimal`), in which another agent's
/// message reads as one line until opened, as one flat map by dotted key. The page resolves which
/// wins (webviews/src/agent-session/acpmux/chatDisplay.ts).
///
/// ```swift
/// let display = AgentPaneDisplaySetting(fileRoot: settings.fileRoot)
/// view.pushDisplay(display)
/// ```
public nonisolated struct AgentPaneDisplaySetting: Sendable, Hashable {
    /// The Markdown viewer keys the chat follows.
    public static let followedMarkdownPaths: [[String]] = [
        MarkdownViewerSettingsSchema.fontPresetPath, MarkdownViewerSettingsSchema.codeFamilyPath, MarkdownViewerSettingsSchema.codeScalePath,
    ]
    /// The app keys the chat follows: Minimal Mode (``SidebarSectionsSetting/minimalPath``) and
    /// Show Feature Tips (``UpdatesSettings/showFeatureTipsPath``; webviews featureTips.tsx),
    /// AutoCloud (``CloudNewWorkspaceSetting/autoCloudPath``; webviews autoCloud.ts), a Settings > Machines switch, off by default,
    /// and its Labs flag (``CmuxConfigSnapshot/autoCloudLabPath``, `labs.autoCloud`, off by default),
    /// the key style and keyboard layout the page's lists answer to (``KeyboardStyleSettings``; webviews ui/keyStyle.ts),
    /// and Settings > Cloud's Default Image (``CloudNewWorkspaceSetting/defaultImagePath``; webviews chatCloudEnvironment.ts),
    /// the environment a new Cloud chat starts from.
    public static let followedAppPaths: [[String]] = [
        SidebarSectionsSetting.minimalPath, UpdatesSettings.showFeatureTipsPath, CloudNewWorkspaceSetting.autoCloudPath,
        CmuxConfigSnapshot.autoCloudLabPath,
        KeyboardStyleSettings.keyStylePath, KeyboardStyleSettings.shortcutLayoutPath, CloudNewWorkspaceSetting.defaultImagePath,
    ]
    /// The transcript look keys and the reply streaming style, which a theme file may set (cmux-config's
    /// theme_file `LOOK_KEYS`): read from the effective root, not the user's own file
    /// (docs/cmux-next/transcript-customization.md).
    public static let themedPaths: Set<[String]> = [
        AgentPaneDisplaySettingsSchema.transcriptLookPath, AgentPaneDisplaySettingsSchema.transcriptTokensPath,
        AgentPaneDisplaySettingsSchema.streamingPath,
    ]

    /// The accepted values by dotted key.
    public var values: [String: JSONValue]

    /// A look from values already checked.
    ///
    /// - Parameter values: Values by dotted key; empty is the default look.
    public init(values: [String: JSONValue] = [:]) {
        self.values = values
    }

    /// No value: the chat's default look.
    public static let fallback = AgentPaneDisplaySetting()

    /// Reads the chat's keys and the followed Markdown viewer keys from a cmux.json root, keeping
    /// each value its row accepts and dropping the rest. With `fontFaces`, `agentPane.display.font.faces`
    /// arrives as each good face's data URL (``ChatFontFaces``), which reads the font files: build
    /// it off the main thread (``read(fileRoot:managedHarnessPlacement:fontFaces:)``). Without, the
    /// key is left out and no file is read.
    ///
    /// - Parameters:
    ///   - fileRoot: The settings file's root object.
    ///   - lookRoot: The effective root (theme file applied), which the transcript look keys
    ///     (``themedPaths``) are read from, so a theme file can carry a transcript look. Nil reads them
    ///     from `fileRoot` too.
    ///   - managedHarnessPlacement: The managed `agentPane.display.harnessPlacement`, if any.
    ///   - fontFaces: The loader that reads the face files; nil leaves the faces out.
    public init(fileRoot: JSONValue, lookRoot: JSONValue? = nil, managedHarnessPlacement: JSONValue? = nil,
                fontFaces: ChatFontFaces.Loader? = nil) {
        var values: [String: JSONValue] = [:]
        let followed = Set(Self.followedMarkdownPaths.map { $0.joined(separator: ".") })
        let rows = AgentPaneDisplaySettingsSchema.descriptors
            + MarkdownViewerSettingsSchema.descriptors.filter { followed.contains($0.id) }
            + Self.followedAppPaths.compactMap { SettingsSchema.descriptor(for: $0) }
        // One Rust call per root (`schema.rows`), not one or two per row.
        let looked = lookRoot.map { _ in rows.filter { Self.themedPaths.contains($0.path) }.map(\.id) } ?? []
        var reads = SettingsSchema.reads(root: fileRoot, keys: rows.map(\.id).filter { !looked.contains($0) })
        if let lookRoot, !looked.isEmpty {
            reads.merge(SettingsSchema.reads(root: lookRoot, keys: looked)) { _, look in look }
        }
        for descriptor in rows {
            // A value an earlier form of the row wrote reads as what it meant (the Chat Minimap toggle).
            // A renamed row's old key applies while the new one is absent (``RenamedSettingKeys``).
            // The value in effect is the accepted one, so only a value that differs from it is asked.
            guard let read = reads[descriptor.id], let stored = read.stored,
                  let value = AgentPaneDisplaySettingsSchema.pageValue(descriptor.id, stored),
                  value == read.effective || descriptor.accepts(value)
            else { continue }
            values[descriptor.id] = value
        }
        // The page gets the face files as data URLs (`{family[:italic]: data URL}`), never paths.
        let facesKey = AgentPaneDisplaySettingsSchema.facesPath.joined(separator: ".")
        if let faces = values.removeValue(forKey: facesKey)?.objectValue, let fontFaces {
            let loaded = fontFaces.dataURLs(faces)
            if !loaded.isEmpty { values[facesKey] = .object(loaded.mapValues(JSONValue.string)) }
        }
        values["agentPane.display.harnessPlacement.managed"] = managedHarnessPlacement
        // AutoCloud is gated behind labs.autoCloud until launch: with the flag off the page never sees AutoCloud on.
        if !CmuxConfigSnapshot.autoCloudLab(in: fileRoot) {
            values.removeValue(forKey: CloudNewWorkspaceSetting.autoCloudPath.joined(separator: "."))
        }
        self.init(values: values)
    }

    /// The chat's look with its face files read, off the main thread.
    ///
    /// - Parameters:
    ///   - fileRoot: The settings file's root object, with the theme file over it
    ///     (``SettingsController/chatDisplayInputs``).
    ///   - lookRoot: The effective root the transcript look keys are read from (``themedPaths``).
    ///   - managedHarnessPlacement: The managed `agentPane.display.harnessPlacement`, if any.
    ///   - fontFaces: The loader that reads and caches the face files.
    /// - Returns: The look the page gets.
    @concurrent public static func read(fileRoot: JSONValue, lookRoot: JSONValue? = nil, managedHarnessPlacement: JSONValue?,
                                        fontFaces: ChatFontFaces.Loader) async -> AgentPaneDisplaySetting {
        AgentPaneDisplaySetting(fileRoot: fileRoot, lookRoot: lookRoot, managedHarnessPlacement: managedHarnessPlacement,
                                fontFaces: fontFaces)
    }

    /// The page's value: the map as a JSON object.
    public var pageValue: JSONValue { .object(values) }

    /// The key path of a dotted chat key the page may write (`agentPane.display.*`), nil for any other key.
    ///
    /// - Parameter key: A dotted key such as `agentPane.display.font.size`.
    /// - Returns: The path to write, or nil when the page may not write `key`.
    public static func writablePath(_ key: String) -> [String]? {
        guard AgentPaneDisplaySettingsSchema.keys.contains(key) else { return nil }
        return key.split(separator: ".").map(String.init)
    }
}

/// The chat display rows' logic; the rows, paths, defaults and ranges are generated from
/// schemas/settings/source/agent-pane-display.json (Schema/SettingsSchema+AgentPaneDisplay.generated.swift).
nonisolated extension AgentPaneDisplaySettingsSchema {
    /// Every row's key (agents may set them: looks only).
    static var keys: Set<String> { Set(descriptors.map(\.id)) }

    /// The key the Session Info row had before (``RenamedSettingKeys``); a file that still holds it applies.
    static let legacySessionInfoPlacementPath = ["agentPane", "display", "inspector", "placement"]

    /// `agentPane.display.minimap`, the Chat Minimap row.
    static let minimapKey = minimapPath.joined(separator: ".")

    /// A stored value as the chat page and schema readers read it. `agentPane.display.minimap` was an on/off toggle
    /// before it was the Rail / Full Map / Off choice: on (`true`) was the full map, and off (`false`)
    /// left the chat to the thread minimap experiment, which no value means now. Every other value
    /// is returned as stored; the row still checks it.
    ///
    /// - Parameters:
    ///   - id: The dotted key.
    ///   - value: The value cmux-next.json holds.
    /// - Returns: The value to check against the row, or nil for none.
    static func pageValue(_ id: String, _ value: JSONValue) -> JSONValue? {
        guard id == minimapKey, case .bool(let on) = value else { return value }
        return on ? .string("full") : nil
    }
}
