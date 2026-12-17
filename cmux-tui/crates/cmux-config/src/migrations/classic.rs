//! Classic cmux settings that cmux-next reads under another key. The app's
//! `migrateClassicSettings` and `importClassicPreferences` ask these through
//! `migrate.classic` and `import.classic_preferences`.
//!
//! Next adopts the classic `cmux.json` as is on first launch, so without
//! [`rename_edits`] a classic key next renamed is silently ignored and the
//! upgrade loses that setting (hq#1870 parity audit, cx-iy8b7). Only renames
//! with the same effect are listed: a key whose classic value next cannot
//! express, or that next spells differently in kind, stays where it is.
//!
//! Classic's Settings window kept most of its settings only in its
//! preferences (UserDefaults), never in `cmux.json`; [`preference_edits`]
//! brings each over once, to the next setting with the same effect. The app reads the preference domains and the file;
//! this decides what to write.

use std::collections::BTreeSet;

use serde_json::{Value, json};

use crate::domains::Domains;
use crate::schema::{self, Schema};
use crate::value::{canonical, value_at};

/// A table entry's next value for a classic value.
#[derive(Debug, Clone, Copy)]
enum To {
    Bool(bool),
    Text(&'static str),
}

/// How a classic value becomes the next value.
#[derive(Debug, Clone, Copy)]
enum Map {
    /// As is.
    Same,
    /// Through a spelling table: a classic value the table doesn't list stays.
    Table(&'static [(&'static str, To)]),
    /// A search URL template: classic's `{query}` is next's `%s`.
    SearchTemplate,
}

/// One classic key and the next key it moves to.
#[derive(Debug, Clone, Copy)]
struct Rename {
    classic: &'static [&'static str],
    next: &'static [&'static str],
    map: Map,
}

const fn rename(classic: &'static [&'static str], next: &'static [&'static str]) -> Rename {
    Rename { classic, next, map: Map::Same }
}

const fn mapped(
    classic: &'static [&'static str],
    next: &'static [&'static str],
    table: &'static [(&'static str, To)],
) -> Rename {
    Rename { classic, next, map: Map::Table(table) }
}

// Spelling tables, shared by the file's keys and the preferences.

/// Classic's ring off kept the flash; next's style "none" would drop both.
const RING: &[(&str, To)] = &[("false", To::Bool(false))];
const PLACEMENT: &[(&str, To)] = &[
    ("top", To::Text("top")),
    ("afterCurrent", To::Text("afterCurrent")),
    ("end", To::Text("bottom")),
];
const EQUALIZE: &[(&str, To)] = &[("true", To::Text("even")), ("false", To::Text("halve"))];
const MINIMAL: &[(&str, To)] = &[
    ("true", To::Text("minimal")),
    ("false", To::Text("standard")),
    ("minimal", To::Text("minimal")),
    ("standard", To::Text("standard")),
];
const HISTORY: &[(&str, To)] =
    &[("true", To::Text("everything")), ("false", To::Text("workspaces"))];
const DISCARD: &[(&str, To)] = &[("false", To::Text("off"))];
const SUPPRESS: &[(&str, To)] = &[("true", To::Text("whenInactive"))];
/// Next moves a workspace only for a notification; agentActivity's extra moves are not ported.
const REORDER: &[(&str, To)] = &[
    ("true", To::Bool(true)),
    ("false", To::Bool(false)),
    ("off", To::Bool(false)),
    ("notifications", To::Bool(true)),
    ("agentActivity", To::Bool(true)),
];
/// Classic's dirty-only asked only with running work; next's switch asks always, the closer one.
const CONFIRM_QUIT: &[(&str, To)] =
    &[("always", To::Bool(true)), ("dirty-only", To::Bool(true)), ("never", To::Bool(false))];
