//! What a selector word names: `current`, a public id or its unique prefix, or a name.

use super::{ResourceError, is_reserved_selector_token};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Selector {
    Current,
    Id(String),
    Name(String),
}

impl Selector {
    /// Parses one selector word. `current` is the session's focused object
    /// (the daemon has no caller; the CLI puts the caller's ids in place of
    /// `current` itself). A full public id and a unique id prefix of at
    /// least [`MIN_ID_PREFIX_DIGITS`] hex digits (`pane_3f0a`, which was
    /// never a name) are ids: the resolver expands a
    /// prefix to the full id ([`id_prefix_parts`]). `focused`, a bare id
    /// (the 32 hex digits without the prefix, [`is_bare_id`]) and a
    /// terminal's host id stay names, as they were: the resolver takes them
    /// as `current` or as ids only when no object has that name, so a
    /// request that selected a named object still selects it. `name:`
    /// forces a name.
    pub fn parse(value: &str) -> Result<Self, ResourceError> {
        if let Some(name) = value.strip_prefix("name:") {
            return Ok(Self::Name(name.to_string()));
        }
        if value == "current" {
            return Ok(Self::Current);
        }
        if is_registered_public_id(value) || id_prefix_parts(value).is_some() {
            return Ok(Self::Id(value.to_string()));
        }
        if let Some(reason) = mistyped_id_reason(value) {
            return Err(ResourceError::validation_invalid(None, reason));
        }
        if value.contains('_') || is_reserved_selector_token(value) {
            return Err(ResourceError::validation_invalid(
                None,
                format!(
                    "{value} is not an id, and a name with _ or a command word needs the \
                     name: prefix: pass name:{value}"
                ),
            ));
        }
        Ok(Self::Name(value.to_string()))
    }
}

/// Every public id prefix, with the CLI scope that lists such ids (if any).
const PUBLIC_ID_PREFIXES: &[(&str, Option<&str>)] = &[
    ("machine", Some("machine")),
    ("session", Some("session")),
    ("ws", Some("workspace")),
    ("screen", Some("screen")),
    ("pane", Some("pane")),
    ("tab", Some("tab")),
    ("term", Some("terminal")),
    ("browser", Some("browser")),
    ("client", None),
    ("split", None),
    ("stream", None),
    ("notification", Some("notification")),
    ("agent", Some("agent")),
    ("projection", None),
    ("pairing", None),
    ("sidebar_view", None),
    ("sidebar_plugin", None),
];

/// The longest id payload: 32 lowercase hex digits.
const ID_PAYLOAD_LEN: usize = 32;

/// The fewest hex digits of an id prefix (`pane_3f0a`), as acpmux's chat
/// ids: a shorter prefix could select another object once its own closes.
pub const MIN_ID_PREFIX_DIGITS: usize = 4;

/// The id prefixes whose ids the resolver expands from a unique prefix:
/// the topology and content kinds. A session, machine, notification or
/// agent id with digits missing stays a mistyped id.
pub const EXPANDED_ID_PREFIXES: &[&str] = &["ws", "screen", "pane", "tab", "term", "browser"];

fn is_lower_hex(payload: &str) -> bool {
    payload.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// `(prefix, payload)` of a unique-prefix selector: one of
/// [`EXPANDED_ID_PREFIXES`] and [`MIN_ID_PREFIX_DIGITS`] to 31 lowercase
/// hex digits (`pane_3f0a`). `None` for a full id, a shorter or longer
/// payload, another prefix, or other characters.
pub fn id_prefix_parts(value: &str) -> Option<(&str, &str)> {
    let (prefix, payload) = value.rsplit_once('_')?;
    (EXPANDED_ID_PREFIXES.contains(&prefix)
        && (MIN_ID_PREFIX_DIGITS..ID_PAYLOAD_LEN).contains(&payload.len())
        && is_lower_hex(payload))
    .then_some((prefix, payload))
}

/// Whether `value` is a bare id: 32 lowercase hex digits with no prefix.
/// It names the object whose public id has that payload (`pane_<value>`)
/// or, for a terminal, the terminal whose host id it is (the raw protocol's
/// `terminal_id`).
pub fn is_bare_id(value: &str) -> bool {
    value.len() == ID_PAYLOAD_LEN && is_lower_hex(value)
}

/// The message for a unique-prefix selector that no id starts with. A
/// mistyped id (one digit dropped) reads as a prefix, so the message names
/// the id shape and where such ids come from, as the old refusal did.
pub fn unmatched_id_prefix_message(kind: &str, value: &str) -> String {
    let (prefix, payload) = value.rsplit_once('_').unwrap_or((kind, value));
    let source = PUBLIC_ID_PREFIXES
        .iter()
        .find(|(known, _)| *known == prefix)
        .and_then(|(_, scope)| *scope)
        .map(|scope| format!("; copy one from `cmux {scope} list --json`"))
        .unwrap_or_default();
    format!(
        "no {kind} id starts with {value}: an id is {prefix}_ and 32 hex digits, and this \
         one has {}{source}, or pass name:{value} for a name",
        payload.len()
    )
}

fn is_registered_public_id(value: &str) -> bool {
    let Some((prefix, payload)) = value.rsplit_once('_') else {
        return false;
    };
    PUBLIC_ID_PREFIXES.iter().any(|(known, _)| *known == prefix)
        && payload.len() == 32
        && payload.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// Why `value`, which starts with a public id prefix (`term_`, `ws_`, ...),
/// is not an id (wrong length, uppercase or other characters), with where
/// real ids come from; `None` for a value without such a prefix. An agent
/// that copies an id wrong gets this instead of the name rules.
fn mistyped_id_reason(value: &str) -> Option<String> {
    let (prefix, payload) = value.rsplit_once('_')?;
    let (_, scope) = PUBLIC_ID_PREFIXES.iter().find(|(known, _)| *known == prefix)?;
    let hex = payload.bytes().all(|byte| byte.is_ascii_hexdigit());
    let short_prefix = EXPANDED_ID_PREFIXES.contains(&prefix)
        && is_lower_hex(payload)
        && (1..MIN_ID_PREFIX_DIGITS).contains(&payload.len());
    let shape = if short_prefix {
        format!(
            "an id prefix needs at least {MIN_ID_PREFIX_DIGITS} hex digits of the id, and this \
             one has {}",
            payload.len()
        )
    } else if !hex || payload.is_empty() {
        format!("an id is {prefix}_ and 32 hex digits (0-9 and a-f, lowercase)")
    } else if payload.len() == 32 {
        format!("ids are lowercase: {prefix}_ and 32 hex digits in lowercase")
    } else {
        format!("an id is {prefix}_ and 32 hex digits, and this one has {}", payload.len())
    };
    let source = match scope {
        Some(scope) => format!("copy one from `cmux {scope} list --json`, or "),
        None => String::new(),
    };
    Some(format!("{value} is not an id: {shape}; {source}pass name:{value} for a name"))
}
