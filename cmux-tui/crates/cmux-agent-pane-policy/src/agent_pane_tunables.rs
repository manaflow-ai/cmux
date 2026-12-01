//! The agent pane's Debug Settings declarations (DEV and NIGHTLY) and the page's `<html>`
//! `data-*` attributes they set: ports `AgentPaneTunables` (CmuxNextAgentPane
//! AgentPaneTunables.swift, +NeedsYou) and its `attributes(...)` and `documentScript`. The Swift
//! host builds each `Tunable` from [`TUNABLES`] (op `agent_pane_tunables`) and asks
//! [`document`] (op `agent_pane_document`) for a new page's attributes; it keeps only the typed
//! handles, the settings reads and the localized harness placement. Parity: the case file
//! `tests/cases/agent_pane_tunables.json` holds the Swift declarations and outputs at 4aedb396
//! (tests/agent_pane_tunables.rs; the Swift host's AgentPaneTunablesParityTests).

use serde_json::{Map, Value, json};

/// Which Debug Settings section a tunable is in: `PageTunables.section` or `.panes`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Section {
    /// `PageTunables.section` (`pages`).
    Pages,
    /// `TunableSection.panes` (`panes`).
    Panes,
}

impl Section {
    fn id(self) -> &'static str {
        match self {
            Self::Pages => "pages",
            Self::Panes => "panes",
        }
    }
}

/// A tunable's default: a toggle's or a choice's (its choice table and raw value).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Default {
    /// `Tunable<Bool>.toggle`.
    Bool(bool),
    /// `Tunable<Choice>.choice`: the Swift enum's name and the raw value of its default.
    Choice(&'static str, &'static str),
}

/// One declaration: the arguments of its `Tunable.toggle` or `.choice`.
#[derive(Clone, Copy, Debug)]
pub struct Declaration {
    /// The Swift name (`AgentPaneTunables.pageHost`'s `pageHost`).
    pub name: &'static str,
    /// The override file's key.
    pub key: &'static str,
    /// Its Debug Settings section.
    pub section: Section,
    /// Its Debug Settings label.
    pub label: &'static str,
    /// Its Debug Settings help.
    pub help: &'static str,
    /// Its default.
    pub default: Default,
    /// "Copy as Swift defaults"'s name.
    pub code: &'static str,
}

/// The choice enums' cases: Swift enum name, then each raw value and Debug Settings title, in case order.
pub const CHOICES: [(&str, &[(&str, &str)]); 9] = [
    (
        "AgentPaneHeaderMotion",
        &[
            ("still", "Still (shipped)"),
            ("animated-cue", "Animated: cue (plate grows, activity dot)"),
            ("animated-spring", "Animated: spring (icons arrive, neighbours glide)"),
            ("animated-morph", "Animated: morph (icon becomes the tab, hover preview)"),
        ],
    ),
    (
        "AgentPaneTopStripStyle",
        &[
            ("default", "Default (chat: tab on the card; New Tab: text above it)"),
            ("bump", "Bump (tab a few px above, own hairline)"),
            ("plain", "Plain (floating text, no chrome)"),
            ("tray", "Tray (filled, tucked under the card)"),
        ],
    ),
    (
        "AgentPaneThoughtHeader",
        &[("duration", "Thought for 12s (default)"), ("preview", "Thought, then its first line")],
    ),
    (
        "AgentPaneThoughtFoldThreshold",
        &[
            ("every", "Every finished thought (default)"),
            ("viewport", "Taller than the transcript"),
            ("codex", "Taller than seven lines (Codex)"),
        ],
    ),
    ("AgentPaneTurnActionsPlacement", &[("right", "Right (default)"), ("left", "Left")]),
    (
        "AgentPaneReasoningSliderStyle",
        &[("accent", "Accent (current)"), ("minimal", "Minimal (quiet fill, outlined thumb)")],
    ),
    (
        "AgentPaneModelMenuStyle",
        &[("compact", "Compact (default)"), ("full", "Full picker (harness rail and search)")],
    ),
    (
        "AgentPaneSidebarPreviewVariant",
        &[
            ("card", "Card (current)"),
            ("quiet", "Quiet (flatter)"),
            ("outline", "Outline (rim, no shadow)"),
        ],
    ),
    (
        "AgentPaneNeedsYouStyle",
        &[
            ("pinned", "Pinned list with answers (default)"),
            ("compact", "Compact list, one line per ask"),
            ("off", "Off"),
        ],
    ),
];