/// Classic `WorkspaceIndicatorStyle` and the spellings it read from earlier releases.
const INDICATOR: &[(&str, To)] = &[
    ("leftRail", To::Text("leftRail")),
    ("rail", To::Text("leftRail")),
    ("solidFill", To::Text("fill")),
    ("border", To::Text("fill")),
    ("wash", To::Text("fill")),
    ("lift", To::Text("fill")),
    ("typography", To::Text("fill")),
    ("washRail", To::Text("fill")),
    ("blueWashColorRail", To::Text("fill")),
];
/// Classic's sound in a focused pane is next's sound always.
const SOUND_FOCUSED: &[(&str, To)] = &[("true", To::Text("always"))];
/// Classic's permission prompts off.
const PERMISSION_OFF: &[(&str, To)] = &[("false", To::Text("off"))];
/// Classic's "never" for a finished turn; its "always" and "whenIdle" are next's banner.
const TURN_NEVER: &[(&str, To)] = &[("never", To::Text("off"))];
/// Classic's `open https://...` not intercepted: programs' links go to the default browser.
const OPEN_SYSTEM: &[(&str, To)] = &[("false", To::Text("system"))];
const ON_OFF: &[(&str, To)] = &[("true", To::Text("on")), ("false", To::Text("off"))];
const LINE_HIGHLIGHT: &[(&str, To)] = &[("true", To::Text("line")), ("false", To::Text("none"))];

/// The renames of classic `cmux.json` keys. Only renames with the same effect
/// are listed: a key whose classic value next cannot express, or that next
/// spells differently in kind, stays where it is.
const RENAMES: &[Rename] = &[
    rename(&["paneBorderColor"], &["layout", "paneBorderColor"]),
    rename(&["activePaneBorderColor"], &["focusRing", "color"]),
    rename(&["notifications", "paneFlashColor"], &["notifications", "attention", "color"]),
    rename(&["notifications", "paneFlash"], &["notifications", "attention", "flash"]),
    rename(
        &["notifications", "paneFlashOnTyping"],
        &["notifications", "attention", "flashOnTyping"],
    ),
    mapped(&["notifications", "unreadPaneRing"], &["notifications", "attention", "persist"], RING),
    mapped(&["app", "newWorkspacePlacement"], &["workspaces", "newPlacement"], PLACEMENT),
    mapped(&["app", "equalizeSplitsOnCreate"], &["layout", "splitSizing"], EQUALIZE),
    mapped(&["app", "minimalMode"], &["window", "titlebar"], MINIMAL),
    mapped(
        &["app", "focusHistoryIncludesPanesAndTabs"],
        &["navigation", "history", "scope"],
        HISTORY,
    ),
    rename(&["diffViewer", "defaultLayout"], &["diff", "layout"]),
    rename(&["browser", "showSearchSuggestions"], &["browser", "omnibar", "remoteSuggestions"]),
    // Before the engine: a custom engine comes over only with its template.
    Rename {
        classic: &["browser", "customSearchEngineURLTemplate"],
        next: &["browser", "customSearchEngine", "search"],
        map: Map::SearchTemplate,
    },
    // Engines next doesn't offer stay unmapped (the row refuses them).
    rename(&["browser", "defaultSearchEngine"], &["browser", "searchEngine"]),
    mapped(&["browser", "discardHiddenWebViews"], &["browser", "hibernation"], DISCARD),
    mapped(&["notifications", "suppressWhenAppFocused"], &["notifications", "desktop"], SUPPRESS),
    rename(&["sidebar", "showPorts"], &["sidebar", "workspaceRow", "ports"]),
    rename(&["sidebar", "showLog"], &["sidebar", "workspaceRow", "log"]),
    rename(&["sidebar", "showProgress"], &["sidebar", "workspaceRow", "progress"]),
    rename(&["sidebar", "showPullRequests"], &["sidebar", "workspaceRow", "pullRequest"]),
    // "Show Branch + Directory" is two rows in next.
    rename(&["sidebar", "showBranchDirectory"], &["sidebar", "workspaceRow", "directory"]),
    rename(&["sidebar", "showBranchDirectory"], &["sidebar", "workspaceRow", "branch"]),
    rename(&["sidebar", "showAgentActivity"], &["sidebar", "workspaceRow", "working"]),
    rename(&["sidebar", "showNotificationMessage"], &["sidebar", "workspaceRow", "notification"]),
    mapped(
        &["app", "reorderOnNotification"],
        &["notifications", "attention", "moveToTop"],
        REORDER,
    ),
    rename(&["app", "appearance"], &["appearance", "mode"]),
    rename(&["app", "warnBeforeQuit"], &["app", "warnBeforeQuitShortcut"]),
    rename(&["app", "systemWideHotkeyEnabled"], &["app", "globalHotKey"]),
    rename(&["notifications", "showInMenuBar"], &["app", "showMenuBarIcon"]),
    rename(
        &["integrations", "claudeCode", "customClaudePath"],
        &["agents", "providers", "claude", "path"],
    ),
    rename(&["automation", "claudeBinaryPath"], &["agents", "providers", "claude", "path"]),
    rename(&["terminal", "autoResumeAgentSessions"], &["sessions", "resumeAgents"]),
    mapped(
        &["sidebar", "activeTabIndicatorStyle"],
        &["workspaceColors", "indicatorStyle"],
        INDICATOR,
    ),
    rename(&["markdown", "fontSize"], &["markdown", "font", "size"]),
    mapped(&["fileEditor", "wordWrap"], &["editor", "wordWrap"], ON_OFF),
    mapped(&["fileEditor", "lineNumbers"], &["editor", "lineNumbers"], ON_OFF),
    rename(&["fileEditor", "indentGuides"], &["editor", "guides", "indentation"]),
    mapped(
        &["fileEditor", "currentLineHighlight"],
        &["editor", "renderLineHighlight"],
        LINE_HIGHLIGHT,
    ),
    rename(&["fileEditor", "tabWidth"], &["editor", "tabSize"]),
    mapped(
        &["notifications", "soundWhenFocused"],
        &["notifications", "sounds", "when"],
        SOUND_FOCUSED,
    ),
    mapped(
        &["notifications", "agentPermissionPrompt"],
        &["notifications", "delivery", "permissionRequest"],
        PERMISSION_OFF,
    ),
    mapped(
        &["notifications", "agentTurnComplete"],
        &["notifications", "delivery", "taskComplete"],
        TURN_NEVER,
    ),
    mapped(
        &["browser", "interceptTerminalOpenCommandInCmuxBrowser"],
        &["terminal", "linkOpener", "default"],
        OPEN_SYSTEM,
    ),
];

