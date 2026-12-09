//! What hostd refuses itself on a phone's daemon or Chief lane, before the line reaches the daemon
//! (T45; [`crate::lane_mark`] marks the lane and says how it went, [`Marked`]):
//!
//! - A daemon older than the lane ([`Marked::Outdated`]): the lane's agent verbs, `daemon.updating`,
//!   retryable ([`Marked::refusal`]).
//! - A phone's Chief lane hostd could not mark on the app's acpmux ([`Marked::Unmarked`]): its owner
//!   would run the lane's agent verbs on its own links, as the Mac app, whatever the phone's Full
//!   access says. hostd judges each one when it comes by this Mac's pairing store, the app's acpmux
//!   (`_acpmux/pair_list` on its unix socket, the read the daemon's `phone_on_in_the_store` makes,
//!   cmux-tui `agent_session_link.rs`), as acpmux judges a lane it serves (acpmux
//!   `Pairing::phone_lane`):
//!   - the phone's live record with Full access on: the verb goes to the owner, as the person;
//!   - only revoked records (the person removed the phone): `device.revoked`;
//!   - no record yet: `device.pending`, retryable;
//!   - Full access off: the reason of [`crate::lane_mark::Unmarked`], not retryable;
//!   - no answer to go by (no app's acpmux, none on its socket, none within [`STORE_WAIT`], a list
//!     hostd cannot read, or a record without the setting, an acpmux older still):
//!     [`ACCESS_UNCONFIRMED`], not retryable, whatever the owner.
//!
//!   A read is kept [`STORE_FRESH`]: the person's switch reaches the next verb after that.
//!
//!   A Drive grant (`agent-session-share-*`, `role: "drive"`) is refused whatever the store says,
//!   `share.not_trusted` as the daemon answers a lane it does not serve as the Mac: the owner
//!   records no granting phone for it, so nothing would hold its guest to Talk once the phone's
//!   Full access goes off. Talk and View invites are judged as above.
//! - Anything else on the lane (terminals, conversations) goes on as before.

use std::path::{Path, PathBuf};

use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::time::{Duration, Instant, timeout};

use crate::lane_mark::{AgentVerb, Lane, Marked};

/// How long a read of the store answers for the lane's next agent verbs.
const STORE_FRESH: Duration = Duration::from_secs(1);

/// How long hostd waits for the store's list (the daemon's own wait on acpmux).
const STORE_WAIT: Duration = Duration::from_secs(3);

/// The longest list hostd reads (the daemon's `MAX_LINE_BYTES`).
const MAX_LIST_BYTES: u64 = 32 << 20;

/// `_acpmux/pair_list`, with the id its answer carries.
const LIST: &[u8] = b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"_acpmux/pair_list\",\"params\":{}}\n";

/// What a removed phone is told (cmux-tui `agent_message_pump::PHONE_REMOVED`).
const PHONE_REMOVED: &str = "this phone was removed from this Mac";

/// What a phone with no record yet is told (cmux-tui `agent_session_link::PHONE_LANE_PENDING`).
const PHONE_PENDING: &str = "this Mac is still setting up this phone's access";

/// The reason an agent verb is refused with when hostd has no answer of the store to go by
/// ([`Standing::Unknown`]): not retryable, since nothing says it passes by itself; the iPhone keys
/// on it.
const ACCESS_UNCONFIRMED: &str = "chief.access_unconfirmed";

/// What a phone whose access hostd could not confirm is told: the Mac's English for an iPhone
/// without its own words for [`ACCESS_UNCONFIRMED`].
const ACCESS_UNCONFIRMED_MESSAGE: &str =
    "cmux on this Mac couldn't confirm this phone's access; open cmux on the Mac";

/// This phone's record in this Mac's pairing store.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Standing {
    /// Its live record, Full access on.
    On,
    /// Its live record, Full access off.
    Off,
    /// Only revoked records: the person removed it.
    Removed,
    /// No record of it yet.
    Pending,
    /// No answer to go by: no store, none answering, or a list that does not say.
    Unknown,
}

/// The lane's mark ([`Marked`]) and, for a phone's Chief lane, what judges its agent verbs while
/// unmarked: the app's acpmux (`None`: the app named none) and the phone's link id.
#[derive(Debug)]
pub(crate) struct LaneGuard {
    marked: Marked,
    store: Option<PathBuf>,
    device: String,
    read: Option<(Instant, Standing)>,
}

