//! Which Claude Code sessions were still live in classic when it quit, from
//! classic's own hook store, for the saves that record them as stopped.
//!
//! Classic 0.65.2.2's Claude wrapper records `CMUX_CLAUDE_PID=$$` and then
//! execs the `claude` on `PATH`. When that `claude` is itself a launcher
//! that starts the real Claude as a child (a router or proxy wrapper), the
//! recorded pid names the launcher, classic's process check sees another
//! executable, and the quit save writes `wasAgentRunning: false` (and
//! `autoResume: false` on the binding) for a Claude that was running. The
//! importer would then type `claude --resume <id>` without Return.
//!
//! The hook store (`~/.cmuxterm/claude-hook-sessions.json`) tells the two
//! apart. Claude's `SessionEnd` hook consumes the session's record and drops
//! every `activeSessionsBySurface` slot naming it (classic `CLI/cmux.swift`
//! `consume` and `clearActiveSessionIfMatching`), and also clears the
//! panel's resume binding. A session that is still a surface's active
//! session, whose record names that surface and has had a prompt turn
//! (`isRestorable`), was never ended. A quit that let `SessionEnd` through
//! consumes it the same way, so a doubt always leaves the command waiting.
//!
//! Consent is classic's own setting, `terminal.autoResumeAgentSessions` in
//! its defaults (on when unset), which classic also writes from `cmux.json`.
//! An unreadable defaults file is no consent; a missing or unreadable hook
//! store is no evidence. Either leaves the save as it was decoded.

use std::collections::HashMap;
use std::path::Path;

use serde_json::{Map, Value};

use crate::limits;

/// The hook store's path under classic's home.
pub const HOOK_STORE: &str = ".cmuxterm/claude-hook-sessions.json";
/// The largest hook store read; classic itself compacts one past this size.
pub const MAX_HOOK_STORE_BYTES: usize = 8 * 1024 * 1024;
/// The largest defaults file read.
pub const MAX_DEFAULTS_BYTES: usize = 4 * 1024 * 1024;
/// Classic's defaults key for "Resume agent sessions automatically".
pub const AUTO_RESUME_KEY: &str = "terminal.autoResumeAgentSessions";
/// Classic drops hook records and active slots older than this on load.
const MAX_AGE_SECONDS: f64 = 7.0 * 24.0 * 60.0 * 60.0;

/// One surface's live Claude session.
#[derive(Debug, Clone, PartialEq)]
struct Live {
    session: String,
    /// The older of the active slot's and the record's update times.
    updated_at: f64,
}

/// The Claude sessions classic's hook store holds live, by surface, and
/// whether classic's auto-resume setting allows starting them. The default
/// holds nothing: nothing is overridden.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ClaudeLiveness {
    consent: bool,
    by_surface: HashMap<String, Live>,
}

impl ClaudeLiveness {
    /// The evidence under classic's `home` for a save of `bundle_id`. Never
    /// fails: what cannot be read is no evidence.
    pub fn load(home: &Path, bundle_id: &str) -> Self {
        let store =
            limits::read_capped(&home.join(HOOK_STORE), MAX_HOOK_STORE_BYTES).ok().flatten();
        let Some(store) = store else { return Self::default() };
        let consent = auto_resume_consent(&defaults_path(home, bundle_id));
        Self::from_parts(Some(&store), consent)
    }

    /// The evidence of a hook store's bytes and classic's consent.
    pub fn from_parts(hook_store: Option<&[u8]>, consent: bool) -> Self {
        let Some(root) = hook_store
            .and_then(|bytes| serde_json::from_slice::<Value>(bytes).ok())
            .and_then(|root| match root {
                Value::Object(object) => Some(object),
                _ => None,
            })
        else {
            return Self::default();
        };
        Self { consent, by_surface: live_sessions(&root) }
    }

    /// The same evidence as of a save created at `created_at` (seconds since
    /// 1970): what classic's own load would already have dropped as stale is
    /// left out.
    pub fn as_of(&self, created_at: Option<f64>) -> Self {
        let Some(created_at) = created_at else { return self.clone() };
        let cutoff = created_at - MAX_AGE_SECONDS;
        Self {
            consent: self.consent,
            by_surface: self
                .by_surface
                .iter()
                .filter(|(_, live)| live.updated_at >= cutoff)
                .map(|(surface, live)| (surface.clone(), live.clone()))
                .collect(),
        }
    }