/// The spelling of a value a table looks up: a string, or a bool as `true`/`false`.
fn spelling(value: &Value) -> Option<&str> {
    match value {
        Value::String(text) => Some(text.as_str()),
        Value::Bool(true) => Some("true"),
        Value::Bool(false) => Some("false"),
        _ => None,
    }
}

/// `{query}` (classic) as `%s` (next); a template with neither stays unmapped.
fn search_template(value: &Value) -> Option<Value> {
    let text = crate::text::trim_whitespaces(value.as_str()?);
    if text.is_empty() || !(text.contains("{query}") || text.contains("%s")) {
        return None;
    }
    Some(json!(text.replace("{query}", "%s")))
}

/// The next value for `value` through `map`.
fn transformed(map: Map, value: &Value) -> Option<Value> {
    match map {
        Map::Same => Some(value.clone()),
        Map::Table(table) => {
            let spelled = spelling(value)?;
            let (_, to) = table.iter().find(|(from, _)| *from == spelled)?;
            Some(match to {
                To::Bool(flag) => Value::Bool(*flag),
                To::Text(text) => json!(text),
            })
        }
        Map::SearchTemplate => search_template(value),
    }
}

fn owned(path: &[&str]) -> Vec<String> {
    path.iter().map(|part| (*part).to_owned()).collect()
}