impl Default for LaneGuard {
    /// A lane hostd does not mark (a machine peer's Chief lane): nothing is refused here.
    fn default() -> Self {
        Self { marked: Marked::Served, store: None, device: String::new(), read: None }
    }
}

impl LaneGuard {
    pub(crate) fn new(marked: Marked, device: &str, lane: &Lane) -> Self {
        let store = match lane {
            Lane::Chief(app) => app.clone(),
            Lane::Phone | Lane::Machine => None,
        };
        Self { marked, store, device: device.to_owned(), read: None }
    }

    /// hostd's answer to `line` (a newline-stripped request), with its newline, or `None` to send
    /// it on.
    pub(crate) async fn refusal(&mut self, line: &[u8]) -> Option<Vec<u8>> {
        let unmarked = match self.marked {
            Marked::Served => return None,
            Marked::Outdated => return self.marked.refusal(line),
            Marked::Unmarked(unmarked) => unmarked,
        };
        let verb = AgentVerb::of(line)?;
        if grants_drive(line) {
            return Some(verb.share_not_trusted());
        }
        Some(match self.standing().await {
            Standing::On => return None,
            Standing::Removed => verb.refused("device.revoked", PHONE_REMOVED, false),
            Standing::Pending => verb.refused("device.pending", PHONE_PENDING, true),
            Standing::Off => verb.refused(unmarked.reason(), unmarked.message(), false),
            Standing::Unknown => verb.refused(ACCESS_UNCONFIRMED, ACCESS_UNCONFIRMED_MESSAGE, false),
        })
    }

    async fn standing(&mut self) -> Standing {
        if let Some((at, standing)) = self.read
            && at.elapsed() < STORE_FRESH
        {
            return standing;
        }
        let standing = match &self.store {
            Some(store) => read(store, &self.device).await,
            None => Standing::Unknown,
        };
        self.read = Some((Instant::now(), standing));
        standing
    }
}

/// Whether `line` is a share verb granting Drive (`agent-session-share-*` with `role: "drive"`): its
/// guest prompts with no owner approval on the owner's own links, and on a lane hostd left unmarked
/// the owner records no granting phone, so the guest would keep Drive after the phone's Full access
/// goes off. hostd refuses it whatever the store says.
fn grants_drive(line: &[u8]) -> bool {
    let Ok(Value::Object(object)) = serde_json::from_slice::<Value>(line) else { return false };
    object.get("cmd").and_then(Value::as_str).is_some_and(|cmd| cmd.starts_with("agent-session-share-"))
        && object.get("role").and_then(Value::as_str) == Some("drive")
}

/// What the store at `store` (the app's acpmux socket) says of phone `device`.
async fn read(store: &Path, device: &str) -> Standing {
    let list = timeout(STORE_WAIT, async {
        let socket = tokio::net::UnixStream::connect(store).await.ok()?;
        let (answers, mut ask) = socket.into_split();
        ask.write_all(LIST).await.ok()?;
        let mut lines = BufReader::new(answers.take(MAX_LIST_BYTES)).lines();
        while let Some(line) = lines.next_line().await.ok()? {
            let Ok(mut answer) = serde_json::from_str::<Value>(&line) else { continue };
            if answer["id"] == 1 && answer.get("method").is_none() {
                return answer.get_mut("result").map(Value::take);
            }
        }
        None
    })
    .await;
    match list {
        Ok(Some(list)) => standing(&list, device),
        _ => {
            tracing::info!(store = %store.display(), "chief lane: the pairing store did not answer");
            Standing::Unknown
        }
    }
}

/// What the store's list (`_acpmux/pair_list`'s result) says of phone `device`.
fn standing(list: &Value, device: &str) -> Standing {
    let Some(devices) = list.get("devices").and_then(Value::as_array) else { return Standing::Unknown };
    let name = record_name(device);
    let mut named = devices.iter().filter(|d| d["name"] == name.as_str() && d["role"] == "phone").peekable();
    if named.peek().is_none() {
        return Standing::Pending;
    }
    let Some(live) = named.find(|d| d["revoked_at"].is_null()) else { return Standing::Removed };
    match live.get("full_access").and_then(Value::as_bool) {
        Some(true) => Standing::On,
        Some(false) => Standing::Off,
        None => Standing::Unknown,
    }
}

/// The pairing name the Mac app issues phone `device`'s record under (acpmux
/// `pairing::phone_record_name`).
fn record_name(device: &str) -> String {
    let id = device.to_lowercase();
    let id: String = id.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(74).collect();
    format!("phone-{id}")
}

#[cfg(test)]
#[path = "lane_guard_tests.rs"]
mod tests;
