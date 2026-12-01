//! Part of `Hub`; see `hub/mod.rs`. The note a moved chat's agent gets with its first prompt
//! where it landed: the same conversation goes on, which machine it now runs on (system,
//! architecture, CPU, RAM, disk and free space, its working folder), the device it came from, and
//! what came along and what did not (anything else on that device, and the tools it had that
//! this machine lacks), with how to move back.
//!
//! Leo, 2026-12-01, on another product's Move to Cloud whose agent, asked "where are we",
//! answered with the Cloud machine and named the Mac it left: "thsi is the handoff state we
//! need", and on what its agent knew there: "this is litearlly all the guidance the agent starts
//! with". The "where you are" card (`agent_card.rs`) already says what the machine is at every
//! spawn; this says that the chat just moved, from where, and what that means, once per arrival.
//!
//! A move writes `device` on both ends of the chat's log (`transfer_out` on the source,
//! `transferred_in` here; `device_facts.rs`), and the log travels with the chat, so the note is
//! built from the log alone: no protocol change, and any client that moves a chat (the app's
//! Move to Cloud, `acpmux session move`, an agent's `cmux chat move`, a place-menu move, AutoCloud)
//! gets it. The note goes as a hidden `cmux-arrival` context block (`context_inventory::
//! RULE_SOURCES`), never shown as the person's words; a mux `arrival_noted` record with the
//! arrival's `transferId` marks it told, so a restart or a later prompt never tells it twice.
//!
//! Cost: nothing for a chat that never moved (ownership epoch 0). A moved chat reads its log's
//! three kinds once per epoch per process (the kind index; the same keyed read the moved prompt
//! fence makes), then nothing until it moves again. `ACPMUX_ARRIVAL_NOTE=0` turns it off.

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

use serde_json::{Value, json};

use super::{Hub, Session};
use crate::agent_card::{MachineFacts, Place};
use crate::device_facts::Device;
use crate::store::EventRecord;

/// The kill switch: `0`, `false`, `off` or `no` turn the note off.
pub(crate) const ENV: &str = "ACPMUX_ARRIVAL_NOTE";
/// The hidden block's scope: it goes out as `<cmux-arrival-context>`.
pub(crate) const SCOPE: &str = "arrival";
/// The mux record that marks an arrival told.
pub(crate) const NOTED: &str = "arrival_noted";
/// At most this many chats' checked epochs are kept; past it the table starts over (each chat
/// then pays one more read of its log's kinds).
const MAX_CHECKED: usize = 4096;

/// The epoch each moved chat was last checked at in this process.
fn checked() -> &'static Mutex<HashMap<String, u64>> {
    static CHECKED: OnceLock<Mutex<HashMap<String, u64>>> = OnceLock::new();
    CHECKED.get_or_init(Default::default)
}

fn on(value: Option<&str>) -> bool {
    !matches!(value.map(str::trim), Some("0" | "false" | "off" | "no"))
}

/// One arrival read from a chat's log: where it came from and where it landed.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Arrival {
    pub transfer_id: String,
    /// The source's `transfer_out` device; none from a source older than this note.
    pub from: Option<Device>,
}

/// The newest arrival in `records` (one log's `transfer_out`, `transferred_in` and
/// `arrival_noted` records, in seq order) that no `arrival_noted` after it told.
pub(crate) fn untold(records: &[EventRecord]) -> Option<Arrival> {
    let at = records.iter().rposition(|r| r.kind == "transferred_in")?;
    let (landed, after) = records.get(at..)?.split_first()?;
    if after.iter().any(|r| r.kind == NOTED) {
        return None;
    }
    let transfer_id = landed.msg["transferId"].as_str().unwrap_or_default().to_owned();
    // The source wrote its `transfer_out` with the same id before the bundle was cut.
    let from = records
        .iter()
        .rev()
        .filter(|r| r.kind == "transfer_out" && r.seq < landed.seq)
        .find(|r| transfer_id.is_empty() || r.msg["transferId"].as_str() == Some(&transfer_id))
        .and_then(|r| Device::of(&r.msg["device"]));
    Some(Arrival { transfer_id, from })
}

/// What a note says of the folder the chat works in.
#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct Folder {
    pub path: String,
    /// The branch checked out there, read from its `.git/HEAD`.
    pub branch: Option<String>,
}