/// Whether `value` is one next's row at `path` accepts.
fn accepted(schema: &Schema, domains: &Domains, path: &[String], value: &Value) -> bool {
    schema.row_at(path).is_some_and(|row| schema::accepts(row, value, domains).is_ok())
}

/// One write of a migration: `value` at `path`, or the key removed (`None`).
pub type PathEdit = (Vec<String>, Option<Value>);

/// The edits that move each classic key in `file` (the cmux-next.json root)
/// to its next key, in one atomic write: a value next's row accepts is
/// written and the classic key dropped; a next key already set wins and the
/// classic key is dropped; a classic value next can't express stays.
pub fn rename_edits(file: &Value) -> Vec<PathEdit> {
    let file = canonical(file.clone());
    let schema = Schema::embedded();
    let domains = Domains::default();
    let mut edits: Vec<PathEdit> = Vec::new();
    for rename in RENAMES {
        let Some(old) = value_at(&file, rename.classic) else { continue };
        if value_at(&file, rename.next).is_none() {
            let next = owned(rename.next);
            let Some(value) = transformed(rename.map, old) else { continue };
            if !accepted(schema, &domains, &next, &value) {
                continue;
            }
            // A custom engine without a template next can use would search with Google: it stays.
            if rename.next == ENGINE
                && value.as_str() == Some("custom")
                && !has_template(&file, &edits)
            {
                continue;
            }
            // Two classic keys for one next key: the first one present wins.
            if !edits.iter().any(|(path, value): &PathEdit| *path == next && value.is_some()) {
                edits.push((next, Some(value)));
            }
        }
        edits.push((owned(rename.classic), None));
    }
    edits
}

const ENGINE: &[&str] = &["browser", "searchEngine"];
const TEMPLATE: &[&str] = &["browser", "customSearchEngine", "search"];

/// Whether next's custom engine has a template once `edits` (made before the
/// engine's, as both tables order them) are written over `file`.
fn has_template(file: &Value, edits: &[PathEdit]) -> bool {
    let written = edits.iter().rev().find(|(path, _)| path.as_slice() == TEMPLATE);
    let template = match written {
        Some((_, value)) => value.as_ref(),
        None => value_at(file, TEMPLATE),
    };
    template
        .and_then(Value::as_str)
        .is_some_and(|text| !crate::text::trim_whitespaces(text).is_empty())
}

// MARK: Preferences

/// The UserDefaults key under which the app records the imported paths.
pub const IMPORTED_KEY: &str = "classicPreferencesImported";

/// Which classic preference a [`Preference`] reads.
#[derive(Debug, Clone, Copy)]
enum Read {
    /// Classic's effective value: a disabled browser opened every link outside.
    OpenLinks,
    /// Classic's Disable cmux Browser switch.
    Enabled,
    /// One-per-line text (or an older release's array) under this key.
    Lines(&'static str),
    /// A switch under this key (`object(forKey:) as? Bool`), through the map.
    Bool(&'static str, Map),
    /// Text under this key, or a bool classic stores for some of its choices,
    /// through the map; empty text is no value.
    Text(&'static str, Map),
    /// A number under this key.
    Number(&'static str),
    /// Classic's search engine; `custom` only with a template next can use.
    SearchEngine,
    /// Classic's custom engine template, when the engine is `custom`.
    SearchTemplate,
    /// Classic's notification sound; `custom` is the sound file it named.
    Sound,
}

impl Read {
    /// The preference keys this reads.
    fn keys(self) -> Vec<&'static str> {
        match self {
            Read::OpenLinks => {
                vec!["browserDisabledOverride", "browserOpenTerminalLinksInCmuxBrowser"]
            }
            Read::Enabled => vec!["browserDisabledOverride"],
            Read::Lines(key) | Read::Bool(key, _) | Read::Text(key, _) | Read::Number(key) => {
                vec![key]
            }
            Read::SearchEngine | Read::SearchTemplate => {
                vec![SEARCH_ENGINE_KEY, SEARCH_TEMPLATE_KEY]
            }
            Read::Sound => vec![SOUND_KEY, SOUND_FILE_KEY],
        }
    }
}

const SEARCH_ENGINE_KEY: &str = "browserSearchEngine";
const SEARCH_TEMPLATE_KEY: &str = "browserCustomSearchEngineURLTemplate";
const SOUND_KEY: &str = "notificationSound";
const SOUND_FILE_KEY: &str = "notificationSoundCustomFilePath";

struct Preference {
    next: &'static [&'static str],
    /// An older next key for the same value: imported under it already, or set in the file, counts.
    legacy: Option<&'static [&'static str]>,
    read: Read,
}

const fn pref(next: &'static [&'static str], read: Read) -> Preference {
    Preference { next, legacy: None, read }
}

