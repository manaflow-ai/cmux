//! hostd's mark on a paired phone's (or a machine peer's) daemon connection, before any line of
//! its own (T45), and what the daemon's answer says of the phone's lane: a daemon that serves the
//! lane says the phone back (`data.phone_lane`, cmux-tui `cmd_server.rs`); one older than the lane
//! drops the capability and says nothing, and hostd then refuses the lane's agent verbs itself
//! ([`Marked::Outdated`]), since that daemon would run them on its own link, as the Mac app's.
//! Everything else on the lane (terminals, workspaces) goes on as before. A phone's Chief lane is
//! marked only when its owner dials the app's acpmux ([`Lane::Chief`]); otherwise hostd judges its
//! agent verbs by the phone's record in the app's pairing store ([`Marked::Unmarked`],
//! [`crate::lane_guard`]).
//!
//! hostd ships inside the Mac app, so it is as new as the app: a daemon older than it is the app's
//! update still handing over to a new one (the app replaces an older daemon at launch). The Mac
//! needs no update, so the refusal says so ([`DAEMON_UPDATING`]): retryable, in a moment. A Chief
//! owner older than hostd may stay so (one another install started, sharing the Chief home, is
//! never handed over), so its lane is judged by the store instead ([`Unmarked::OwnerOutdated`]).

use std::path::{Path, PathBuf};

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
use tokio::time::{Duration, timeout};

pub(crate) use crate::lane_guard::LaneGuard;
use crate::services::Refusal;

/// The id of hostd's own `set-client-info` that marks a phone's or a machine's daemon
/// connection as a remote device's lane ([`mark_remote`]).
pub const REMOTE_MARK_ID: &str = "cmux-mobile-host-remote-mark";

/// The id of hostd's bare `set-client-info` that asks a Chief owner which acpmux it dials
/// ([`Lane::Chief`]), before the mark.
pub const ACPMUX_PROBE_ID: &str = "cmux-mobile-host-acpmux-probe";

/// How long the daemon may take to answer the remote mark before the channel is refused.
const REMOTE_MARK_WAIT: Duration = Duration::from_secs(10);

/// Marks a phone's (or a machine peer's) daemon connection as a remote device's lane before any
/// of its own lines: `set-client-info` with `remote: true` and the link's device id, answered
/// before hostd writes the first phone line. The daemon judges whether a line may reach an
/// incognito workspace when it reads the line (cmux-tui `incognito_remote.rs`) and runs
/// `set-client-info` later, on the connection's queue, so the phone's own `set-client-info`
/// (rewritten the same way by the lane's policy) can come too late, or never. The answer is
/// hostd's, never the phone's. A refused or missing answer refuses the channel: without the mark
/// the phone would see what the Mac keeps off remote devices.
///
/// A phone's lane (`lane: Lane::Phone`) also declares [`PHONE_LANE_CAPABILITY`]: the daemon then
/// names this phone on each link it opens to acpmux for the lane's agent verbs, and acpmux serves
/// those by the phone's own Full access on this Mac (T45; cmux-tui `agent_session_link.rs`). A
/// machine peer's lane does not: it is not a phone, and acpmux has no phone record for it. The
/// answer says whether the daemon serves the phone's lane ([`Marked`]), and the guard holds what
/// hostd refuses on the lane itself ([`LaneGuard`]).
pub(crate) async fn mark_remote<R, W>(
    reader: &mut R,
    write: &mut W,
    device: &str,
    lane: &Lane,
    label: &str,
) -> Result<LaneGuard, Refusal>
where
    R: tokio::io::AsyncBufRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    let marked = mark_remote_within(reader, write, device, lane, label, REMOTE_MARK_WAIT).await?;
    Ok(LaneGuard::new(marked, device, lane))
}

/// The capability hostd's mark declares on a paired phone's daemon lane (cmux-tui
/// `agent_session_link::PHONE_LANE_CAPABILITY`).
pub const PHONE_LANE_CAPABILITY: &str = "phone-lane-v1";

