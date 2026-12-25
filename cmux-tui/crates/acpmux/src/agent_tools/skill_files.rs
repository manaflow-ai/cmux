//! Bundled skill files for the session plugin, zstd-compressed at compile time.

macro_rules! packed {
    ($body:expr) => {{
        static PACKED: cmux_embed::PackedStr = $body;
        &PACKED
    }};
}

/// The rich-output deck template, shared with `cmux md deck` (`cmux-tui` `md_deck.rs`) so the
/// binary carries one copy. `static`, not `const`: each `const` use can emit its own copy.
pub static RICH_OUTPUT_DECK_HTML: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../skills/cmux-rich-output/templates/deck.html"));

/// The agents skill, shared with `cli::orchestrate::guide` so the binary carries one copy.
pub(crate) static AGENTS_SKILL_MD: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../skills/agents/SKILL.md"));

/// The skill files, as `(path inside the plugin's skills/, packed text)`.
pub(super) static SKILL_FILES: &[(&str, &cmux_embed::PackedStr)] = &[
    (
        "cmux-browser/SKILL.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/SKILL.md"
        ))),
    ),
    (
        "cmux-browser/references/repl-guide.md",
        packed!(cmux_embed::packed_str!(include_str!("../../../cmux-browser-host/js/guide.md"))),
    ),
    (
        "cmux-browser/references/authentication.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/references/authentication.md"
        ))),
    ),
    (
        "cmux-browser/references/commands.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/references/commands.md"
        ))),
    ),
    (
        "cmux-browser/references/proxy-support.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/references/proxy-support.md"
        ))),
    ),
    (
        "cmux-browser/references/session-management.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/references/session-management.md"
        ))),
    ),
    (
        "cmux-browser/references/snapshot-refs.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/references/snapshot-refs.md"
        ))),
    ),
    (
        "cmux-browser/references/surface-discovery.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/references/surface-discovery.md"
        ))),
    ),
    (
        "cmux-browser/references/video-recording.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/references/video-recording.md"
        ))),
    ),
    (
        "cmux-browser/templates/authenticated-session.sh",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/templates/authenticated-session.sh"
        ))),
    ),
    (
        "cmux-browser/templates/capture-workflow.sh",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/templates/capture-workflow.sh"
        ))),
    ),
    (
        "cmux-browser/templates/form-automation.sh",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-browser/templates/form-automation.sh"
        ))),
    ),
    (
        "cmux-computer-use/SKILL.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-computer-use/SKILL.md"
        ))),
    ),
    (
        "cmux-customization/SKILL.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-customization/SKILL.md"
        ))),
    ),
    (
        "cmux-customization/references/examples.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-customization/references/examples.md"
        ))),
    ),
    (
        "cmux-customization/references/local-app-views.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-customization/references/local-app-views.md"
        ))),
    ),
    (
        "cmux-customization/references/viewer-types.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-customization/references/viewer-types.md"
        ))),
    ),
    (
        "cmux-native-pane/SKILL.md",
        packed!(cmux_embed::packed_str!(include_str!(
            "../../../../../skills/cmux-native-pane/SKILL.md"
        ))),
    ),
    // Diagrams, charts, math, decks, documents and opening pages beside the chat (hq
    // docs/design/next-rich-output.md). The deck template is a file the agent copies.
    (
        "cmux-rich-output/SKILL.md",
        packed!(cmux_embed::packed_str!(include_str!("../../skills/cmux-rich-output/SKILL.md"))),
    ),
    ("cmux-rich-output/templates/deck.html", &RICH_OUTPUT_DECK_HTML),
    ("agents/SKILL.md", &AGENTS_SKILL_MD),
    // When and how to ask for one root command (`request_elevation`, `hub/elevation.rs`).
    (
        "cmux-sudo/SKILL.md",
        packed!(cmux_embed::packed_str!(include_str!("../../skills/cmux-sudo/SKILL.md"))),
    ),
];