/// Classic's Settings window kept these in its preferences (UserDefaults);
/// `cmux.json` had them only when the person wrote them there by hand. Each
/// comes over once, to the next setting with the same effect. Classic
/// settings next has no setting for, or one that differs in effect, are not
/// listed: anonymous telemetry stays off until the person turns it on here;
/// classic's AI workspace naming is not next's naming from tabs; classic's
/// editor command (`code --wait`) is not next's app name; classic's resume
/// after errors is not next's resume after a restart.
const PREFERENCES: &[Preference] = &[
    Preference {
        next: &["browser", "openLinksInCmuxBrowser"],
        legacy: Some(&["browser", "openTerminalLinksInCmuxBrowser"]),
        read: Read::OpenLinks,
    },
    pref(&["browser", "enabled"], Read::Enabled),
    pref(&["browser", "hostsToOpenInEmbeddedBrowser"], Read::Lines("browserHostWhitelist")),
    pref(&["browser", "urlsToAlwaysOpenExternally"], Read::Lines("browserExternalOpenPatterns")),
    // Before the engine, so a custom engine finds its template.
    pref(&["browser", "customSearchEngine", "search"], Read::SearchTemplate),
    pref(&["browser", "searchEngine"], Read::SearchEngine),
    pref(
        &["browser", "omnibar", "remoteSuggestions"],
        Read::Bool("browserSearchSuggestionsEnabled", Map::Same),
    ),
    pref(
        &["browser", "hibernation"],
        Read::Bool("browserHiddenWebViewDiscardEnabled", Map::Table(DISCARD)),
    ),
    // General
    pref(&["appearance", "mode"], Read::Text("appearanceMode", Map::Same)),
    pref(&["app", "language"], Read::Text("appLanguage", Map::Same)),
    pref(
        &["workspaces", "newPlacement"],
        Read::Text("newWorkspacePlacement", Map::Table(PLACEMENT)),
    ),
    pref(&["window", "titlebar"], Read::Text("workspacePresentationMode", Map::Table(MINIMAL))),
    pref(
        &["navigation", "history", "scope"],
        Read::Bool("focusHistoryIncludesPanesAndTabs", Map::Table(HISTORY)),
    ),
    pref(&["layout", "splitSizing"], Read::Bool("equalizeSplitsOnCreate", Map::Table(EQUALIZE))),
    pref(
        &["notifications", "attention", "moveToTop"],
        Read::Text("workspaceAutoReorderOnNotification", Map::Table(REORDER)),
    ),
    pref(&["app", "confirmQuit"], Read::Text("confirmQuit", Map::Table(CONFIRM_QUIT))),
    pref(&["app", "warnBeforeQuitShortcut"], Read::Bool("warnBeforeQuitShortcut", Map::Same)),
    pref(&["app", "warnBeforeClosingTab"], Read::Bool("warnBeforeClosingTabShortcut", Map::Same)),
    pref(
        &["app", "warnBeforeClosingAgentSession"],
        Read::Bool("warnBeforeClosingAgentSession", Map::Same),
    ),
    pref(&["app", "globalHotKey"], Read::Bool("systemWideHotkey.enabled", Map::Same)),
    pref(&["app", "showMenuBarIcon"], Read::Bool("showMenuBarExtra", Map::Same)),
    pref(&["shortcuts", "showModifierHoldHints"], Read::Bool("showModifierHoldHints", Map::Same)),
    // Agents
    pref(
        &["agents", "providers", "claude", "path"],
        Read::Text("claudeCodeCustomClaudePath", Map::Same),
    ),
    pref(&["sessions", "resumeAgents"], Read::Bool("terminal.autoResumeAgentSessions", Map::Same)),
    // Notifications
    pref(&["notifications", "dockBadge"], Read::Bool("notificationDockBadgeEnabled", Map::Same)),
    pref(&["notifications", "sound"], Read::Sound),
    pref(
        &["notifications", "attention", "persist"],
        Read::Bool("notificationPaneRingEnabled", Map::Table(RING)),
    ),
    pref(
        &["notifications", "attention", "flash"],
        Read::Bool("notificationPaneFlashEnabled", Map::Same),
    ),
    pref(
        &["notifications", "attention", "flashOnTyping"],
        Read::Bool("notificationPaneFlashOnTyping", Map::Same),
    ),
    pref(
        &["notifications", "attention", "color"],
        Read::Text("notificationPaneFlashColorHex", Map::Same),
    ),
    pref(
        &["notifications", "desktop"],
        Read::Bool("notificationsSuppressWhenAppFocused", Map::Table(SUPPRESS)),
    ),
    pref(
        &["notifications", "sounds", "when"],
        Read::Bool("notificationSoundWhenFocused", Map::Table(SOUND_FOCUSED)),
    ),
    pref(
        &["notifications", "delivery", "permissionRequest"],
        Read::Bool("notificationAgentPermissionPromptEnabled", Map::Table(PERMISSION_OFF)),
    ),
    pref(
        &["notifications", "delivery", "taskComplete"],
        Read::Text("notificationAgentTurnComplete", Map::Table(TURN_NEVER)),
    ),
    pref(
        &["terminal", "linkOpener", "default"],
        Read::Bool("browserInterceptTerminalOpenCommandInCmuxBrowser", Map::Table(OPEN_SYSTEM)),
    ),
    // Panes and sidebar
    pref(&["layout", "paneBorderColor"], Read::Text("paneBorderColor", Map::Same)),
    pref(&["focusRing", "color"], Read::Text("activePaneBorderColor", Map::Same)),
    pref(&["sidebar", "workspaceRow", "ports"], Read::Bool("sidebarShowPorts", Map::Same)),
    pref(&["sidebar", "workspaceRow", "log"], Read::Bool("sidebarShowLog", Map::Same)),
    pref(&["sidebar", "workspaceRow", "progress"], Read::Bool("sidebarShowProgress", Map::Same)),
    pref(
        &["sidebar", "workspaceRow", "pullRequest"],
        Read::Bool("sidebarShowPullRequest", Map::Same),
    ),
    pref(
        &["sidebar", "workspaceRow", "directory"],
        Read::Bool("sidebarShowBranchDirectory", Map::Same),
    ),
    pref(
        &["sidebar", "workspaceRow", "branch"],
        Read::Bool("sidebarShowBranchDirectory", Map::Same),
    ),
    pref(
        &["sidebar", "workspaceRow", "working"],
        Read::Bool("sidebarShowAgentActivity", Map::Same),
    ),
    pref(
        &["sidebar", "workspaceRow", "notification"],
        Read::Bool("sidebarShowNotificationMessage", Map::Same),
    ),
    pref(
        &["workspaceColors", "indicatorStyle"],
        Read::Text("sidebarActiveTabIndicatorStyle", Map::Table(INDICATOR)),
    ),
    // Terminal, Markdown and the file editor
    pref(
        &["terminal", "predictiveLocalEcho"],
        Read::Bool("terminal.beta.predictedEcho.enabled", Map::Same),
    ),
    pref(&["markdown", "font", "size"], Read::Number("markdown.fontSize")),
    pref(&["editor", "wordWrap"], Read::Bool("fileEditor.wordWrap", Map::Table(ON_OFF))),
    pref(&["editor", "lineNumbers"], Read::Bool("fileEditor.lineNumbers", Map::Table(ON_OFF))),
    pref(&["editor", "guides", "indentation"], Read::Bool("fileEditor.indentGuides", Map::Same)),
    pref(
        &["editor", "renderLineHighlight"],
        Read::Bool("fileEditor.currentLineHighlight", Map::Table(LINE_HIGHLIGHT)),
    ),
    pref(&["editor", "tabSize"], Read::Number("fileEditor.tabWidth")),
];