/// Whose daemon lane hostd marks ([`mark_remote`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Lane {
    /// A paired phone's.
    Phone,
    /// A paired machine peer's.
    Machine,
    /// A paired phone's Chief lane, with the socket of the app's acpmux, which holds the phone
    /// records (`ChiefSocket::app_acpmux`; `None` when the app names none). hostd first asks the
    /// owner which acpmux it dials ([`ACPMUX_PROBE_ID`], `data.acpmux_socket`): only when that is
    /// the app's does it mark the lane, with [`PHONE_LANE_CAPABILITY`] and the phone's id, without
    /// `remote` (the Chief's owner keeps no incognito workspace, and its conversations stay as the
    /// phone sees them today). The owner's agent verbs (`agent-session-*`, `mobile-chat-*`, an
    /// agent message or a review) then reach acpmux as the phone, by its own Full access. Any
    /// other acpmux, or none (`null`), has no record of the phone and would hold it as pending for
    /// good, so the lane is left unmarked ([`Unmarked::SeparateAgentService`]); so is an owner
    /// that says nothing, older than the check and so than the lane, both came at once
    /// ([`Unmarked::OwnerOutdated`]). Unmarked, the owner would serve the verbs by the Mac app's
    /// rights: hostd judges each by the phone's record ([`crate::lane_guard`]).
    Chief(Option<PathBuf>),
}

/// [`mark_remote`], waiting at most `wait` for the daemon's answer (tests shorten it).
async fn mark_remote_within<R, W>(
    reader: &mut R,
    write: &mut W,
    device: &str,
    lane: &Lane,
    label: &str,
    wait: Duration,
) -> Result<Marked, Refusal>
where
    R: tokio::io::AsyncBufRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    if let Lane::Chief(app) = lane {
        let probe = json!({"cmd": "set-client-info", "id": ACPMUX_PROBE_ID});
        let answer = ask(reader, write, probe, label, wait).await?;
        let Some(owner) = answer.pointer("/data/acpmux_socket") else {
            tracing::info!("chief lane: the owner is older than the lane; the store judges its agent verbs");
            return Ok(Marked::Unmarked(Unmarked::OwnerOutdated));
        };
        let apps = owner.as_str().zip(app.as_deref());
        if !apps.is_some_and(|(owner, app)| same_socket(Path::new(owner), app)) {
            tracing::info!(%owner, ?app, "chief lane: not on the app's acpmux; the store judges its agent verbs");
            return Ok(Marked::Unmarked(Unmarked::SeparateAgentService));
        }
    }
    let mut request = json!({"cmd": "set-client-info", "id": REMOTE_MARK_ID, "device_id": device});
    if !matches!(lane, Lane::Chief(_)) {
        request["remote"] = Value::Bool(true);
    }
    if *lane != Lane::Machine {
        request["capabilities"] = json!([PHONE_LANE_CAPABILITY]);
    }
    let answer = ask(reader, write, request, label, wait).await?;
    // A daemon that serves a phone's lane says the phone back; one older than the lane
    // drops the capability, and its links for the lane's agent verbs are its own.
    let echoed = answer.pointer("/data/phone_lane").and_then(Value::as_str) == Some(device);
    Ok(match lane {
        Lane::Machine => Marked::Served,
        _ if echoed => Marked::Served,
        Lane::Chief(_) => Marked::Unmarked(Unmarked::OwnerOutdated),
        Lane::Phone => Marked::Outdated,
    })
}

