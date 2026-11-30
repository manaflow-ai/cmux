//! Where the Keyboard Shortcuts page's `cmux.keybindings.set` and `remove` write a change: the
//! route decisions of the app's `KeybindingPageWrites` (`toConfig`, `movesFamily`,
//! `movesUnsetFamily`, `alternateIndex`). The app reads the facts (the action's descriptor, the
//! table entry the page names, its cmux.json keys) and applies the answer: cmux.json through the
//! settings writer, keybindings.json through the home daemon. Was Swift in
//! `KeybindingPageWrites.swift`.

use serde::{Deserialize, Serialize};

/// Where a table entry comes from (`KeyBinding.Source`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Source {
    /// `KeyBinding.Source.name`'s spelling.
    #[serde(rename = "ghostty-fallback")]
    GhosttyFallback,
    Default,
    App,
    Ghostty,
    User,
}

/// The table entry the page names (`replaces`, or the row a removal names).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Target {
    pub source: Source,
    /// The entry is keybindings.json's (`KeybindingsFileService.isFromFile`; a user entry only).
    #[serde(default)]
    pub from_file: bool,
    /// A numbered family's digit (the action's first argument).
    #[serde(default)]
    pub argument: Option<String>,
    /// Its `when` text.
    #[serde(default)]
    pub when: Option<String>,
    /// Its keys, one opaque token per stroke (equal tokens: equal strokes).
    #[serde(default)]
    pub keys: Vec<String>,
}

/// What `set` or `remove` was sent, and what the app knows of the action.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Facts {
    #[serde(default)]
    pub target: Option<Target>,
    /// The keys sent (`key`), one token per stroke; empty when they do not parse.
    #[serde(default)]
    pub keys: Vec<String>,
    /// The first stroke's key (`Shortcut.key`), without modifiers.
    #[serde(default)]
    pub first_key: Option<String>,
    /// The `when` text sent.
    #[serde(default)]
    pub when: Option<String>,
    /// No `args` were sent, or an empty object.
    #[serde(default = "yes")]
    pub args_empty: bool,
    /// The action's own context (`WhenClause.requiring(descriptor.requires)`), as text.
    #[serde(default)]
    pub requiring: Option<String>,
    /// The action is a numbered family (`shortcutFamily == .digits`).
    #[serde(default)]
    pub digits_family: bool,
    /// The page's Remove unset the action (`shortcutOverrides[id] == .some(nil)`).
    #[serde(default)]
    pub unset: bool,
    /// The action's cmux.json keys (`configuredShortcuts`), each one token per stroke.
    #[serde(default)]
    pub configured: Option<Vec<Vec<String>>>,
}

fn yes() -> bool {
    true
}

/// The routes, all from one set of facts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    /// `set` writes the keys to cmux.json (one key or a two-key chord in the action's own `when`).
    pub to_config: bool,
    /// An unset numbered family recorded in its own place: `set` moves all nine keys.
    pub moves_unset_family: bool,
    /// `set` moves the numbered family to the key's modifiers.
    pub moves_family: bool,
    /// Where the target is among the action's several cmux.json keys (`{"any": [...]}`).
    pub alternate_index: Option<usize>,
}

/// The entry is keybindings.json's (cmux.json overrides are user entries too).
fn is_from_file(target: Option<&Target>) -> bool {
    target.is_some_and(|target| target.source == Source::User && target.from_file)
}

/// An unset numbered family recorded in its own place (no arguments, its own `when`).
pub fn moves_unset_family(facts: &Facts) -> bool {
    facts.unset && facts.args_empty && facts.when == facts.requiring
}

/// An unset family on a digit key, or one of its digits recorded on other modifiers in its own place.
pub fn moves_family(facts: &Facts) -> bool {
    let key = facts.first_key.as_deref().unwrap_or("");
    let Some(target) = facts.target.as_ref() else {
        return moves_unset_family(facts)
            && key.len() == 1
            && matches!(key.as_bytes()[0], b'1'..=b'9');
    };
    target.argument.as_deref() == Some(key)
        && target.source != Source::App
        && !is_from_file(Some(target))
        && facts.when == target.when
}

/// One key or a two-key chord in the action's own `when`, not an app's or keybindings.json's entry.
pub fn to_config(facts: &Facts) -> bool {
    let target = facts.target.as_ref();
    // `target?.when?.text ?? requiring?.text`: a target without a `when` reads the action's own.
    let scope = target.and_then(|target| target.when.as_ref()).or(facts.requiring.as_ref());
    facts.when.as_ref() == scope
        && target.is_none_or(|target| target.source != Source::App)
        && !is_from_file(target)
        && facts.keys.len() <= 2
        && !facts.digits_family
}

/// Where the target is in the action's cmux.json keys, when those are several; else none.
pub fn alternate_index(facts: &Facts) -> Option<usize> {
    let configured = facts.configured.as_ref()?;
    let target = facts.target.as_ref()?;
    if configured.len() <= 1
        || target.argument.is_some()
        || !matches!(target.source, Source::User | Source::Default)
        || is_from_file(Some(target))
    {
        return None;
    }
    configured.iter().position(|keys| *keys == target.keys)
}

/// Every route at once.
pub fn plan(facts: &Facts) -> Plan {
    Plan {
        to_config: to_config(facts),
        moves_unset_family: moves_unset_family(facts),
        moves_family: moves_family(facts),
        alternate_index: alternate_index(facts),
    }
}

#[cfg(test)]
#[path = "keybind_page_tests.rs"]
mod tests;