/// Every classic preference key a domain may hold, as the app reads them.
pub fn preference_keys() -> Vec<&'static str> {
    let mut keys: Vec<&'static str> = Vec::new();
    for preference in PREFERENCES {
        for key in preference.read.keys() {
            if !keys.contains(&key) {
                keys.push(key);
            }
        }
    }
    keys
}

impl Preference {
    fn was_imported(&self, done: &BTreeSet<String>) -> bool {
        done.contains(&self.next.join("."))
            || self.legacy.is_some_and(|legacy| done.contains(&legacy.join(".")))
    }
}

/// Swift `object(forKey:) as? Bool`: a bool, or an NSNumber of 0 or 1.
fn object_bool(value: Option<&Value>) -> Option<bool> {
    match value? {
        Value::Bool(flag) => Some(*flag),
        Value::Number(number) => {
            let x = number.as_f64()?;
            if x == 0.0 {
                Some(false)
            } else if x == 1.0 {
                Some(true)
            } else {
                None
            }
        }
        _ => None,
    }
}

/// `UserDefaults.bool(forKey:)`: a bool, a nonzero number, or a string
/// NSString's `boolValue` reads as true (`Y`, `y`, `T`, `t` or a digit 1-9
/// after spaces, a sign and leading zeros).
fn defaults_bool(value: Option<&Value>) -> bool {
    match value {
        Some(Value::Bool(flag)) => *flag,
        Some(Value::Number(number)) => number.as_f64().is_some_and(|x| x != 0.0),
        Some(Value::String(text)) => {
            let rest = text.trim_start_matches(|c: char| c.is_whitespace());
            let rest = rest.strip_prefix(['+', '-']).unwrap_or(rest);
            let rest = rest.trim_start_matches('0');
            rest.chars().next().is_some_and(|c| matches!(c, 'Y' | 'y' | 'T' | 't' | '1'..='9'))
        }
        _ => false,
    }
}

