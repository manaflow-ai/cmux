/// The skill files, as `(path inside the plugin's skills/, text)`.
pub(super) static SKILL_FILES: &[(&str, &str)] = &[
    ("cmux-browser/SKILL.md", include_str!("../../../../../skills/cmux-browser/SKILL.md")),
    (
        "cmux-browser/references/repl-guide.md",
        include_str!("../../../cmux-browser-host/js/guide.md"),
    ),
    (
        "cmux-browser/references/authentication.md",
        include_str!("../../../../../skills/cmux-browser/references/authentication.md"),
    ),
    (
        "cmux-browser/references/commands.md",
        include_str!("../../../../../skills/cmux-browser/references/commands.md"),
    ),
    (
        "cmux-browser/references/proxy-support.md",
        include_str!("../../../../../skills/cmux-browser/references/proxy-support.md"),
    ),
    (
        "cmux-browser/references/session-management.md",
        include_str!("../../../../../skills/cmux-browser/references/session-management.md"),
    ),
    (
        "cmux-browser/references/snapshot-refs.md",
        include_str!("../../../../../skills/cmux-browser/references/snapshot-refs.md"),
    ),
    (
        "cmux-browser/references/surface-discovery.md",
        include_str!("../../../../../skills/cmux-browser/references/surface-discovery.md"),
    ),
    (
        "cmux-browser/references/video-recording.md",
        include_str!("../../../../../skills/cmux-browser/references/video-recording.md"),
    ),
    (
        "cmux-browser/templates/authenticated-session.sh",
        include_str!("../../../../../skills/cmux-browser/templates/authenticated-session.sh"),
    ),
    (
        "cmux-browser/templates/capture-workflow.sh",
        include_str!("../../../../../skills/cmux-browser/templates/capture-workflow.sh"),
    ),
    (
        "cmux-browser/templates/form-automation.sh",
        include_str!("../../../../../skills/cmux-browser/templates/form-automation.sh"),
    ),
    (
        "cmux-computer-use/SKILL.md",
        include_str!("../../../../../skills/cmux-computer-use/SKILL.md"),
    ),
    (
        "cmux-customization/SKILL.md",
        include_str!("../../../../../skills/cmux-customization/SKILL.md"),
    ),
    // The ip_* tools live in the main `cmux` server, so the skill has no SKILL_SERVERS row.
    ("cmux-iphone-use/SKILL.md", include_str!("../../../../../skills/cmux-iphone-use/SKILL.md")),
    (
        "cmux-customization/references/examples.md",
        include_str!("../../../../../skills/cmux-customization/references/examples.md"),
    ),
    (
        "cmux-customization/references/local-app-views.md",
        include_str!("../../../../../skills/cmux-customization/references/local-app-views.md"),
    ),
    (
        "cmux-customization/references/viewer-types.md",
        include_str!("../../../../../skills/cmux-customization/references/viewer-types.md"),
    ),
    ("cmux-native-pane/SKILL.md", include_str!("../../../../../skills/cmux-native-pane/SKILL.md")),
    // Diagrams, charts, math, decks, documents and opening pages beside the chat (hq
    // docs/design/next-rich-output.md). The deck template is a file the agent copies.
    ("cmux-rich-output/SKILL.md", include_str!("../../skills/cmux-rich-output/SKILL.md")),
    ("cmux-rich-output/templates/deck.html", super::RICH_OUTPUT_DECK_HTML),
    ("agents/SKILL.md", include_str!("../../skills/agents/SKILL.md")),
    // When and how to ask for one root command (`request_elevation`, `hub/elevation.rs`).
    ("cmux-sudo/SKILL.md", include_str!("../../skills/cmux-sudo/SKILL.md")),
];