/// Every declaration but `harnessPlacement`, whose label, help and titles are localized in Swift.
pub const TUNABLES: [Declaration; 18] = [
    Declaration {
        name: "pageHost",
        key: "agent.pageHost",
        section: Section::Pages,
        label: "Agent pane on the page host",
        help: "New agent tabs load cmux-page://cmux.agent/ on the shared page host.",
        default: Default::Bool(false),
        code: "AgentPaneTunables.pageHost",
    },
    Declaration {
        name: "chromium",
        key: "agent.chromium",
        section: Section::Pages,
        label: "Agent chat in Chromium (spike)",
        help: "New agent tabs show in Chromium instead of WebKit, on the page host, when the browser engine is Chromium.",
        default: Default::Bool(true),
        code: "AgentPaneTunables.chromium",
    },
    Declaration {
        name: "sessionInfo",
        key: "agent.sessionInfo",
        section: Section::Pages,
        label: "Session Info",
        help: "A header toggle opens Session Info at the right of the chat: its environment, context, pull requests, subagents, background tasks and outputs.",
        default: Default::Bool(true),
        code: "AgentPaneTunables.sessionInfo",
    },
    Declaration {
        name: "nativeSessionInfo",
        key: "agent.sessionInfo.native",
        section: Section::Pages,
        label: "Session Info drawn natively",
        help: "The App draws Session Info over the agent pane; off, the chat page draws it.",
        default: Default::Bool(false),
        code: "AgentPaneTunables.nativeSessionInfo",
    },
    Declaration {
        name: "terminalButtonAdds",
        key: "agentChat.terminalButtonAdds",
        section: Section::Panes,
        label: "Terminal button adds a terminal",
        help: "Each click of an agent chat's Terminal button opens a new terminal right of the last one and focuses it, instead of closing the terminal it opened. Off: the button toggles its terminal.",
        default: Default::Bool(true),
        code: "AgentPaneTunables.terminalButtonAdds",
    },
    Declaration {
        name: "headerMotion",
        key: "agentChat.headerMotion",
        section: Section::Panes,
        label: "Chat header icon motion",
        help: "How the agent chat's top-right icons move: still (shipped), a cue (the pressed plate grows, a dot while the turn runs), a spring (icons arrive and make room), or a morph (an icon becomes the pane's tab, hover previews it). Follows the agent pane's Motion setting.",
        default: Default::Choice("AgentPaneHeaderMotion", "still"),
        code: "AgentPaneTunables.headerMotion",
    },
    Declaration {
        name: "thoughtFoldThreshold",
        key: "agentPane.debug.thoughtFoldThreshold",
        section: Section::Pages,
        label: "Thought fold",
        help: "Fold every finished thought to Thought for 12s, or only one taller than Codex's seven lines (140px), the viewport a long thought streams in, showing shorter ones in full. New agent tabs.",
        default: Default::Choice("AgentPaneThoughtFoldThreshold", "every"),
        code: "AgentPaneTunables.thoughtFoldThreshold",
    },
    Declaration {
        name: "thoughtHeader",
        key: "agentPane.debug.thoughtHeader",
        section: Section::Pages,
        label: "Folded thought header",
        help: "A folded thought reads how long the agent thought, or Thought and its first line. New agent tabs.",
        default: Default::Choice("AgentPaneThoughtHeader", "duration"),
        code: "AgentPaneTunables.thoughtHeader",
    },
    Declaration {
        name: "topStripStyle",
        key: "agentPane.debug.topStripStyle",
        section: Section::Pages,
        label: "Composer top strip style",
        help: "What stands on the composer's top edge (location strip, queued prompts): today's tab, a separate bump, plain text, or a tray tucked under the card. New agent tabs.",
        default: Default::Choice("AgentPaneTopStripStyle", "default"),
        code: "AgentPaneTunables.topStripStyle",
    },
    Declaration {
        name: "turnActionsPlacement",
        key: "agentPane.debug.turnActionsPlacement",
        section: Section::Pages,
        label: "Turn footer actions",
        help: "Place the answer footer's copy, retry and fork actions on the left, under the answer as Claude Code desktop does, or on the right.",
        default: Default::Choice("AgentPaneTurnActionsPlacement", "left"),
        code: "AgentPaneTunables.turnActionsPlacement",
    },
    Declaration {
        name: "boundedChatWindow",
        key: "agent.boundedChatWindow",
        section: Section::Pages,
        label: "Agent chat: bounded history window",
        help: "Older turns page in as whole-turn windows and the scrollbar covers the loaded window, not the whole chat.",
        default: Default::Bool(true),
        code: "AgentPaneTunables.boundedChatWindow",
    },
    Declaration {
        name: "composerPlainFooter",
        key: "agent.composerPlainFooter",
        section: Section::Pages,
        label: "Agent composer: plain footer",
        help: "The composer's model, effort and mode chips draw as plain text until hovered, focused or open.",
        default: Default::Bool(true),
        code: "AgentPaneTunables.composerPlainFooter",
    },
    Declaration {
        name: "reasoningSlider",
        key: "agent.reasoningSlider",
        section: Section::Pages,
        label: "Reasoning slider in the composer",
        help: "The composer's reasoning menu shows a slider from Faster to Smarter instead of the list of levels.",
        default: Default::Bool(false),
        code: "AgentPaneTunables.reasoningSlider",
    },
    Declaration {
        name: "reasoningSliderStyle",
        key: "agent.reasoningSliderStyle",
        section: Section::Pages,
        label: "Reasoning slider style",
        help: "Visual treatment for the opt-in reasoning slider: today's accent treatment or a quieter outlined thumb.",
        default: Default::Choice("AgentPaneReasoningSliderStyle", "accent"),
        code: "AgentPaneTunables.reasoningSliderStyle",
    },
    Declaration {
        name: "modelMenu",
        key: "agent.modelMenu",
        section: Section::Pages,
        label: "Composer model menu",
        help: "Compact: a short menu of numbered models with Effort, Account and More models. Full: the harness rail and search.",
        default: Default::Choice("AgentPaneModelMenuStyle", "compact"),
        code: "AgentPaneTunables.modelMenu",
    },
    Declaration {
        name: "harnessSwitchInStartedChat",
        key: "agent.harnessSwitchInStartedChat",
        section: Section::Pages,
        label: "Allow switching harness in a started chat",
        help: "A chat with a message keeps the model menu's harness rail and Add harness…, and a pick in another harness starts a new chat there.",
        default: Default::Bool(false),
        code: "AgentPaneTunables.harnessSwitchInStartedChat",
    },
    Declaration {
        name: "sidebarPreviewVariant",
        key: "agentPane.debug.sidebarPreviewVariant",
        section: Section::Pages,
        label: "Sidebar preview variant",
        help: "Visual treatment for the session sidebar's latest-reply hover preview: card, quiet, or outline.",
        default: Default::Choice("AgentPaneSidebarPreviewVariant", "card"),
        code: "AgentPaneTunables.sidebarPreviewVariant",
    },
    Declaration {
        name: "needsYou",
        key: "agentPane.debug.needsYou",
        section: Section::Pages,
        label: "Needs you list in the chat header",
        help: "A badge in the agent chat header counts every open ask; a press lists them with one-click answers, Go to source and Ask about this. New agent tabs.",
        default: Default::Choice("AgentPaneNeedsYouStyle", "pinned"),
        code: "AgentPaneTunables.needsYou",
    },
    Declaration {
        name: "needsYouPill",
        key: "agentPane.debug.needsYouPill",
        section: Section::Pages,
        label: "Needs your input pill",
        help: "While an agent waits on you, the floating Jump to latest button reads Needs your input and goes to the ask. New agent tabs.",
        default: Default::Bool(false),
        code: "AgentPaneTunables.needsYouPill",
    },
];

