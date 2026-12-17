@testable import CmuxNextSettings
import Testing

/// The agent chat's look (Settings > Appearance > Agent Chat, the chat's ··· menu Text & Width
/// popover; plans/cmux-next/chat-display-settings-DESIGN.md): each row has the page's default and
/// range and an agent may set it (looks only); the page gets the chat's values and the Markdown
/// viewer values it follows, and may write only the chat's own keys.
struct AgentPaneDisplaySettingTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let key: String
        let fallback: JSONValue?
        let accepted: [JSONValue]
        let refused: [JSONValue]
        /// False for a row only the person sets (its agent-policy file says `userOnly`).
        var agentSettable = true
        var testDescription: String { key }
    }

    static let rows: [Row] = [
        Row(key: "agentPane.display.harnessPlacement", fallback: .string("symbols"),
            accepted: [.string("symbols"), .string("left"), .string("top"), .string("compact")],
            refused: [.string("right"), .bool(true)]),
        Row(key: "agentPane.display.width", fallback: .number(800),
            accepted: [.number(480), .number(1200), .number(4000), .string("narrow"), .string("medium"), .string("wide")],
            refused: [.number(100), .number(5000), .string("wider")]),
        Row(key: "agentPane.display.fullWidth", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("yes")]),
        // The model picker's harness tabs, first to last (webviews modelPickerOrder.ts): empty is the default order.
        Row(key: "agentPane.display.modelPickerOrder", fallback: .array([]),
            accepted: [.array([.string("gemini"), .string("claude")])], refused: [.string("gemini")]),
        // What the model chip opens (webviews ModelPicker.tsx): the harness columns unless a look picks the compact menu.
        Row(key: "agentPane.display.modelPickerStyle", fallback: .string("list"), accepted: [.string("menu")],
            refused: [.string("columns"), .bool(true)]),
        // The model menus' update footer: every outdated agent CLI unless a look keeps it to the chat's own.
        Row(key: "agentPane.display.ownHarnessUpdatesOnly", fallback: .bool(false), accepted: [.bool(true)],
            refused: [.string("own")]),
        // The VS Code-style chat minimap: off unless turned on.
        Row(key: "agentPane.display.vscodeMinimap", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("on")]),
        // Status pills on the live chats of All Chats (a taste prototype): off unless turned on.
        Row(key: "agentPane.display.chatListStatusPills", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("on")]),
        // The header title as a monospace slash path (taste prototype): off, the plain title.
        Row(key: "agentPane.display.headerBreadcrumb", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("on")]),
        // "Subagent of <chat>" beside a subagent's name in its own pane's header: off, the name alone.
        Row(key: "agentPane.display.subagentOf", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("on")]),
        // A sent prompt pops in and settles (webviews conversation.css SEND-POP): off unless switched on.
        Row(key: "agentPane.display.compactShortTurns", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("on")]),
        Row(key: "agentPane.display.sendPop", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("on")]),
        // A sent prompt scrolls to the top with room below for the reply: off, the view follows the bottom.
        Row(key: "agentPane.display.sendScrollsToTop", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("on")]),
        // The hat over the composer tucked away to its pull tab: off, it shows.
        Row(key: "agentPane.display.trayTucked", fallback: .bool(false), accepted: [.bool(true)], refused: [.string("on")]),
        // Where the hat's tuck handle sits along the composer's top edge: the middle unless set.
        Row(key: "agentPane.display.trayHandle", fallback: .string("middle"), accepted: [.string("left"), .string("right")],
            refused: [.string("top"), .bool(true)]),
        // A sender's icon: the family's mark big, a diamond badge at its bottom right, unless set.
        Row(key: "agentPane.display.senderIcon.lead", fallback: .string("family"), accepted: [.string("session")],
            refused: [.string("big"), .bool(true)]),
        Row(key: "agentPane.display.senderIcon.badge", fallback: .string("diamond"),
            accepted: [.string("robot"), .string("none")], refused: [.string("cloud"), .bool(true)]),
        Row(key: "agentPane.display.senderIcon.corner", fallback: .string("bottom-right"),
            accepted: [.string("bottom-left"), .string("top-right"), .string("top-left")],
            refused: [.string("right"), .bool(true)]),
        Row(key: "agentPane.display.font.preset", fallback: .string("markdown"),
            accepted: [.string("system"), .string("serif"), .string("mono")], refused: [.string("comic")]),
        // The whole chat's face: the macOS system font unless one of the candidates is picked
        // (ab5bc5a1, Font-order: "default fonts on cmux for everything should be macos default, not inter").
        Row(key: "agentPane.display.font.ui", fallback: .string("system-ui"),
            accepted: [.string("verdana"), .string("roboto"), .string("plex"), .string("source-sans"), .string("geist"),
                       .string("inter"), .string("inter-tuned"), .string("system-ui-tight"),
                       .string("cmux-sans"), .string("cmux-sans-squat"), .string("cmux-sans-candy"), .string("cmux-sans-open"),
                       .string("hanken"), .string("atkinson")],
            refused: [.string("comic"), .string("system"), .bool(true)]),
        // A font pack's weights and reply size (webviews chatDisplay.ts): none unless a pack or the person sets them.
        Row(key: "agentPane.display.font.uiWeight", fallback: nil, accepted: [.number(100), .number(430), .number(900)],
            refused: [.number(50), .number(1000), .string("bold")]),
        Row(key: "agentPane.display.font.proseWeight", fallback: nil, accepted: [.number(380), .number(700)],
            refused: [.number(0), .number(950), .string("light")]),
        Row(key: "agentPane.display.font.proseScale", fallback: nil, accepted: [.number(0.8), .number(1.095), .number(1.4)],
            refused: [.number(0.5), .number(2), .string("large")]),
        Row(key: "agentPane.display.font.size", fallback: .number(14), accepted: [.number(10), .number(28)],
            refused: [.number(4), .number(40)]),
        Row(key: "agentPane.display.font.lineHeight", fallback: .number(1.625), accepted: [.number(1.2), .number(2.4)],
            refused: [.number(0.5), .number(4)]),
        Row(key: "agentPane.display.code.family", fallback: nil, accepted: [.string("JetBrains Mono")], refused: [.number(3)]),
        Row(key: "agentPane.display.code.scale", fallback: nil, accepted: [.number(0.6), .number(1.25)],
            refused: [.number(0.2), .number(3)]),
        Row(key: "agentPane.display.sessionInfo.placement", fallback: .string("overlay"), accepted: [.string("push")],
            refused: [.string("left"), .bool(true)]),
        Row(key: "agentPane.display.environment.placement", fallback: .string("left"),
            accepted: [.string("right"), .string("off")], refused: [.string("overlay"), .bool(true)]),
        // The Environment card and the changes pill (webviews session-info/EnvironmentCard.tsx): off by default.
        Row(key: "agentPane.display.environmentCard", fallback: .bool(false), accepted: [.bool(true)],
            refused: [.string("on")]),
        Row(key: "agentPane.display.changesPill", fallback: .bool(false), accepted: [.bool(true)],
            refused: [.string("on")]),
        // The floating turn Preview window (webviews liveFrames/FramesDock.tsx): off by default (issue 73995).
        // Only the person turns it on, never an agent (agent-policy/agentPane.display.framesPreview.json, #74040).
        Row(key: "agentPane.display.framesPreview", fallback: .bool(false), accepted: [.bool(true)],
            refused: [.string("on")], agentSettable: false),
        Row(key: "agentPane.display.minimap", fallback: .string("compact"), accepted: [.string("off")],
            refused: [.bool(true), .string("left"), .string("full")]),
        // The chat detail ladder (Messages, Normal, Thinking, Verbose) of a chat without its own level.
        Row(key: "agentPane.display.detail", fallback: .string("normal"),
            accepted: [.string("messages"), .string("thinking"), .string("verbose")], refused: [.string("loud"), .bool(true)]),
        // The two keys the ladder replaced: off the page, still read.
        Row(key: "agentPane.display.transcriptView", fallback: .string("normal"),
            accepted: [.string("thinking"), .string("verbose")], refused: [.string("loud"), .bool(true)]),
        Row(key: "agentPane.display.presentation", fallback: .string("transcript"),
            accepted: [.string("messages")], refused: [.string("bubbles"), .bool(true)]),
        Row(key: "agentPane.display.statusVerbs.mode", fallback: .string("thinking"),
            accepted: [.string("thinking"), .string("custom")], refused: [.string("random"), .bool(true)]),
        Row(key: "agentPane.display.statusVerbs.custom", fallback: nil,
            accepted: [.string("Reading, Planning")], refused: [.number(3)]),
        Row(key: "agentPane.display.rail.side", fallback: .string("left"), accepted: [.string("right")],
            refused: [.string("top"), .bool(true)]),
        Row(key: "markdown.code.family", fallback: nil, accepted: [.string("Menlo")], refused: [.bool(true)]),
        // How the running tray names background commands: preset names and rules of one's own.
        Row(key: "agentPane.display.commandLabels", fallback: .array([]),
            accepted: [.array([.string("cmux-fleet"), .object(["program": .string("deploy"), "label": .string("Deploying")])]),
                       .array([.object(["match": .string("^x"), "label": .string("X"), "icon": .string("cloud")])])],
            refused: [.string("cmux-fleet"), .array([.object(["label": .string("x")])]), .array([.string(" ")])]),
    ]

    @Test func thePageGetsAValidCommandLabelsListAndNotAnInvalidOne() {
        let key = "agentPane.display.commandLabels"
        let valid: JSONValue = ["agentPane": ["display": ["commandLabels": .array([.string("cmux-fleet")])]]]
        #expect(AgentPaneDisplaySetting(fileRoot: valid).values[key] == .array([.string("cmux-fleet")]))
        let invalid: JSONValue = ["agentPane": ["display": ["commandLabels": .array([.number(1)])]]]
        #expect(AgentPaneDisplaySetting(fileRoot: invalid).values[key] == nil)
    }

    /// The transcript look (docs/cmux-next/transcript-customization.md): a theme file's look and
    /// tokens reach the page (the effective root), and the tokens row takes an object of strings and
    /// numbers only.
    @Test func theTranscriptLookComesFromTheEffectiveRootAndTheTokensAreAnObject() {
        let look = "agentPane.display.transcriptLook", tokens = "agentPane.display.transcriptTokens"
        let file: JSONValue = ["agentPane": ["display": ["width": .number(900)]]]
        let themed: JSONValue = ["agentPane": ["display": [
            "width": .number(1200), "transcriptLook": .string("studio"),
            "transcriptTokens": .object(["userMessage.radius": .number(20), "timestamps": .string("always")]),
        ]]]
        let display = AgentPaneDisplaySetting(fileRoot: file, lookRoot: themed)
        #expect(display.values[look] == .string("studio"))
        #expect(display.values[tokens] == .object(["userMessage.radius": .number(20), "timestamps": .string("always")]))
        #expect(display.values["agentPane.display.width"] == .number(900))
        #expect(AgentPaneDisplaySetting(fileRoot: file).values[look] == nil)
        #expect(!TranscriptTokensSetting.accepts(.array([])))
        #expect(!TranscriptTokensSetting.accepts(.object(["fill": .bool(true)])))
        let bad: JSONValue = ["agentPane": ["display": ["transcriptLook": .string("retro")]]]
        #expect(AgentPaneDisplaySetting(fileRoot: bad).values[look] == nil)
    }

    /// The reply streaming style (`agentPane.display.streaming`, webviews streamingStyle.ts): a theme
    /// or profile file's value reaches the page, and a value outside words, lines and instant does not.
    @Test func theStreamingStyleComesFromTheEffectiveRootAndTakesItsThreeValues() {
        let key = "agentPane.display.streaming"
        let themed: JSONValue = ["agentPane": ["display": ["streaming": .string("instant")]]]
        #expect(AgentPaneDisplaySetting(fileRoot: ["agentPane": ["display": ["width": .number(900)]]], lookRoot: themed).values[key] == .string("instant"))
        // A theme file may set it: Rust answers which keys are looks (`theme.is_look`, cmux-config LOOK_KEYS; #57013).
        #expect(SettingsSchema.descriptor(for: ["agentPane", "display", "streaming"]).map(ThemeFileOverlay.isLook) == true)
        let lines: JSONValue = ["agentPane": ["display": ["streaming": .string("lines")]]]
        #expect(AgentPaneDisplaySetting(fileRoot: lines).values[key] == .string("lines"))
        let bad: JSONValue = ["agentPane": ["display": ["streaming": .string("typewriter")]]]
        #expect(AgentPaneDisplaySetting(fileRoot: bad).values[key] == nil)
        #expect(SettingsSchema.descriptor(for: ["agentPane", "display", "streaming"])?.defaultValue == .string("words"))
    }

    @Test(arguments: rows)
    func eachRowHasThePageDefaultAndRange(_ row: Row) throws {
        let path = row.key.split(separator: ".").map(String.init)
        let descriptor = try #require(SettingsSchema.descriptor(for: path))
        #expect(descriptor.defaultValue == row.fallback)
        for value in row.accepted { #expect(descriptor.accepts(value), "\(row.key) accepts \(value)") }
        for value in row.refused { #expect(!descriptor.accepts(value), "\(row.key) refuses \(value)") }
        #expect(SettingsSchema.agentSettableKeys.contains(row.key) == row.agentSettable,
                "\(row.key): an agent \(row.agentSettable ? "may" : "may not") set it")
    }

    @Test func harnessPlacementPreservesAbsenceAndForwardsManagedValueSeparately() {
        let key = "agentPane.display.harnessPlacement"
        #expect(AgentPaneDisplaySetting(fileRoot: .object([:])).values[key] == nil)
        let root: JSONValue = ["agentPane": ["display": ["harnessPlacement": "symbols"]]]
        let value = AgentPaneDisplaySetting(fileRoot: root, managedHarnessPlacement: .string("left"))
        #expect(value.values[key] == .string("symbols"))
        #expect(value.values[key + ".managed"] == .string("left"))
    }

    @Test func thePageGetsTheChatKeysAndTheFollowedMarkdownKeysOnly() {
        let root: JSONValue = .object([
            "agentPane": .object(["display": .object([
                "font": .object(["size": .number(16), "lineHeight": .number(9)]),
                "width": .number(1200),
                "environment": .object(["placement": .string("right")]),
            ])]),
            "markdown": .object([
                "font": .object(["preset": .string("serif"), "size": .number(20)]),
                "code": .object(["family": .string("JetBrains Mono"), "scale": .number(0.9)]),
                "layout": .object(["width": .number(60)]),
            ]),
        ])
        let display = AgentPaneDisplaySetting(fileRoot: root)
        #expect(display.values == [
            "agentPane.display.font.size": .number(16),
            "agentPane.display.environment.placement": .string("right"),
            "agentPane.display.width": .number(1200),
            "markdown.font.preset": .string("serif"),
            "markdown.code.family": .string("JetBrains Mono"),
            "markdown.code.scale": .number(0.9),
        ])
        #expect(AgentPaneDisplaySetting(fileRoot: .object([:])) == .fallback)
    }

    /// A font pack's weights and reply size reach the page as written (the Claude look: 430, replies at 1.095);
    /// a value out of range never does.
    @Test func thePageGetsAFontPacksWeightsAndReplyScale() {
        let root: JSONValue = ["agentPane": ["display": ["font": [
            "uiWeight": .number(430), "proseWeight": .number(1000), "proseScale": .number(1.095),
        ]]]]
        let values = AgentPaneDisplaySetting(fileRoot: root).values
        #expect(values["agentPane.display.font.uiWeight"] == .number(430))
        #expect(values["agentPane.display.font.proseScale"] == .number(1.095))
        #expect(values["agentPane.display.font.proseWeight"] == nil)
    }

    /// `agentPane.display.minimap` was an on/off toggle before it was the Rail / Off choice, and Full
    /// Map was a choice until 2026-12-08 (Leo: "let's get rid of it for now as a setting"). A file
    /// either wrote keeps a minimap on the way to the page: `true` and `"full"` arrive as the rail
    /// (`"compact"`), and `false` (the experiment decides) arrives as no value at all, as before.
    /// Without this the choice row refused them, the page got nothing, and a person who had the
    /// map on lost the rail too.
    @Test func theOldMinimapToggleKeepsItsMeaning() {
        func page(_ value: JSONValue) -> JSONValue? {
            let root: JSONValue = .object(["agentPane": .object(["display": .object(["minimap": value])])])
            return AgentPaneDisplaySetting(fileRoot: root).values["agentPane.display.minimap"]
        }
        #expect(page(.bool(true)) == .string("compact"))
        #expect(page(.string("full")) == .string("compact"))
        #expect(page(.bool(false)) == nil)
        #expect(page(.string("compact")) == .string("compact"))
        #expect(page(.string("off")) == .string("off"))
        #expect(page(.string("yes")) == nil)
    }

    /// The Session Info row was `agentPane.display.inspector.placement`: a file that still holds the
    /// old key keeps its Push or Overlay on the page, and the new key wins when both are set.
    @Test func theOldSessionInfoKeyStillApplies() {
        let key = "agentPane.display.sessionInfo.placement"
        func page(_ display: [String: JSONValue]) -> JSONValue? {
            AgentPaneDisplaySetting(fileRoot: .object(["agentPane": .object(["display": .object(display)])])).values[key]
        }
        let old: JSONValue = .object(["placement": .string("push")])
        #expect(page(["inspector": old]) == .string("push"))
        #expect(page(["inspector": old, "sessionInfo": .object(["placement": .string("overlay")])]) == .string("overlay"))
        #expect(page(["inspector": .object(["placement": .string("left")])]) == nil)
    }

    @Test(arguments: [true, false])
    func theOldMinimapToggleAgreesAcrossSettingsAndTheChat(_ on: Bool) throws {
        let path = ["agentPane", "display", "minimap"]
        let descriptor = try #require(SettingsSchema.descriptor(for: path))
        let root: JSONValue = .object(["agentPane": .object(["display": .object(["minimap": .bool(on)])])])
        let expected: JSONValue = .string(on ? "full" : "compact")
        // Settings and the palette read this descriptor value.
        #expect(descriptor.effectiveValue(in: root) == expected)
        let chat = AgentPaneDisplaySetting(fileRoot: root).values[descriptor.id] ?? descriptor.defaultValue
        #expect(chat == expected)
    }

    @Test func thePageFollowsMinimalMode() {
        let on: JSONValue = .object(["sidebar": .object(["minimal": .bool(true), "density": .string("compact")])])
        #expect(AgentPaneDisplaySetting(fileRoot: on).values == ["sidebar.minimal": .bool(true)])
        let bad: JSONValue = .object(["sidebar": .object(["minimal": .string("yes")])])
        #expect(AgentPaneDisplaySetting(fileRoot: bad) == .fallback)
    }

    @Test func statusVerbsReachThePageThroughDisplaySettings() {
        let root: JSONValue = ["agentPane": ["display": ["statusVerbs": [
            "mode": "custom", "custom": "Reading, Planning",
        ]]]]
        let values = AgentPaneDisplaySetting(fileRoot: root).values
        #expect(values["agentPane.display.statusVerbs.mode"] == .string("custom"))
        #expect(values["agentPane.display.statusVerbs.custom"] == .string("Reading, Planning"))
    }

    @Test(arguments: [
        "agentPane.display.width", "agentPane.display.code.family", "agentPane.display.font.size",
        "agentPane.display.sessionInfo.placement", "agentPane.display.environment.placement",
        "agentPane.display.minimap", "agentPane.display.detail", "agentPane.display.transcriptView", "agentPane.display.presentation", "agentPane.display.rail.side",
        "agentPane.display.statusVerbs.mode", "agentPane.display.statusVerbs.custom",
    ])
    func thePageMayWriteTheChatKeys(_ key: String) {
        #expect(AgentPaneDisplaySetting.writablePath(key) == key.split(separator: ".").map(String.init))
    }

    @Test(arguments: ["markdown.font.size", "terminal.fontFamily", "agentPane.showDictation", "agentPane.display", "sidebar.minimal", ""])
    func thePageMayWriteNoOtherKey(_ key: String) {
        #expect(AgentPaneDisplaySetting.writablePath(key) == nil)
    }
}
