//! A chat that runs in Cloud: its copy here takes no turn and starts no agent until it is brought
//! back. `cmux chat move --on cloud` (cmux-bridge `moves.ts`) stops the local agent and goes on in
//! a Cloud thread. Until 2026-12-25 only the bridge's list said so: any prompt, notice or
//! automation woke the copy here, and the chat then ran twice, each half unaware of the other.
//!
//! - The mark is `SessionMeta::in_cloud` ([`InCloud`]), so it outlives a daemon restart, and the
//!   [`IN_CLOUD`] mark in `Session::moving`, which every path that would run or change the chat
//!   already reads. Unlike `moved_to` it closes nothing: the chat stays in the lists and keeps
//!   its draft.
//! - Its one refusal is [`refusal`]: from `queue::moving_error`, and from [`Hub::refuse_in_cloud`]
//!   ahead of a prompt and of every agent start. It names the thread and the way back.
//! - Never without an owner. `_acpmux/pause {inCloud: {list}}` marks the chat as moving, for the
//!   process that asked ([`Mover`]). `_acpmux/pause {inCloud: {chatId, threadId}}` says it runs in
//!   that thread. When the mover is gone with no thread named, the bridge's list decides
//!   ([`Hub::settle_in_cloud`]): it has a thread for the chat, and the chat runs there; else the
//!   mark goes and the chat runs here.
//! - `_acpmux/wake {fromCloud: true}` clears it: the bring back, or a move that failed.
//!   `{fromCloud: {move: ID}}` clears the mark of that one move only, also one whose pause is still
//!   on its way: its mover never heard whether the chat was stopped ([`Hub::give_up_move`]).
//!
//! Both parameters count from this machine's own socket only. A daemon without [`FEATURE`] ignores
//! them and pauses and wakes as before.

use super::*;
use crate::sender_harness::SocketPeer;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// Listed in `initialize`'s `_meta.acpmux.features`.
pub(crate) const FEATURE: &str = "sessionInCloud";

/// The `Session::moving` mark of a chat [`InCloud`]. No transfer has that id.
pub(crate) const IN_CLOUD: &str = "in-cloud";

/// How often a move under way is checked for its mover.
const MOVER_CHECK_EVERY: std::time::Duration = std::time::Duration::from_secs(2);

/// Where a chat runs in Cloud, or who is taking it there.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InCloud {
    /// The chat's id in the bridge's list.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_id: Option<String>,
    /// The thread it runs in. None: it is being moved, by `mover`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    /// The chat here that shows the thread, named by a move whose chat is still open in a tab: that
    /// tab goes on in it (the page's `followToCloud.ts`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shown_in: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mover: Option<Mover>,
}

/// The process that moves a chat, and the list it writes once the thread is there.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Mover {
    pub pid: u32,
    /// The kernel's start time of `pid`: another process under the same pid is not the mover.
    pub started: u64,
    pub list: PathBuf,
    /// The mover's own name for this move, so it can give up this one and no other.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub move_id: Option<String>,
}

impl Mover {
    /// A process runs one move of a chat at a time: its next one means the last is over.
    fn same_process(&self, other: &Self) -> bool {
        (self.pid, self.started) == (other.pid, other.started)
    }

    fn alive(&self) -> bool {
        crate::daemon::owner_exit::process_start(self.pid) == Some(self.started)
    }
}

impl InCloud {
    fn moving(&self) -> bool {
        self.thread_id.is_none()
    }

    /// The mark as every answer has it: no mover's pid or path.
    pub(super) fn told(&self) -> Self {
        Self { mover: None, ..self.clone() }
    }