/// The table as JSON, for the Swift host: `{"tunables": [{name, key, section, label, help,
/// kind: "bool"|"choice", default, choice?}], "choices": {Enum: [[raw, title], ..]}}`.
pub fn table() -> Value {
    let tunables: Vec<Value> = TUNABLES
        .iter()
        .map(|t| {
            let mut row = json!({
                "name": t.name, "key": t.key, "section": t.section.id(), "label": t.label,
                "help": t.help, "code": t.code,
            });
            if let Some(row) = row.as_object_mut() {
                match t.default {
                    Default::Bool(on) => {
                        row.insert("kind".into(), json!("bool"));
                        row.insert("default".into(), json!(on));
                    }
                    Default::Choice(choice, raw) => {
                        row.insert("kind".into(), json!("choice"));
                        row.insert("choice".into(), json!(choice));
                        row.insert("default".into(), json!(raw));
                    }
                }
            }
            row
        })
        .collect();
    let choices: Map<String, Value> = CHOICES
        .iter()
        .map(|(name, cases)| {
            let cases: Vec<Value> = cases.iter().map(|(raw, title)| json!([raw, title])).collect();
            ((*name).to_owned(), Value::Array(cases))
        })
        .collect();
    json!({"tunables": tunables, "choices": choices})
}

/// What a new agent page's `<html>` gets from these tunables (Swift
/// `AgentPaneTunables.attributes`): only a value that is not the page's own default sets an
/// attribute. `icon_family` is `IconFamily.overlay` (None for the pack).
#[derive(Clone, Copy, Debug)]
pub struct Page<'a> {
    /// `agentPane.debug.topStripStyle`'s raw value.
    pub top_strip: &'a str,
    /// `agentPane.debug.thoughtHeader`'s raw value.
    pub thought_header: &'a str,
    /// `agentPane.debug.thoughtFoldThreshold`'s raw value.
    pub thought_fold: &'a str,
    /// The Needs you style the page gets (`needsYouStyle(installed:debug:)`).
    pub needs_you: &'a str,
    /// `agentPane.debug.needsYouPill`.
    pub needs_you_pill: bool,
    /// `IconFamily.overlay`.
    pub icon_family: Option<&'a str>,
}