/// Sends hostd's own `request` and waits at most `wait` for its `ok` answer: a refused or missing
/// answer refuses the channel.
async fn ask<R, W>(
    reader: &mut R,
    write: &mut W,
    request: Value,
    label: &str,
    wait: Duration,
) -> Result<Value, Refusal>
where
    R: tokio::io::AsyncBufRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    let unavailable = |why: &str| Refusal::new("unavailable", format!("cmux-tui session {label}: {why}"));
    let id = request["id"].clone();
    let mut request = request.to_string();
    request.push('\n');
    write.write_all(request.as_bytes()).await.map_err(|e| unavailable(&e.to_string()))?;
    timeout(wait, async {
        loop {
            let mut line = Vec::new();
            match reader.read_until(b'\n', &mut line).await {
                Ok(0) | Err(_) => return Err(unavailable("closed before it answered hostd's mark")),
                Ok(_) => {}
            }
            // Nothing else is asked on this connection yet; any other line is not the phone's.
            let Ok(answer) = serde_json::from_slice::<Value>(&line) else { continue };
            if answer.get("id") != Some(&id) {
                continue;
            }
            if answer.get("ok").and_then(Value::as_bool) != Some(true) {
                return Err(unavailable("refused hostd's mark"));
            }
            return Ok(answer);
        }
    })
    .await
    .map_err(|_| unavailable("did not answer hostd's mark"))?
}

/// Whether the owner's acpmux socket is the app's: both absolute, the same file once the links of
/// their folders are resolved (`/tmp` is `/private/tmp`, a home may be a link). The socket itself
/// may not exist yet (the owner starts acpmux when a verb needs it).
fn same_socket(owner: &Path, app: &Path) -> bool {
    let resolved = |path: &Path| {
        let (folder, name) = (path.parent().filter(|_| path.is_absolute())?, path.file_name()?);
        Some(std::fs::canonicalize(folder).unwrap_or_else(|_| folder.to_owned()).join(name))
    };
    matches!((resolved(owner), resolved(app)), (Some(owner), Some(app)) if owner == app)
}

/// What the daemon's answer to the mark says of the lane.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Marked {
    /// The daemon serves the lane: it said the phone back, or the lane is a machine peer's (no
    /// phone's lane).
    Served,
    /// A daemon older than the phone's lane: it dropped [`PHONE_LANE_CAPABILITY`], so its links for
    /// the lane's agent verbs would be its own, the Mac app's rights whatever the phone's Full
    /// access says. hostd refuses those verbs itself ([`Marked::refusal`]) until the app's update
    /// hands over to a new daemon. A daemon lane's only: hostd and the daemon ship in one app.
    Outdated,
    /// A phone's Chief lane hostd did not mark the phone's ([`Lane::Chief`]), and why: its owner
    /// would run the lane's agent verbs on its own links, as the Mac app. hostd judges each by the
    /// phone's record in the app's pairing store ([`crate::lane_guard`]).
    Unmarked(Unmarked),
}

/// Why a phone's Chief lane is not marked the phone's: the reason its agent verbs are refused with
/// while the pairing store says the phone's Full access is off (not retryable: nothing says it
/// passes by itself). With no answer of the store to go by, they are refused as unconfirmed
/// instead, whatever this says ([`crate::lane_guard`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Unmarked {
    /// The owner dials another acpmux than the app's, or none, or the app names none:
    /// `chief.separate_agent_service`.
    SeparateAgentService,
    /// The owner is older than the lane: it says nothing of its acpmux, or does not say the phone
    /// back. It may stay so (one another install started is never handed over), so never
    /// "finishing an update": `chief.owner_outdated`.
    OwnerOutdated,
}

impl Unmarked {
    /// The refusal's `data.reason`.
    pub(crate) fn reason(self) -> &'static str {
        match self {
            Self::SeparateAgentService => "chief.separate_agent_service",
            Self::OwnerOutdated => "chief.owner_outdated",
        }
    }

    /// The Mac's English for an iPhone without its own words for [`Unmarked::reason`].
    pub(crate) fn message(self) -> &'static str {
        match self {
            Self::SeparateAgentService => {
                "Chief on this Mac runs on a separate agent service, which takes this phone's agent chats only while its Full access is on"
            }
            Self::OwnerOutdated => {
                "an older cmux runs Chief on this Mac, which takes this phone's agent chats only while its Full access is on"
            }
        }
    }
}

