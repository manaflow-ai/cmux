//! Where a send's copy goes on the machine: `cmux link start-chat place` decides it before the
//! copy runs, and the copy ([`StartCopy::run`]) goes there.

use std::path::{Path, PathBuf};

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::ledger::{Ledger, Send};
use super::{Flags, Keys, StartCopy, join, refused, remote_name, too_broad};

/// `place`: `copy`'s arguments, no machine socket needed.
pub(super) fn run(flags: &Flags, ledger: &Path) -> Option<Value> {
    let mut pairs = flags.0.clone();
    if flags.one("--socket").is_none() {
        pairs.push(("--socket".to_owned(), String::new()));
    }
    StartCopy::of(&Flags(pairs)).map(|copy| copy.place(ledger))
}

impl StartCopy {
    /// A new folder for one copy of the send, under its [`Keys::place`].
    pub(super) fn fresh_place(&self) -> String {
        // The first 8 hex digits of a random id (all ASCII, so 8 chars are 8 bytes).
        let id: String = uuid::Uuid::new_v4().simple().to_string().chars().take(8).collect();
        format!("{}/{}", Keys::of(&self.key).place, id)
    }

    /// The copied folder and the chat's folder in it, in `place` under `work_root`.
    pub(super) fn remote(&self, work_root: &str, place: &str) -> (String, String) {
        let folder = join(&join(work_root, place), &remote_name(&self.local));
        let chat =
            if self.subpath.is_empty() { folder.clone() } else { join(&folder, &self.subpath) };
        (folder, chat)
    }

    /// `place`: the folder the send's copy to the machine goes in and the chat's folder in it,
    /// decided and kept before the copy runs, so the App can open the chat's tab and start its
    /// agent there beside the copy. The `copy` after it (same key, account and machine) pushes
    /// into this folder ([`StartCopy::run`] resumes a kept folder no live copy holds), under the
    /// first work root. Its answer stays the word on where the copy went: another folder when a
    /// live copy held this one, or the next work root when the machine refused the first.
    /// `finished`: a copy under the key already finished there (its folder; `copy` copies
    /// nothing again).
    pub(super) fn place(&self, ledger: &Path) -> Value {
        if too_broad(&self.local, std::env::var_os("HOME").map(PathBuf::from).as_deref()) {
            return refused(
                "folder_too_broad",
                format!(
                    "{} is too broad to copy to a Cloud machine; pick a project folder",
                    self.local
                ),
            );
        }
        let Some(root) = self.work_roots.first() else {
            return refused("sync_failed", "no work root to copy to");
        };
        let send = Send::new(&self.key, &self.account);
        let decided = Ledger::update(ledger, |pins| {
            if let Some(chat) = pins.copied_chat(&send, &self.machine) {
                let mut done = self.cached_copy(pins, &send, &chat);
                done.set("finished", json!(true));
                return Ok(done);
            }
            Err(pins.copy_place(&send, &self.machine).unwrap_or_else(|| {
                let place = self.fresh_place();
                pins.start_copy(&send, &self.machine, &place);
                place
            }))
        });
        match decided {
            Ok(Ok(done)) => done,
            Ok(Err(place)) => {
                let (folder, chat) = self.remote(root, &place);
                json!({"ok": true, "chat": chat, "folder": folder, "finished": false})
            }
            Err(error) => refused("ledger_failed", format!("{error:#}")),
        }
    }

    pub(super) fn cached_copy(&self, pins: &Ledger, send: &Send, chat: &str) -> Value {
        match pins.copied_folder(send, &self.machine) {
            Some(folder) => json!({"ok": true, "chat": chat, "folder": folder, "copied": false}),
            None => refused(
                "ledger_failed",
                "the finished copy's record does not identify its root folder",
            ),
        }
    }
}

#[cfg(test)]
#[path = "place_tests.rs"]
mod tests;