/// The attribute names (without `data-`) and values, in name order.
pub fn attributes(page: &Page<'_>) -> Vec<(&'static str, String)> {
    let mut out: Vec<(&'static str, String)> = Vec::new();
    if let Some(overlay) = page.icon_family {
        out.push(("icon-family", overlay.to_owned()));
    }
    if page.needs_you != "pinned" {
        out.push(("needs-you", page.needs_you.to_owned()));
    }
    if !page.needs_you_pill {
        out.push(("needs-you-pill", "off".to_owned()));
    }
    if page.thought_fold != "every" {
        out.push(("thought-fold-threshold", page.thought_fold.to_owned()));
    }
    if page.thought_header != "duration" {
        out.push(("thought-header", page.thought_header.to_owned()));
    }
    if page.top_strip != "default" {
        out.push(("top-strip", page.top_strip.to_owned()));
    }
    out
}

/// The attributes as a script run at document start, for the pane's own web view (Swift
/// `documentScript`); None when there are none. Names and values are fixed lowercase strings, so
/// they need no escaping.
pub fn script(attributes: &[(&str, String)]) -> Option<String> {
    if attributes.is_empty() {
        return None;
    }
    let sets: Vec<String> = attributes
        .iter()
        .map(|(name, value)| {
            format!("document.documentElement.setAttribute('data-{name}', '{value}');")
        })
        .collect();
    let sets = sets.join(" ");
    // At document start the parser may not have made <html> yet; the page's scripts run later.
    Some(format!(
        "(() => {{ const set = () => {{ {sets} }}; if (document.documentElement) set(); else document.addEventListener('readystatechange', set, {{ once: true }}); }})();"
    ))
}

/// Op `agent_pane_document` `{top_strip, thought_header, thought_fold, needs_you, needs_you_pill,
/// icon_family|null}`: `{"attributes": {name: value}, "script": text|null}`. None for a request
/// with a missing or mistyped field.
pub fn document(request: &Value) -> Option<Value> {
    let text = |key: &str| request.get(key).and_then(Value::as_str);
    let icon_family = match request.get("icon_family") {
        None | Some(Value::Null) => None,
        Some(Value::String(overlay)) => Some(overlay.as_str()),
        Some(_) => return None,
    };
    let page = Page {
        top_strip: text("top_strip")?,
        thought_header: text("thought_header")?,
        thought_fold: text("thought_fold")?,
        needs_you: text("needs_you")?,
        needs_you_pill: request.get("needs_you_pill")?.as_bool()?,
        icon_family,
    };
    let attributes = attributes(&page);
    let script = script(&attributes);
    let map: Map<String, Value> = attributes
        .into_iter()
        .map(|(name, value)| (name.to_owned(), Value::String(value)))
        .collect();
    Some(json!({"attributes": map, "script": script}))
}
