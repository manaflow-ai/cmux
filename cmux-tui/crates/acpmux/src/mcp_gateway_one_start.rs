//! One server start per launch shape, however many chats start at once.
//!
//! A new chat's harness asks `initialize` and `tools/list` before anything else, and the gateway
//! answers them from another chat's answers when the two chats' launches have one shape
//! ([`Shared`]). Two things kept that from holding in a large session (2026-12-06, 1,484
//! workspaces, about 200 chats restarted together: 86 `cmux mcp serve` processes, 1.1 GB, none of
//! them ever asked for a tool call):
//!
//! - The shape held the chat's folder. Chats are one per folder (a workspace, a worktree), so no
//!   two had one shape: of that Mac's 400 newest launches, each differed from the next only by
//!   its secrets and its folder, and 176 Codex chats in 171 folders had kept the same answers,
//!   byte for byte. `cmux mcp serve` keys its own stored list by its build, the chat's other
//!   servers and its client, never by a folder (cmux-tui `cli/mcp/exec_listing.rs`), so the
//!   folder decides no start answer. [`Chat::shape`] leaves it out. A call still starts the
//!   chat's own server in the chat's own folder.
//! - An answer was shared only once a server had given it, so chats that started together each
//!   found none and each started a server, which then stayed for [`IDLE_STOP`]. Now the first
//!   chat to ask a start question leads ([`Lead`]) and the others of its shape wait for its
//!   answer ([`Chat::one_start`]); a new chat starts no server ahead of its harness while
//!   another chat of its shape just did ([`Chat::prestart_covered`]).
//!
//! So N chats that start together hold as many servers as they have shapes and clients, not N.

use super::*;

/// The start questions being asked of a server now, and the shapes a server was just started
/// ahead of its harness for.
#[derive(Default)]
pub(super) struct Starts {
    /// By shape, method and what was asked: closed when its leader is done.
    asking: Mutex<HashMap<String, watch::Receiver<()>>>,
    /// By shape: when a chat's server last started ahead of its harness ([`Gateway::prestart`]).
    ahead: Mutex<HashMap<String, Instant>>,
}

/// The chat whose server answers a start question for every chat of its shape. Held until that
/// answer is shared (or the ask ended without one): dropping it lets the others go on.
pub(super) struct Lead {
    key: String,
    shared: Arc<Shared>,
    _done: watch::Sender<()>,
}

impl Drop for Lead {
    fn drop(&mut self) {
        // Out of the list before `_done` closes: a chat woken by it never follows this lead again.
        let mut asking = self.shared.starts.asking.lock().unwrap_or_else(PoisonError::into_inner);
        asking.remove(&self.key);
    }
}

impl Chat {
    /// Its launch with its session id, its secrets and its folder taken out, and the binary's
    /// [`stamp`]: chats of one shape start the same server but for the session and the folder
    /// ([`Shared`]), and neither decides a start answer (this module's note).
    pub(super) fn shape(&self, launch: &Launch) -> String {
        let folderless = Launch { cwd: None, ..launch.clone() };
        let mut text = serde_json::to_string(&folderless).unwrap_or_default();
        // Each chat's own secrets: equal launches differ only by them and by the session id.
        for secret in launch_secrets(launch, &self.id) {
            text = text.replace(&secret, TOKEN_MARK);
        }
        let shape = if self.id.is_empty() { text } else { text.replace(&self.id, SESSION_MARK) };
        format!("{}\n{shape}", stamp(launch))
    }

    /// The answer to the harness's start question `method` asked with `params`, from what the
    /// chat kept or another chat of its shape was answered ([`Chat::start_answer`]). With none,
    /// and another chat of its shape asking a server the same now, it waits for that answer (at
    /// most [`START_TIMEOUT`], once). `Err`: its own server answers, as the lead of its shape
    /// when it holds one.
    pub(super) async fn one_start(
        &self,
        method: &str,
        params: &Value,
    ) -> Result<Value, Option<Lead>> {
        if let Some(result) = self.start_answer(method, params) {
            return Ok(result);
        }
        let launch = self.kept.lock().unwrap_or_else(PoisonError::into_inner).launch.clone();
        let key = format!("{}\n{method}\n{}", self.shape(&launch), self.asked(method, params));
        let mut led = {
            let mut asking =
                self.shared.starts.asking.lock().unwrap_or_else(PoisonError::into_inner);
            match asking.get(&key) {
                Some(led) => led.clone(),
                None => {
                    let (done, led) = watch::channel(());
                    asking.insert(key.clone(), led);
                    return Err(Some(Lead { key, shared: self.shared.clone(), _done: done }));
                }
            }
        };
        // Closed when the lead is done, whatever its end. A lead with no answer to share (its
        // server failed, or its answer held a secret) leaves this chat to its own server, never
        // to wait behind the next one.
        let _ = tokio::time::timeout(START_TIMEOUT, led.changed()).await;
        self.start_answer(method, params).ok_or(None)
    }

    /// Whether another chat of this chat's shape started its server ahead of its harness within
    /// the time a start is given ([`START_TIMEOUT`]): that chat's harness is about to ask for the
    /// shape, so this one starts nothing ahead. Without one, this chat is the shape's.
    pub(super) fn prestart_covered(&self) -> bool {
        let launch = self.kept.lock().unwrap_or_else(PoisonError::into_inner).launch.clone();
        let shape = self.shape(&launch);
        let mut ahead = self.shared.starts.ahead.lock().unwrap_or_else(PoisonError::into_inner);
        ahead.retain(|_, at| at.elapsed() < START_TIMEOUT);
        if ahead.contains_key(&shape) {
            return true;
        }
        ahead.insert(shape, Instant::now());
        false
    }
}