    /// The mark a `_acpmux/pause` asks for; None when it asks for none, or its caller is not a
    /// process of this machine that can be watched.
    pub(crate) fn asked(params: &Value, local: bool, peer: SocketPeer) -> Option<Self> {
        let asked = params.get("inCloud").filter(|v| v.is_object() && local)?;
        let text = |k: &str| asked.get(k).and_then(Value::as_str).filter(|s| !s.is_empty());
        let chat_id = text("chatId").map(str::to_owned);
        if let Some(thread) = text("threadId") {
            let shown_in = text("shownIn").map(str::to_owned);
            return Some(Self {
                chat_id,
                thread_id: Some(thread.to_owned()),
                shown_in,
                mover: None,
            });
        }
        let SocketPeer::Pid(pid) = peer else { return None };
        let started = crate::daemon::owner_exit::process_start(pid)?;
        let list = PathBuf::from(text("list")?);
        let mover = Mover { pid, started, list, move_id: text("move").map(str::to_owned) };
        Some(Self { chat_id, mover: Some(mover), ..Self::default() })
    }
}

/// What the bridge's `list` says of the local chat `id`: the Cloud thread it runs in, if any. An
/// unreadable list is an error; none at all names no chat.
fn listed(list: &Path, id: &str) -> std::io::Result<Option<InCloud>> {
    let raw = match std::fs::read(list) {
        Ok(raw) => raw,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    let doc: Value = serde_json::from_slice(&raw)?;
    let text = |chat: &Value, k: &str| chat.get(k).and_then(Value::as_str).map(str::to_owned);
    Ok(doc.get("chats").and_then(Value::as_object).into_iter().flatten().find_map(|(_, chat)| {
        let here = text(chat, "local").as_deref() == Some(id);
        let cloud = text(chat, "place").as_deref() == Some("cloud");
        let thread_id = text(chat, "threadId").filter(|_| here && cloud)?;
        let chat_id = text(chat, "chatId");
        Some(InCloud { chat_id, thread_id: Some(thread_id), ..InCloud::default() })
    }))
}

/// What a chat in Cloud answers whatever would run or change it here: where it is, and how to go
/// on there or here.
pub(super) fn refusal(session: &Session, mark: &InCloud) -> RpcError {
    let id = &session.id;
    let text = match &mark.thread_id {
        Some(thread) => format!(
            "chat.in_cloud: this chat runs in Cloud now, in thread {thread}. Go on there in its \
             Cloud chat, or bring it back with `cmux chat move {id} --on local`"
        ),
        None => "chat.in_cloud: this chat is moving to Cloud. Send again when the move is done; \
                 if it fails, the chat goes on here"
            .to_owned(),
    };
    RpcError::new(-32000, text).with_data(json!({
        "reason": if mark.moving() { "chat.moving_to_cloud" } else { "chat.in_cloud" },
        "sessionId": id,
        "chatId": mark.chat_id,
        "threadId": mark.thread_id,
        "retryable": mark.moving(),
    }))
}

/// What a chat being moved answers: to Cloud, or to another daemon (`transfer_out.rs`).
pub(super) fn moving_error(session: &Session) -> RpcError {
    session.in_cloud().map_or_else(
        || RpcError::new(-32000, "transfer.moving: this chat is being moved to another daemon"),
        |mark| refusal(session, &mark),
    )
}

/// Whether a `moving` mark only says the chat runs elsewhere: Auto's hold, or Cloud.
pub(super) fn elsewhere(mark: &str) -> bool {
    mark == super::AUTO_AWAY || mark == IN_CLOUD
}

impl Session {
    pub(super) fn in_cloud(&self) -> Option<InCloud> {
        self.read_meta(|m| m.in_cloud.clone())
    }

    /// Whether it is on its way to Cloud, or to another daemon, now: not a chat that is there.
    pub(super) fn move_under_way(&self) -> bool {
        match self.moving().as_deref() {
            None => false,
            Some(IN_CLOUD) => self.read_meta(|m| m.in_cloud.as_ref().is_some_and(InCloud::moving)),
            Some(_) => self.read_meta(|m| m.moved_to.is_none()),
        }
    }
}

impl Session {
    /// Whether `mark` is of a move its mover gave up ([`Hub::give_up_move`]).
    fn gave_up(&self, mark: &InCloud) -> bool {
        let id = mark.mover.as_ref().and_then(|m| m.move_id.as_ref());
        let gone = self.given_up_move.lock().unwrap_or_else(|e| e.into_inner());
        id.is_some() && gone.as_ref() == id
    }

    /// Puts back what `mark` replaced, unless another change came since.
    fn unmark(&self, mark: &InCloud, before: Option<InCloud>) {
        let still = before.as_ref().map(|_| IN_CLOUD.to_owned());
        {
            let mut meta = self.meta.lock().unwrap_or_else(|e| e.into_inner());
            if meta.in_cloud.as_ref() != Some(mark) {
                return;
            }
            meta.in_cloud = before;
        }
        *self.moving.lock().unwrap_or_else(|e| e.into_inner()) = still;
    }

    /// The mark, for a client ([`InCloud::told`]).
    pub(crate) fn in_cloud_now(&self) -> Option<InCloud> {
        self.in_cloud().map(|mark| mark.told())
    }
}

impl Hub {
    /// Refuses to start a move of a chat that is in Cloud, or that another process takes there.
    pub(super) fn refuse_second_move(
        &self,
        session: &Session,
        next: Option<&InCloud>,
    ) -> Result<(), RpcError> {
        let Some(next) = next.filter(|next| next.moving()) else { return Ok(()) };
        let Some(mark) = self.settle_in_cloud(session) else { return Ok(()) };
        match (&mark.mover, &next.mover) {
            (Some(now), Some(next)) if now.same_process(next) => Ok(()),
            _ => Err(refusal(session, &mark)),
        }
    }

    /// Refuses a prompt or an agent start of a chat that runs in Cloud. A move whose mover is gone
    /// is settled first, so such a chat answers at once.
    pub(super) fn refuse_in_cloud(&self, session: &Session) -> Result<(), RpcError> {
        if session.read_meta(|m| m.in_cloud.is_none()) {
            return Ok(());
        }
        match self.settle_in_cloud(session) {
            Some(mark) => Err(refusal(session, &mark)),
            None => Ok(()),
        }
    }

    /// The mark that stands: a move whose mover is gone is what the bridge's list says of it. A
    /// list that cannot be read frees the chat, as a chat that answers nowhere is worse than one
    /// that may answer twice.
    fn settle_in_cloud(&self, session: &Session) -> Option<InCloud> {
        let mark = session.in_cloud()?;
        let Some(mover) = mark.mover.as_ref().filter(|m| mark.moving() && !m.alive()) else {
            return Some(mark);
        };
        let found = listed(&mover.list, &session.id).unwrap_or_else(|e| {
            tracing::warn!(session = %session.id, "the list of chats in Cloud is unreadable: {e}");
            None
        });
        tracing::info!(session = %session.id, there = found.is_some(), "a move to Cloud ended without its mover");
        if let Err(e) = self.mark_in_cloud(session, found.clone()) {
            tracing::warn!(session = %session.id, "the end of a move to Cloud was not saved: {e:?}");
        }
        found
    }

    /// Sets or clears the mark, durably. One that names no thread is watched until it does.
    ///
    /// A move that could not be saved never began: the chat is as it was, or it stayed "moving" for
    /// as long as its mover lived. A thread's mark, and a cleared one, stand though the save failed:
    /// the chat does run there, or here, and the next start asks the bridge's list.
    pub(super) fn mark_in_cloud(
        &self,
        session: &Session,
        mark: Option<InCloud>,
    ) -> Result<(), RpcError> {
        {
            let mut moving = session.moving.lock().unwrap_or_else(|e| e.into_inner());
            if moving.as_deref().is_some_and(|m| m != IN_CLOUD) {
                drop(moving);
                return Err(super::queue::moving_error(session));
            }
            *moving = mark.as_ref().map(|_| IN_CLOUD.to_owned());
        }
        let here = mark.is_none();
        let InCloud { chat_id, thread_id, shown_in, .. } = mark.clone().unwrap_or_default();
        let begins = mark.clone().filter(InCloud::moving);
        let before = {
            let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            std::mem::replace(&mut meta.in_cloud, mark)
        };
        // Given up while its pause was still under way: looked at after the mark is set, as
        // `give_up_move` looks for the mark after it says so. One of the two sees the other.
        if begins.as_ref().is_some_and(|mark| session.gave_up(mark)) {
            self.mark_in_cloud(session, None)?;
            return Err(RpcError::new(-32000, "chat.in_cloud: this move was given up"));
        }
        if let Err(e) = self.save_meta_answered(session) {
            if let Some(mark) = begins {
                session.unmark(&mark, before);
            }
            return Err(e);
        }
        let mut log = json!({"chatId": chat_id, "threadId": thread_id, "here": here});
        if let Some(chat) = shown_in {
            log["shownIn"] = json!(chat);
        }
        self.append(session, "mux", "in_cloud", log);
        session.queue_moved.notify_waiters();
        Ok(())
    }

    /// Settles a move under way once its mover is gone, so the chat needs no prompt to be free.
    pub(super) fn watch_mover(self: &Arc<Self>, session: &Arc<Session>) {
        let (hub, session) = (Arc::downgrade(self), Arc::downgrade(session));
        self.scope.spawn_until_cancelled("in-cloud-mover", async move {
            loop {
                let (Some(hub), Some(session)) = (hub.upgrade(), session.upgrade()) else { return };
                if !hub.settle_in_cloud(&session).is_some_and(|mark| mark.moving()) {
                    return;
                }
                drop((hub, session));
                tokio::time::sleep(MOVER_CHECK_EVERY).await;
            }
        });
    }

    /// What a `_acpmux/wake` of this machine says of Cloud in its `fromCloud`, if anything.
    pub(crate) fn asked_from_cloud(
        &self,
        session: &Session,
        params: &Value,
        peer: SocketPeer,
    ) -> Result<(), RpcError> {
        let from = params.get("fromCloud");
        if let Some(id) = from.and_then(|from| from.get("move")).and_then(Value::as_str) {
            return self.give_up_move(session, peer, id);
        }
        if from.and_then(Value::as_bool) != Some(true) {
            return Ok(());
        }
        let force = params.get("force").and_then(Value::as_bool) == Some(true);
        self.back_from_cloud(session, peer, force)
    }

    /// `_acpmux/wake {fromCloud: {move: ID}}`: the mover `peer` gives up its move `id`, whose pause
    /// failed or whose answer never came. Frees the chat of that move's mark, now or once a pause
    /// still under way would set it. A mark of another move, or of a thread, stays.
    fn give_up_move(&self, session: &Session, peer: SocketPeer, id: &str) -> Result<(), RpcError> {
        let its = |m: &Mover| m.move_id.as_deref() == Some(id) && peer == SocketPeer::Pid(m.pid);
        *session.given_up_move.lock().unwrap_or_else(|e| e.into_inner()) = Some(id.to_owned());
        if session.in_cloud().and_then(|mark| mark.mover).is_some_and(|m| its(&m)) {
            self.mark_in_cloud(session, None)?;
        }
        Ok(())
    }

    /// `_acpmux/wake {fromCloud: true}`: the chat runs here again. Refused while another process
    /// is moving it, unless `force`.
    pub(crate) fn back_from_cloud(
        &self,
        session: &Session,
        peer: SocketPeer,
        force: bool,
    ) -> Result<(), RpcError> {
        let Some(mark) = self.settle_in_cloud(session) else { return Ok(()) };
        let own = mark.mover.as_ref().is_some_and(|m| peer == SocketPeer::Pid(m.pid));
        if mark.moving() && !own && !force {
            return Err(refusal(session, &mark));
        }
        self.mark_in_cloud(session, None)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "in_cloud_tests.rs"]
mod tests;
