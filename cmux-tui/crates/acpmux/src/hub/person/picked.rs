//! The person's New Tab picks (`_acpmux/new_chat_picks_set`) read as the app's New Tab reads its
//! own copy (webviews `lastPick.ts`), so a chat opened for the person from the CLI or by an agent
//! (`cmux agents chat new`, `openedForPerson`) starts on the agent and model their New Tab would
//! (user 2026-12-08: Chief's chats started on "Auto" and "YOLO" while the composer showed
//! Gemini 4 Neon and Full access).

use super::PersonGate;
use serde_json::Value;

/// The model id a pick of the harness's own default carries (webviews `DEFAULT_PICK_MODEL`).
const DEFAULT_PICK_MODEL: &str = "default";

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
        let on = |pick: &Value| text(pick, "harness") == Some(harness);
        let model = folder_pick(&picks, folder)
            .filter(|p| on(p))
            .or_else(|| picks.get("global").filter(|p| on(p)))
            .or_else(|| {
                // Oldest first: the last row for a harness is its latest pick.
                picks.get("harnesses")?.as_array()?.iter().rev().find(|p| on(p))
            })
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