/// The note's text. Pure: the caller reads the facts.
pub(crate) fn text(
    arrival: &Arrival,
    here: &Device,
    facts: &MachineFacts,
    folder: &Folder,
) -> String {
    let came = match &arrival.from {
        Some(from) => {
            let what: Vec<&str> = from
                .os
                .iter()
                .map(String::as_str)
                .chain(Some(from.arch.as_str()))
                .filter(|s| !s.is_empty())
                .collect();
            if what.is_empty() {
                format!("from {}", from.label())
            } else {
                format!("from {} ({})", from.label(), what.join(", "))
            }
        }
        None => "from another machine".to_owned(),
    };
    let mut out = format!(
        "This chat just moved here {came}. It is the same conversation; go on from where it left off.\n"
    );
    let at = if here.is_cloud() {
        "a cmux Cloud machine".to_owned()
    } else {
        format!("{} (the person's own device, not Cloud)", here.label())
    };
    out.push_str(&format!("You now run on {at}: {}.\n", facts.specs()));
    out.push_str(&format!("Working folder: {}", folder.path));
    if let Some(branch) = &folder.branch {
        out.push_str(&format!(" (branch {branch})"));
    }
    out.push_str(".\n");
    let source =
        arrival.from.as_ref().map_or_else(|| "the other machine".to_owned(), Device::label);
    out.push_str(&format!(
        "Came along: this conversation and this folder's files. Did not: anything else on {source} (its other folders, running apps and servers, its logins and local-only tools)"
    ));
    let missing: Vec<&str> = arrival.from.as_ref().map_or_else(Vec::new, |from| {
        from.tools.iter().filter(|t| !here.tools.contains(t)).map(String::as_str).collect()
    });
    if missing.is_empty() {
        out.push_str(".\n");
    } else {
        out.push_str(&format!("; tools it had that are not here: {}.\n", missing.join(", ")));
    }
    let back = if here.is_cloud() { "local" } else { "cloud" };
    out.push_str(&format!(
        "Move back: `cmux chat move --on {back}`. More about this machine: `cmux machine info`; what you can do and get here: `cmux capabilities`."
    ));
    out
}

/// The branch `folder` (or the repository above it) has checked out, from its `HEAD` file: no
/// `git` process. A linked worktree's `.git` file is followed once.
pub(crate) fn branch_of(folder: &std::path::Path) -> Option<String> {
    let root = folder.ancestors().take(64).find(|d| d.join(".git").exists())?;
    let dot_git = root.join(".git");
    let git_dir = if dot_git.is_file() {
        let text = std::fs::read_to_string(&dot_git).ok()?;
        let target = text.lines().find_map(|l| l.strip_prefix("gitdir:"))?.trim().to_owned();
        let target = std::path::PathBuf::from(target);
        if target.is_absolute() { target } else { root.join(target) }
    } else {
        dot_git
    };
    let head = std::fs::read_to_string(git_dir.join("HEAD")).ok()?;
    head.trim().strip_prefix("ref: refs/heads/").map(str::to_owned)
}

impl Hub {
    /// The arrival note `session` owes its agent with this prompt, marked told; none for a chat
    /// that never moved, one already told, a kill switch thrown or a log that cannot be read.
    pub(super) fn arrival_note(&self, session: &Session) -> Option<Value> {
        let epoch = session.ownership_epoch();
        if epoch == 0 || !on(std::env::var(ENV).ok().as_deref()) {
            return None;
        }
        {
            let table = checked().lock().unwrap_or_else(|e| e.into_inner());
            if table.get(&session.id) == Some(&epoch) {
                return None;
            }
        }
        let mut records = Vec::new();
        let read = crate::qos::off_worker(|| {
            self.store.scan_kinds(
                &session.id,
                &["transfer_out", "transferred_in", NOTED],
                &mut |r: EventRecord| {
                    records.push(r);
                    true
                },
            )
        });
        let mark = |table: &mut HashMap<String, u64>| {
            if table.len() >= MAX_CHECKED {
                table.clear();
            }
            table.insert(session.id.clone(), epoch);
        };
        if read.is_err() {
            return None;
        }
        records.sort_by_key(|r| r.seq);
        let Some(arrival) = untold(&records) else {
            mark(&mut checked().lock().unwrap_or_else(|e| e.into_inner()));
            return None;
        };
        let (cwd, auto) =
            session.read_meta(|m| (m.cwd.clone(), m.auto_session.as_ref().is_some_and(|a| a.auto)));
        let here = Device::here();
        let facts = MachineFacts::read(Place::here(auto), &cwd);
        let folder = Folder { path: cwd.display().to_string(), branch: branch_of(&cwd) };
        let note = text(&arrival, &here, &facts, &folder);
        self.append(
            session,
            "mux",
            NOTED,
            json!({"transferId": arrival.transfer_id, "epoch": epoch, "device": here}),
        );
        mark(&mut checked().lock().unwrap_or_else(|e| e.into_inner()));
        Some(crate::context_inventory::override_block(&note, SCOPE))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "arrival_note_tests.rs"]
mod tests;
