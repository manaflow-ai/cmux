//! Part of `new_request.rs`. The person's New Tab picks (`_acpmux/new_chat_picks_set`) read as
//! the app's New Tab reads its own copy (webviews `lastPick.ts`), so a chat opened for the person
//! from the CLI or by an agent (`cmux agents chat new`, `openedForPerson`) starts on the agent and
//! model their New Tab would (user 2026-12-08: Chief's chats started on the Gemini CLI's "Auto"
//! model in its "YOLO" mode while the composer showed Antigravity, Gemini 4 Neon and Full access).
//! What it names still goes through the usual start chain: a model the harness refuses is
//! skipped (`start_defaults.rs`), and the start mode follows the person's level for that agent
//! (`start_mode.rs`).

use crate::config::{Config, HarnessKind, SessionDefaults};
use crate::hub::person::PersonGate;
use serde_json::Value;
use std::borrow::Cow;
use std::path::Path;

/// The model id a pick of the harness's own default carries (webviews `DEFAULT_PICK_MODEL`).
const DEFAULT_PICK_MODEL: &str = "default";

/// What a new chat takes from the person's New Tab picks: nothing unless it was opened for the
/// person (not a preset's, adopted or remote chat), in `folder`.
pub(in crate::hub) struct PersonStart {
    on: bool,
    folder: Option<String>,
}

impl PersonStart {
    pub(in crate::hub) fn new(on: bool, cwd: Option<&Path>) -> Self {
        Self { on, folder: cwd.and_then(Path::to_str).map(str::to_owned) }
    }

    /// `harness` when the start names one, else the agent the person picked here while it
    /// starts chats on this machine (as the New Tab's `newTabStart`); else none, so the daemon's
    /// default harness serves as before.
    pub(in crate::hub) fn head(
        &self,
        gate: &PersonGate,
        cfg: &Config,
        harness: Option<String>,
    ) -> Option<String> {
        if harness.is_some() || !self.on {
            return harness;
        }
        gate.picked_harness(self.folder.as_deref()).filter(|h| starts_chats(cfg, h))
    }

    /// `defaults` with the model last picked on `agent` standing in for a saved model it lacks
    /// (the New Tab's `defaultModel`: a Settings row or saved default still wins). `open`: the
    /// start leaves its model to acpmux (no request, preset or profile pins one).
    pub(in crate::hub) fn saved<'a>(
        &self,
        gate: &PersonGate,
        agent: &str,
        defaults: &'a SessionDefaults,
        open: bool,
    ) -> Cow<'a, SessionDefaults> {
        let picked = (self.on && open && defaults.model.is_none())
            .then(|| gate.picked_model(agent, self.folder.as_deref()))
            .flatten();
        match picked {
            Some(model) => Cow::Owned(SessionDefaults { model: Some(model), ..defaults.clone() }),
            None => Cow::Borrowed(defaults),
        }
    }
}

/// Whether a new chat may start on `head` (a family or profile name): it resolves to a harness
/// here that is not unavailable and runs over ACP (not a terminal harness).
fn starts_chats(cfg: &Config, head: &str) -> bool {
    cfg.resolve_harness(head).is_ok_and(|name| {
        !cfg.unavailable.contains_key(&name)
            && cfg.harnesses.get(&name).is_some_and(|p| p.kind != HarnessKind::Terminal)
    })
}

impl PersonGate {
    /// The harness the person's New Tab starts on in `folder`: that folder's last pick, else the
    /// last pick anywhere (`lastPick.ts` `lastPick`). None before the app set its picks.
    pub fn picked_harness(&self, folder: Option<&str>) -> Option<String> {
        let picks = self.new_chat_picks()?;
        let pick = folder_pick(&picks, folder).or_else(|| picks.get("global"))?;
        text(pick, "harness").map(str::to_owned)
    }

    /// The model the person last picked on `harness`: `folder`'s pick while it is on that
    /// harness, else the last pick anywhere while it is, else the model last picked on that
    /// harness (`lastPick.ts` `lastModel`). A pick of the harness's own default names none.
    pub fn picked_model(&self, harness: &str, folder: Option<&str>) -> Option<String> {
        let picks = self.new_chat_picks()?;
        let on = |pick: &&Value| text(pick, "harness") == Some(harness);
        let model = folder_pick(&picks, folder)
            .filter(on)
            .or_else(|| picks.get("global").filter(on))
            // Oldest first: the last row for a harness is its latest pick.
            .or_else(|| picks.get("harnesses")?.as_array()?.iter().rev().find(on))
            .and_then(|p| text(p, "model"))?;
        (!model.eq_ignore_ascii_case(DEFAULT_PICK_MODEL)).then(|| model.to_owned())
    }
}

fn folder_pick<'a>(picks: &'a Value, folder: Option<&str>) -> Option<&'a Value> {
    let folder = folder?;
    picks.get("folders")?.as_array()?.iter().rev().find(|p| text(p, "folder") == Some(folder))
}

fn text<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str).filter(|s| !s.is_empty())
}