    /// Whether the Claude session `session` on panel `surface` was live in
    /// classic at quit and classic's setting lets it start again.
    pub fn admits(&self, surface: &str, session: &str) -> bool {
        let session = session.trim();
        self.consent
            && !session.is_empty()
            && self
                .by_surface
                .get(&surface_key(surface))
                .is_some_and(|live| live.session == session)
    }
}

/// Surface ids are UUIDs; classic writes them upper case.
fn surface_key(surface: &str) -> String {
    surface.trim().to_ascii_uppercase()
}

fn trimmed<'a>(object: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    object.get(key)?.as_str().map(str::trim).filter(|text| !text.is_empty())
}

/// Each surface whose active slot names a session that is still recorded on
/// that surface, has had a prompt turn and whose last hook was not its end.
fn live_sessions(root: &Map<String, Value>) -> HashMap<String, Live> {
    let (Some(active), Some(sessions)) = (
        root.get("activeSessionsBySurface").and_then(Value::as_object),
        root.get("sessions").and_then(Value::as_object),
    ) else {
        return HashMap::new();
    };
    active
        .iter()
        .filter_map(|(surface, slot)| {
            let slot = slot.as_object()?;
            let session = trimmed(slot, "sessionId")?;
            let record = sessions.get(session)?.as_object()?;
            let surface = surface_key(surface);
            let ended = trimmed(record, "hookEventName")
                .is_none_or(|event| event.eq_ignore_ascii_case("SessionEnd"));
            let same = trimmed(record, "sessionId").is_none_or(|id| id == session)
                && trimmed(record, "surfaceId").is_some_and(|id| surface_key(id) == surface);
            if ended || !same || record.get("isRestorable").and_then(Value::as_bool) != Some(true) {
                return None;
            }
            let slot_at = slot.get("updatedAt").and_then(Value::as_f64)?;
            let record_at = record.get("updatedAt").and_then(Value::as_f64)?;
            Some((
                surface,
                Live { session: session.to_string(), updated_at: slot_at.min(record_at) },
            ))
        })
        .collect()
}

/// Classic's defaults file for `bundle_id`.
pub fn defaults_path(home: &Path, bundle_id: &str) -> std::path::PathBuf {
    home.join("Library/Preferences").join(format!("{bundle_id}.plist"))
}

/// Classic's `AgentSessionAutoResumeSettings.isEnabled`: on when the
/// defaults file or the key is absent, else the key's `boolForKey:` value.
/// A file that is there but cannot be read is no consent.
pub fn auto_resume_consent(defaults: &Path) -> bool {
    let bytes = match limits::read_capped(defaults, MAX_DEFAULTS_BYTES) {
        Ok(None) => return true,
        Ok(Some(bytes)) => bytes,
        Err(_) => return false,
    };
    let Ok(plist::Value::Dictionary(dictionary)) =
        plist::Value::from_reader(std::io::Cursor::new(bytes))
    else {
        return false;
    };
    dictionary.get(AUTO_RESUME_KEY).is_none_or(bool_for_key)
}

/// `-[NSUserDefaults boolForKey:]` of a stored value.
fn bool_for_key(value: &plist::Value) -> bool {
    match value {
        plist::Value::Boolean(flag) => *flag,
        plist::Value::Integer(integer) => {
            integer.as_signed().is_some_and(|n| n != 0)
                || integer.as_unsigned().is_some_and(|n| n != 0)
        }
        plist::Value::Real(real) => *real != 0.0,
        // NSString.boolValue: "Y", "y", "T", "t" or a non-zero digit after spaces and a sign.
        plist::Value::String(text) => {
            let text = text.trim_start().trim_start_matches(['+', '-']).trim_start_matches('0');
            text.chars()
                .next()
                .is_some_and(|first| matches!(first, 'Y' | 'y' | 'T' | 't' | '1'..='9'))
        }
        _ => false,
    }
}

#[cfg(test)]
#[path = "live_tests.rs"]
mod tests;