/// Swift `LinkRouting.lines`: a string or an array of strings, split into
/// lines, trimmed, with empty and `#` lines dropped; `None` for anything else.
pub fn lines(value: &Value) -> Option<Vec<String>> {
    let texts: Vec<&str> = match value {
        Value::String(text) => vec![text.as_str()],
        Value::Array(items) => items.iter().map(Value::as_str).collect::<Option<_>>()?,
        _ => return None,
    };
    let newline =
        |c: char| matches!(c, '\n' | '\u{B}' | '\u{C}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}');
    Some(
        texts
            .into_iter()
            .flat_map(|text| text.split(newline))
            .map(crate::text::trim_whitespaces)
            .filter(|line| !line.is_empty() && !line.starts_with('#'))
            .map(str::to_owned)
            .collect(),
    )
}

/// The value `read` takes from one preference domain (its members by key).
fn read_source(read: Read, source: &Value) -> Option<Value> {
    let get = |key: &str| source.get(key);
    match read {
        Read::OpenLinks => {
            if defaults_bool(get("browserDisabledOverride")) {
                return Some(Value::Bool(false));
            }
            object_bool(get("browserOpenTerminalLinksInCmuxBrowser")).map(Value::Bool)
        }
        Read::Enabled => {
            object_bool(get("browserDisabledOverride")).map(|disabled| Value::Bool(!disabled))
        }
        Read::Lines(key) => {
            let raw = get(key)?;
            let raw = match raw {
                Value::String(_) => raw.clone(),
                Value::Array(items) if items.iter().all(Value::is_string) => raw.clone(),
                _ => return None,
            };
            lines(&raw).map(|lines| json!(lines))
        }
        Read::Bool(key, map) => transformed(map, &Value::Bool(object_bool(get(key))?)),
        Read::Text(key, map) => match get(key)? {
            Value::String(text) => {
                let text = crate::text::trim_whitespaces(text);
                if text.is_empty() {
                    return None;
                }
                transformed(map, &json!(text))
            }
            // A choice classic stores as a bool for its older values (reorder: off/notifications).
            Value::Bool(flag) => transformed(map, &Value::Bool(*flag)),
            _ => None,
        },
        Read::Number(key) => get(key).filter(|value| value.is_number()).cloned(),
        Read::SearchTemplate => {
            if get(SEARCH_ENGINE_KEY)?.as_str()? != "custom" {
                return None;
            }
            search_template(get(SEARCH_TEMPLATE_KEY)?)
        }
        Read::SearchEngine => get(SEARCH_ENGINE_KEY).filter(|value| value.is_string()).cloned(),
        Read::Sound => match get(SOUND_KEY)?.as_str()? {
            // Classic's custom sound is `custom_file` (`custom` in older builds) and its file.
            "custom_file" | "custom" => {
                let path = crate::text::trim_whitespaces(get(SOUND_FILE_KEY)?.as_str()?);
                (!path.is_empty()).then(|| json!(path))
            }
            sound => Some(json!(sound)),
        },
    }
}

