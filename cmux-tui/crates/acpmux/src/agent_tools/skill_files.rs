//! Bundled skill files for the session plugin, solid zstd-compressed at compile time.

/// The rich-output deck template, shared with `cmux md deck` (`cmux-tui` `md_deck.rs`) so the
/// binary carries one copy. `static`, not `const`: each `const` use can emit its own copy.
pub static RICH_OUTPUT_DECK_HTML: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../skills/cmux-rich-output/templates/deck.html"));

/// The agents skill, shared with `cli::orchestrate::guide` so the binary carries one copy.
pub(crate) static AGENTS_SKILL_MD: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../skills/agents/SKILL.md"));

/// The plugin skill files (excluding the two individually shared statics above),
/// solid-packed into one zstd-19 bundle.
pub(super) static SKILL_FILES: cmux_embed::PackedFiles = cmux_embed::packed_files!([
    ("cmux-browser/SKILL.md", include_str!("../../../../../skills/cmux-browser/SKILL.md")),
    (
        "cmux-browser/references/repl-guide.md",
        include_str!("../../../cmux-browser-host/js/guide.md")
    ),
    (
        "cmux-browser/references/authentication.md",
        include_str!("../../../../../skills/cmux-browser/references/authentication.md")
    ),
    (
        "cmux-browser/references/commands.md",
        include_str!("../../../../../skills/cmux-browser/references/commands.md")
    ),
    (
        "cmux-browser/references/proxy-support.md",
        include_str!("../../../../../skills/cmux-browser/references/proxy-support.md")
    ),
    (
        "cmux-browser/references/session-management.md",
        include_str!("../../../../../skills/cmux-browser/references/session-management.md")
    ),
    (
        "cmux-browser/references/snapshot-refs.md",
        include_str!("../../../../../skills/cmux-browser/references/snapshot-refs.md")
    ),
    (
        "cmux-browser/references/surface-discovery.md",
        include_str!("../../../../../skills/cmux-browser/references/surface-discovery.md")
    ),
    (
        "cmux-browser/references/video-recording.md",
        include_str!("../../../../../skills/cmux-browser/references/video-recording.md")
    ),
    (
        "cmux-browser/templates/authenticated-session.sh",
        include_str!("../../../../../skills/cmux-browser/templates/authenticated-session.sh")
    ),
    (
        "cmux-browser/templates/capture-workflow.sh",
        include_str!("../../../../../skills/cmux-browser/templates/capture-workflow.sh")
    ),
    (
        "cmux-browser/templates/form-automation.sh",
        include_str!("../../../../../skills/cmux-browser/templates/form-automation.sh")
    ),
    (
        "cmux-computer-use/SKILL.md",
        include_str!("../../../../../skills/cmux-computer-use/SKILL.md")
    ),
    (
        "cmux-customization/SKILL.md",
        include_str!("../../../../../skills/cmux-customization/SKILL.md")
    ),
    (
        "cmux-customization/references/examples.md",
        include_str!("../../../../../skills/cmux-customization/references/examples.md")
    ),
    (
        "cmux-customization/references/local-app-views.md",
        include_str!("../../../../../skills/cmux-customization/references/local-app-views.md")
    ),
    (
        "cmux-customization/references/viewer-types.md",
        include_str!("../../../../../skills/cmux-customization/references/viewer-types.md")
    ),
    ("cmux-native-pane/SKILL.md", include_str!("../../../../../skills/cmux-native-pane/SKILL.md")),
    ("cmux-rich-output/SKILL.md", include_str!("../../skills/cmux-rich-output/SKILL.md")),
    ("cmux-sudo/SKILL.md", include_str!("../../skills/cmux-sudo/SKILL.md")),
]);

/// Shared skill files whose `PackedStr` statics are also read outside the plugin bundle.
pub(super) static SHARED_SKILL_FILES: &[(&str, &cmux_embed::PackedStr)] = &[
    ("cmux-rich-output/templates/deck.html", &RICH_OUTPUT_DECK_HTML),
    ("agents/SKILL.md", &AGENTS_SKILL_MD),
];

/// Inflates the skill files selected by `keep` without caching the solid bundle.
pub(super) fn inflate_kept(keep: impl Fn(&str) -> bool) -> Vec<(&'static str, String)> {
    let mut out: Vec<(&'static str, String)> =
        SKILL_FILES.inflate_all().into_iter().filter(|(p, _)| keep(p)).collect();
    out.extend(SHARED_SKILL_FILES.iter().filter(|(p, _)| keep(p)).map(|(p, s)| (*p, s.inflate())));
    out
}

/// Every bundled skill file path in declaration order without inflating payloads.
pub(super) fn all_paths() -> impl Iterator<Item = &'static str> {
    SKILL_FILES.keys().chain(SHARED_SKILL_FILES.iter().map(|(p, _)| *p))
}