/// The reason a refusal of [`Marked::Outdated`] carries (`data.reason`, with `retryable`): this
/// Mac's cmux is finishing an update (hostd, from the app, is newer than the daemon), which the
/// phone retries quietly before it says so in its own words. Never `daemon.outdated`: the Mac is
/// already updated. A daemon lane's only; a Chief lane's refusals are the store's
/// ([`crate::lane_guard`]).
pub const DAEMON_UPDATING: &str = "daemon.updating";

/// What the refusal says, the Mac's English for an iPhone without its own words for the reason.
const UPDATING_MESSAGE: &str = "cmux on this Mac is finishing an update";

/// The daemon commands that reach acpmux for the lane (cmux-tui `agent_session_link.rs`
/// `AcpmuxSocket::for_client` and the daemon's own links of the agent transfer family).
const AGENT_COMMANDS: &[&str] = &["agent-session-", "mobile-chat-", "agent-transfer-", "agent-update-"];

/// The `cmux.protocol/2` operations that reach acpmux for the lane.
const AGENT_OPERATIONS: &[&str] = &["agent.message.send", "diff.comments.send"];

impl Marked {
    /// hostd's answer to `line` (a newline-stripped request) on a lane whose daemon is older than
    /// it, with its newline: an agent verb is refused with [`DAEMON_UPDATING`], retryable;
    /// anything else, and every line on any other lane, is `None`.
    pub(crate) fn refusal(self, line: &[u8]) -> Option<Vec<u8>> {
        if self != Self::Outdated {
            return None;
        }
        Some(AgentVerb::of(line)?.refused(DAEMON_UPDATING, UPDATING_MESSAGE, true))
    }
}

/// A request of the lane that reaches acpmux ([`AGENT_COMMANDS`], [`AGENT_OPERATIONS`]): its id,
/// and whether it is a `cmux.protocol/2` request.
pub(crate) struct AgentVerb {
    id: Value,
    protocol: bool,
}

impl AgentVerb {
    /// `line`'s agent verb (a newline-stripped request), or `None` for any other line.
    pub(crate) fn of(line: &[u8]) -> Option<Self> {
        let Ok(Value::Object(object)) = serde_json::from_slice::<Value>(line) else { return None };
        let id = object.get("id").cloned().unwrap_or(Value::Null);
        if object.contains_key("protocol") {
            let operation = object.get("operation").and_then(Value::as_str)?;
            return AGENT_OPERATIONS.contains(&operation).then_some(Self { id, protocol: true });
        }
        let command = object.get("cmd").and_then(Value::as_str)?;
        let agent =
            command == "chat-folder-add" || AGENT_COMMANDS.iter().any(|verb| command.starts_with(verb));
        agent.then_some(Self { id, protocol: false })
    }

    /// hostd's refusal of a share verb as the daemon refuses one from a connection that is not the
    /// owner's own (cmux-tui `agent_session_share_fail.rs`), with its newline.
    pub(crate) fn share_not_trusted(&self) -> Vec<u8> {
        let mut answer = json!({"error": "only the owner's own local connection manages shares",
            "error_code": "share.not_trusted", "id": self.id, "ok": false})
        .to_string()
        .into_bytes();
        answer.push(b'\n');
        answer
    }

    /// hostd's refusal of the verb, with its newline, in its protocol's error shape: `reason` its
    /// `data.reason`, `retryable` for one that passes by itself, `message` the Mac's English for an
    /// iPhone without its own words for the reason.
    pub(crate) fn refused(&self, reason: &str, message: &str, retryable: bool) -> Vec<u8> {
        let mut answer = if self.protocol {
            json!({"error": {"code": "origin.forbidden", "details": {"reason": reason},
                "message": message, "retryable": retryable},
                "id": self.id, "ok": false, "protocol": "cmux.protocol/2", "type": "response"})
        } else {
            let data = match retryable {
                true => json!({"reason": reason, "retryable": true}),
                false => json!({"reason": reason}),
            };
            json!({"data": data, "error": message, "error_code": "not_trusted", "id": self.id, "ok": false})
        }
        .to_string()
        .into_bytes();
        answer.push(b'\n');
        answer
    }
}

#[cfg(test)]
#[path = "lane_mark_tests.rs"]
mod tests;