/// Whether any preference is not imported yet (`done` is the recorded paths).
pub fn preferences_pending(done: &BTreeSet<String>) -> bool {
    PREFERENCES.iter().any(|preference| !preference.was_imported(done))
}

/// What [`preference_edits`] decided.
#[derive(Debug, Clone, PartialEq)]
pub struct PreferenceImport {
    /// The values to set where the file has none yet, in order.
    pub edits: Vec<(Vec<String>, Value)>,
    /// The paths recorded as imported, sorted (what the app stores under [`IMPORTED_KEY`]).
    pub done: Vec<String>,
}

/// Each classic preference's value from the first of `sources` (preference
/// domains, this channel's first) that holds one, once per key: `done` holds
/// the paths already imported. A value `file` already has wins, and a value
/// equal to next's default isn't written.
pub fn preference_edits(
    done: &BTreeSet<String>,
    file: &Value,
    sources: &[Value],
) -> PreferenceImport {
    let file = canonical(file.clone());
    let sources: Vec<Value> = sources.iter().cloned().map(canonical).collect();
    let schema = Schema::embedded();
    let domains = Domains::default();
    let mut done = done.clone();
    let mut edits = Vec::new();
    for preference in PREFERENCES {
        if preference.was_imported(&done) {
            continue;
        }
        done.insert(preference.next.join("."));
        if preference.legacy.is_some_and(|legacy| value_at(&file, legacy).is_some()) {
            continue;
        }
        let Some(value) = sources.iter().find_map(|source| read_source(preference.read, source))
        else {
            continue;
        };
        if value_at(&file, preference.next).is_some() {
            continue;
        }
        let next = owned(preference.next);
        let Some(row) = schema.row_at(&next) else { continue };
        if schema::accepts(row, &value, &domains).is_err() || row.default.as_ref() == Some(&value) {
            continue;
        }
        if preference.next == ENGINE && value.as_str() == Some("custom") {
            let written: Vec<PathEdit> = edits
                .iter()
                .map(|(path, value): &(Vec<String>, Value)| (path.clone(), Some(value.clone())))
                .collect();
            if !has_template(&file, &written) {
                continue;
            }
        }
        edits.push((next, value));
    }
    PreferenceImport { edits, done: done.into_iter().collect() }
}

#[cfg(test)]
#[path = "classic_tests.rs"]
mod tests;
