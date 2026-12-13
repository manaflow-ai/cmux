//! Claude desktop sessions and Codex desktop threads listed as chats (`claude_peers.rs`,
//! `codex_desktop.rs`; Leo, 2026-12-01: "acpmux/cmux should be able to see the desktop sessoins,
//! at least the top visible ones/recent ones", "for claude and codex and antigravity alike").
//! Unless `agents.desktopSessions.enabled` is false, each live Claude Code session the registry
//! lists with the desktop app's entrypoint (`claude-desktop`, and any
//! `agents.desktopBridge.entrypoints` names), and each live Codex thread the Codex desktop app
//! started (originator `codex_desktop`), gets a watched chat (`watch.rs`), so it shows in
//! `acpmux ls`, the cmux sidebar and the MCP tools. Each app is one [`DesktopApp`]: the folder
//! whose entries change when one of its sessions opens or closes, and its live sessions read
//! from the app's own plain record of them. An app with no such record on disk has none here.
//!
//! What takes a prompt (`bridge.rs`): a Codex thread, through Codex's own queue; a Claude Code
//! session that registered (`acpmux register`, the token Claude Code documents), and any other
//! listed one by the peer key, as a Claude CLI session's `SendMessage` reaches it (Leo,
//! 2026-12-01: "cuz you can defo recieve messages from claude cli sessions. why cant they
//! just/we just/acpmux/cmux just do that?"). Its name is the chat's own ([`name_of`]). A Claude
//! session neither reaches is view only and its row says so (tag `bridge.send=view-only`). A Claude desktop
//! chat and a Codex desktop chat so reach each other: each one's `acpmux send` to the other is
//! bound to its own bridged chat ([`Hub::stamp_bridged_sender`]) and delivered into the other app.
//!
//! The chat's provenance comes from the registry entry the session wrote itself: tags
//! `bridge=claude` (what clients read: replies go to the app), `origin=<entrypoint>`, `origin.pid`, `origin.version`; it is created as a script's, never as
//! the person's or an agent's. A Codex thread's come from its row in Codex's state database:
//! `bridge=codex`, `origin=<originator>`, `origin.version`. A session already shown by a chat (watched, adopted, or this
//! daemon's own harness) gets none.
//!
//! No polling (`desktop_watch.rs`): the loop waits for an entry of an app's folder to change (a
//! session opened or closed), for the settings file to change, or, only while a live session
//! could not be listed yet (no transcript before its first turn, which rewrites its entry in
//! place and changes no folder entry), for a retry that backs off from 2 s to a minute. It used
//! to stat both folders every 2 s while on. A wake reads a folder only when its modification
//! time changed, and of it only the entries whose process runs (Claude) or whose lock is held
//! (Codex), so its cost follows the live sessions, not the thousands of stale entries a busy
//! machine keeps. While listing is off it watches nothing and waits for the settings watch
//! (`settings_watch.rs`). It ends when the daemon shuts down.

#[path = "desktop_watch.rs"]
mod desktop_watch;

use super::Hub;
use crate::adopt::HarnessHomes;
use crate::claude_peers::Peer;
use crate::codex_desktop::Thread;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::{Arc, Weak};
use std::time::{Duration, SystemTime};

/// How long the loop waits for the daemon's start to settle, and the first retry of a live
/// session that could not be listed yet.
const SCAN: Duration = Duration::from_secs(2);
/// The longest wait between retries of a live session that cannot be listed yet.
const RETRY_MAX: Duration = Duration::from_secs(60);
/// How long a burst of folder events gathers before one scan.
const SETTLE: Duration = Duration::from_millis(250);

/// One live session of a desktop app, as the app's own record names it.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Row {
    pub(super) harness: &'static str,
    pub(super) agent_session_id: String,
    pub(super) cwd: Option<PathBuf>,
    /// Its name, and what follows it when another chat has that name.
    pub(super) base: String,
    pub(super) suffix: String,
    pub(super) tags: Value,
}

impl Row {
    fn listing(&self) -> Listing<'_> {
        Listing {
            harness: self.harness,
            agent_session_id: &self.agent_session_id,
            cwd: self.cwd.clone(),
            base: &self.base,
            suffix: &self.suffix,
            tags: self.tags.clone(),
        }
    }
}

/// A desktop agent app whose live sessions are listed as chats. It reads only the app's own
/// plain record of them (never a credential, a token or a keychain) and writes nothing there.
pub(super) trait DesktopApp: Send + Sync {
    /// The app, as the log names it.
    fn name(&self) -> &'static str;
    /// The folder whose entries change when one of its sessions opens or closes.
    fn folder(&self, homes: &HarnessHomes) -> PathBuf;
    /// Its live sessions that `listed` (the entrypoints or originators the settings list) names.
    /// `peer_key`: a Claude session takes prompts unregistered ([`crate::claude_peers::delivers`]).
    /// Also reports an incomplete live record that needs retrying without a filesystem event.
    /// Blocking: it reads the app's files.
    fn scan(&self, homes: &HarnessHomes, listed: &[String], peer_key: bool) -> (Vec<Row>, bool);

    #[cfg(test)]
    fn live(&self, homes: &HarnessHomes, listed: &[String], peer_key: bool) -> Vec<Row> {
        self.scan(homes, listed, peer_key).0
    }
}

/// The Claude desktop app's Code sessions: Claude Code's session registry (`claude_peers.rs`).
pub(super) struct ClaudeDesktop;

impl DesktopApp for ClaudeDesktop {
    fn name(&self) -> &'static str {
        "Claude"
    }

    fn folder(&self, homes: &HarnessHomes) -> PathBuf {
        crate::claude_peers::registry(&homes.claude)
    }

    fn scan(&self, homes: &HarnessHomes, listed: &[String], peer_key: bool) -> (Vec<Row>, bool) {
        let (peers, pending) = crate::claude_peers::scan(&homes.claude);
        let rows = peers
            .into_iter()
            .filter(|p| p.entrypoint.as_ref().is_some_and(|e| listed.contains(e)))
            .map(|peer| {
                let mut tags = tags_of(&peer);
                // Unregistered and no peer-key delivery: nothing acpmux may use reaches it.
                if let (false, Some(map)) = (peer_key, tags.as_object_mut()) {
                    map.insert(
                        crate::claude_peers::SEND_TAG.to_owned(),
                        json!(crate::claude_peers::VIEW_ONLY),
                    );
                }
                Row {
                    harness: "claude",
                    base: name_of(&peer),
                    suffix: peer.pid.to_string(),
                    agent_session_id: peer.session_id,
                    cwd: peer.cwd,
                    tags,
                }
            })
            .collect();
        (rows, pending)
    }
}

/// The Codex desktop app's threads: Codex's writer locks and state database
/// (`codex_desktop.rs`). They take prompts through Codex's own queue, so none is view only.
pub(super) struct CodexDesktop;

impl DesktopApp for CodexDesktop {
    fn name(&self) -> &'static str {
        "Codex"
    }

    fn folder(&self, homes: &HarnessHomes) -> PathBuf {
        crate::codex_desktop::lock_dir(&homes.codex)
    }

    fn scan(&self, homes: &HarnessHomes, listed: &[String], _peer_key: bool) -> (Vec<Row>, bool) {
        let (threads, pending) = crate::codex_desktop::scan(&homes.codex, listed);
        let rows = threads
            .into_iter()
            .map(|thread| Row {
                harness: "codex",
                base: codex_name_of(&thread),
                suffix: thread.id.chars().take(8).collect(),
                tags: codex_tags_of(&thread),
                agent_session_id: thread.id,
                cwd: thread.cwd,
            })
            .collect();
        (rows, pending)
    }
}

/// Every app listed here: the two whose live sessions write a transcript acpmux can follow
/// (`watch.rs`). An app that keeps only a record of its conversations (titles, folders, times)
/// and no transcript a watch reads is rows for the chat index (`cmux-chat-index` adapters), not
/// a watched chat.
pub(super) static APPS: [&dyn DesktopApp; APP_COUNT] = [&ClaudeDesktop, &CodexDesktop];
const APP_COUNT: usize = 2;

/// Events queued while a retry or settings read was in flight still invalidate cached folders.
/// Directory mtimes alone cannot reveal an in-place registry write.
fn take_desktop_wakes(
    wake: &mut tokio::sync::mpsc::Receiver<()>,
    seen: &mut [Option<SystemTime>; APP_COUNT],
) {
    while wake.try_recv().is_ok() {
        *seen = [None; APP_COUNT];
    }
}

impl Hub {
    /// Lists live desktop sessions as watched chats until the daemon shuts down.
    pub async fn desktop_bridge_loop(hub: Weak<Hub>) {
        let mut seen: [Option<SystemTime>; APP_COUNT] = [None; APP_COUNT];
        let Some(mut settings) = hub.upgrade().map(|h| h.settings_changes.subscribe()) else {
            return;
        };
        let (signal, mut wake) = super::harness_watch::wake_slot();
        let mut watch = desktop_watch::DesktopWatch::new(signal);
        let mut was_on = false;
        let mut retry = SCAN;
        let mut since_revive: u32 = 0;
        loop {
            let Some(h) = hub.upgrade() else { return };
            if h.shutting_down() {
                return;
            }
            // Marked seen before the read: a change after it ends the wait below at once. A
            // changed file may list other apps, or reach a session it did not: every folder is
            // read again.
            if settings.has_changed().unwrap_or(false) {
                seen = [None; APP_COUNT];
                // Only consume a version after invalidating: an update after a false
                // has_changed() must remain unseen so the wait below still observes it.
                settings.borrow_and_update();
            }
            let on = tokio::task::spawn_blocking(crate::claude_peers::listing_enabled)
                .await
                .unwrap_or(false);
            if on != was_on {
                was_on = on;
                tracing::info!("desktop bridge: {}", if on { "on" } else { "off" });
            }
            if !on {
                seen = [None; APP_COUNT];
                watch.stop();
                drop(h);
                // No timer and no watch while off: the next settings file change, or the hub's end.
                if settings.changed().await.is_err() {
                    return;
                }
                continue;
            }
            if !h.startup_settled() {
                seen = [None; APP_COUNT];
                drop(h);
                tokio::time::sleep(SCAN).await;
                continue;
            }
            let homes = h.harness_homes();
            // Armed before the scan, and the wakes so far dropped: a change after this point
            // ends the wait below.
            watch.follow(&APPS.map(|app| app.folder(&homes)));
            take_desktop_wakes(&mut wake, &mut seen);
            let mut pending = false;
            for (app, seen) in APPS.iter().copied().zip(seen.iter_mut()) {
                pending |= h.scan_desktop_app(app, &homes, seen).await;
            }
            since_revive = since_revive.saturating_add(1);
            if since_revive >= super::live_chat::REVIVE_EVERY_SCANS {
                let claude = homes.claude.clone();
                let live = tokio::task::spawn_blocking(move || crate::claude_peers::live(&claude))
                    .await
                    .unwrap_or_default();
                h.revive_live_chats(&live);
                since_revive = 0;
            }
            drop(h);
            if !pending {
                retry = SCAN;
            }
            tokio::select! {
                woke = wake.recv() => {
                    if woke.is_none() {
                        return;
                    }
                    // In-place file writes need not change the containing directory's mtime.
                    seen = [None; APP_COUNT];
                    tokio::time::sleep(SETTLE).await;
                }
                changed = settings.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    // changed() already marks the version seen; has_changed() above cannot
                    // invalidate these caches on the next iteration.
                    seen = [None; APP_COUNT];
                }
                () = tokio::time::sleep(retry), if pending => {
                    retry = (retry * 2).min(RETRY_MAX);
                }
            }
        }
    }

    /// Lists `app`'s live sessions, when its folder changed since `seen`. True when one could
    /// not be listed yet (no transcript or rollout before its first turn): `seen` is then left
    /// unset, so the retry reads the folder again.
    async fn scan_desktop_app(
        self: &Arc<Self>,
        app: &'static dyn DesktopApp,
        homes: &HarnessHomes,
        seen: &mut Option<SystemTime>,
    ) -> bool {
        // No folder: the app has no session (or is not installed).
        let Ok(modified) = std::fs::metadata(app.folder(homes)).and_then(|m| m.modified()) else {
            *seen = None;
            return false;
        };
        if *seen == Some(modified) {
            return false;
        }
        *seen = Some(modified);
        let (rows, mut pending) = tokio::task::spawn_blocking({
            let homes = homes.clone();
            move || {
                let listed = crate::claude_peers::listed_entrypoints();
                app.scan(&homes, &listed, crate::claude_peers::delivers())
            }
        })
        .await
        .unwrap_or_else(|_| (Vec::new(), true));
        if pending {
            *seen = None;
        }
        for row in rows {
            if let Err(e) = self.list_bridged(row.listing()).await {
                *seen = None;
                pending = true;
                tracing::debug!(
                    "desktop bridge: {} session {} not listed yet: {e}",
                    app.name(),
                    row.agent_session_id
                );
            }
        }
        pending
    }

    /// A watched chat for `listing`'s conversation, created as a script's, unless a chat (watched,
    /// adopted, or this daemon's own harness) already shows it.
    async fn list_bridged(self: &Arc<Self>, listing: Listing<'_>) -> Result<(), String> {
        self.list_bridged_session(listing).await.map(drop)
    }

    /// [`Self::list_bridged`], answering with the chat it made (`None`: a chat shows it already).
    pub(super) async fn list_bridged_session(
        self: &Arc<Self>,
        listing: Listing<'_>,
    ) -> Result<Option<Arc<super::Session>>, String> {
        let stores = super::adoption::store_families(&*self.config.read().await);
        let (shown, name) = {
            let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let shown = super::adoption::adopted_in(
                &sessions,
                &stores,
                listing.harness,
                listing.agent_session_id,
            );
            let taken = |n: &str| sessions.values().any(|s| s.read_meta(|m| m.name == n));
            (shown, unique_name(listing.base, listing.suffix, taken))
        };
        // The listed process runs the conversation: its chat reads disconnected once it exits
        // (`app_exit.rs`), a new process (a restarted app) included.
        let pid =
            listing.tags.get("origin.pid").and_then(Value::as_str).and_then(|p| p.parse().ok());
        if let Some(shown) = shown {
            self.follow_app(&shown, pid);
            self.refresh_send_tag(&shown, &listing);
            return Ok(None);
        }
        let req = super::NewRequest {
            harness: Some(listing.harness.to_owned()),
            name: Some(name),
            cwd: listing.cwd,
            adopt: Some(crate::adopt::AdoptRequest {
                harness: Some(listing.harness.to_owned()),
                agent_session_id: listing.agent_session_id.to_owned(),
                if_live: crate::adopt::IfLive::Refuse,
                cwd_map: Vec::new(),
                watch: true,
                ends_terminal: None,
            }),
            created_by: Some(crate::store::CreatedBy {
                kind: crate::store::CreatorKind::Script,
                workspace: None,
                session: None,
                by: None,
                via: None,
            }),
            ..Default::default()
        };
        let session = self.new_session(req).await.map_err(|e| e.message)?;
        self.set_tags(&session, listing.tags.as_object(), &[], None);
        self.follow_app(&session, pid);
        Ok(Some(session))
    }
}

impl Hub {
    /// Keeps a listed chat's `bridge.send` tag true to the settings as they are now: set while
    /// nothing reaches the session (`listing` says view only), gone once peer-key delivery is
    /// on or the session registered. Only a chat the bridge listed for this app carries it.
    fn refresh_send_tag(&self, shown: &super::Session, listing: &Listing<'_>) {
        let tag = crate::claude_peers::SEND_TAG;
        let (bridged, now) = shown.read_meta(|m| {
            let bridged = m.watching.is_some()
                && m.tags.get("bridge").is_some_and(|t| t.value == listing.harness);
            (bridged, m.tags.get(tag).map(|t| t.value.clone()))
        });
        if !bridged {
            return;
        }
        let want = listing
            .tags
            .get(tag)
            .and_then(Value::as_str)
            .filter(|_| !super::register::is_registered(shown));
        match want {
            Some(value) if now.as_deref() != Some(value) => {
                let mut set = serde_json::Map::new();
                set.insert(tag.to_owned(), json!(value));
                self.set_tags(shown, Some(&set), &[], None);
            }
            None if now.is_some() => self.set_tags(shown, None, &[tag.to_owned()], None),
            _ => {}
        }
    }
}

/// One conversation the bridge lists as a watched chat.
pub(super) struct Listing<'a> {
    pub(super) harness: &'static str,
    pub(super) agent_session_id: &'a str,
    pub(super) cwd: Option<std::path::PathBuf>,
    /// Its name, and what follows it when another chat has that name.
    pub(super) base: &'a str,
    pub(super) suffix: &'a str,
    pub(super) tags: Value,
}

/// Where the daemon carries the bridged chat a send came from (`_meta.acpmux`), from the request
/// path through the outbox to the prompt's provenance (`server/requests.rs`). Never taken from a
/// client: [`Hub::stamp_bridged_sender`] drops one any connection but the outbox sent.
pub const BRIDGED_KEY: &str = "bridgedSender";

/// The bridged chat a prompt's params name ([`BRIDGED_KEY`]), as the daemon stamped it.
pub fn bridged_sender(params: &Value) -> Option<&str> {
    params.pointer("/_meta/acpmux")?.get(BRIDGED_KEY)?.as_str()
}

impl Hub {
    /// A desktop chat's own send, bound to its bridged chat: `acpmux send` run from a Claude
    /// desktop session's shell proves no acpmux session (it has no caller token), so it would
    /// read as a self-declared, unauthenticated label nothing can answer. When the unix socket
    /// peer's ancestry (the kernel's pids, `sender_harness::ancestors`) holds the live Claude
    /// Code process the registry lists for a chat the bridge made (tag `bridge=claude`, its
    /// session id, an entrypoint the setting lists), the send is that chat's: its inbox thread
    /// names the chat, and `inbox_reply` or `acpmux send` to it goes back into the app
    /// (`bridge.rs`). The registry and the tag alone prove nothing; only the pid the kernel
    /// reports for the connection does, as for the caller token's process tree.
    ///
    /// A Codex desktop thread's shell is bound the same way to the chat the bridge made for the
    /// thread (tag `bridge=codex`): the ancestry holds a process the thread's Codex started for
    /// it, by the environment Codex gave it (`codex_desktop::thread_in`), and the thread is live
    /// with an originator the setting lists. One Codex runs many threads, so its pid alone would
    /// name none of them.
    ///
    /// `peer_pid` is the connection's (`sender_harness::check_trust`); `outbox` is the daemon's
    /// own outbox delivering a send it bound on arrival, the one connection whose stamp is kept.
    /// Nothing is read while the bridge is off or lists no chat.
    pub(crate) async fn stamp_bridged_sender(
        &self,
        prompt: &mut Value,
        peer_pid: Option<u32>,
        outbox: bool,
        proven_caller: bool,
    ) {
        let Some(mux) = prompt.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) else {
            return;
        };
        if !outbox {
            mux.remove(BRIDGED_KEY);
        }
        let Some(pid) = peer_pid.filter(|_| !proven_caller) else { return };
        let mut registered: Vec<String> = Vec::new();
        let (claude, codex): (Vec<(String, String)>, Vec<(String, String)>) = {
            let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            // Read each chat's three fields in place: copying every meta made a prompt cost
            // grow with the number of chats, under the lock every `resolve` waits on.
            let chats = sessions.values().filter_map(|s| {
                let (family, native) = s.read_meta(|meta| {
                    let family = &meta.watching.as_ref()?.family;
                    meta.tags.get("bridge").filter(|t| &t.value == family)?;
                    Some((family.clone(), meta.agent_session_id.clone()))
                })?;
                if super::register::is_registered(s) {
                    registered.push(s.id.clone());
                }
                Some((family, (s.id.clone(), native?)))
            });
            let (claude, codex): (Vec<_>, Vec<_>) = chats
                .filter(|(family, _)| family == "claude" || family == "codex")
                .partition(|(family, _)| family == "claude");
            let chats = |all: Vec<(String, (String, String))>| all.into_iter().map(|(_, c)| c);
            (chats(claude).collect(), chats(codex).collect())
        };
        if claude.is_empty() && codex.is_empty() {
            return;
        }
        let homes = self.harness_homes.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let found = crate::stamp_pool::run(move || {
            // A registered chat (`register.rs`) is bound whatever the setting says; with the
            // setting off, only registered chats are.
            let on = crate::claude_peers::listing_enabled();
            let (claude, codex): (Vec<_>, Vec<_>) = if on {
                (claude, codex)
            } else {
                let mine = |c: &(String, String)| registered.contains(&c.0);
                (
                    claude.into_iter().filter(mine).collect(),
                    codex.into_iter().filter(mine).collect(),
                )
            };
            if claude.is_empty() && codex.is_empty() {
                return None;
            }
            let ancestry = crate::sender_harness::ancestors(pid);
            let listed = crate::claude_peers::listed_entrypoints();
            if !claude.is_empty() {
                let live = crate::claude_peers::live(&homes.claude);
                // A registered chat binds only the process its registration recorded (pid,
                // inbox, start: `claude_peers::token_for`), when it is its conversation's only
                // live claimant; any entry may name a registered chat's session id.
                let acpmux_home = crate::config::home();
                let registered_by = |id: &str, peer: &Peer| {
                    registered.iter().any(|r| r == id)
                        && crate::claude_peers::sole_claimant(peer, &live)
                        && crate::claude_peers::token_for(
                            &acpmux_home,
                            id,
                            peer,
                            crate::claude_peers::started_at(&homes.claude, peer.pid),
                        )
                        .is_some()
                };
                if let Some(id) =
                    bound_chat(&ancestry, &claude, &live, &listed, &registered, registered_by)
                {
                    return Some(id);
                }
            }
            if codex.is_empty() {
                return None;
            }
            let thread = crate::codex_desktop::sender_thread(&ancestry)?;
            let (id, _) = codex.iter().find(|(_, sid)| *sid == thread)?;
            crate::codex_desktop::find(&homes.codex, &thread, &listed).map(|_| id.clone())
        })
        .await
        .flatten();
        if let (Some(id), Some(mux)) =
            (found, prompt.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut))
        {
            mux.insert(BRIDGED_KEY.into(), json!(id));
        }
    }
}

/// The chat (of `chats`, `(chat id, Claude session id)`) whose live registry entry (`live`) has
/// a pid in `ancestry` and an entrypoint in `listed`; a chat of `registered` only by the process
/// its registration recorded (`registered_by`, `register.rs`), whatever the entrypoint. The nearest
/// ancestor wins: a Claude Code run inside another's shell is its own sender.
fn bound_chat(
    ancestry: &[u32],
    chats: &[(String, String)],
    live: &[Peer],
    listed: &[String],
    registered: &[String],
    registered_by: impl Fn(&str, &Peer) -> bool,
) -> Option<String> {
    ancestry.iter().find_map(|pid| {
        let peer = live.iter().find(|p| p.pid == *pid)?;
        let (id, _) = chats.iter().find(|(_, sid)| *sid == peer.session_id)?;
        // A registered chat binds only the process its registration recorded: an entrypoint the
        // setting lists is anyone's to write, so it never stands in for that proof.
        let bound = if registered.iter().any(|r| r == id) {
            registered_by(id, peer)
        } else {
            peer.entrypoint.as_ref().is_some_and(|e| listed.contains(e))
        };
        bound.then(|| id.clone())
    })
}

/// The chat's name: the session's own, else the app and the folder it works in.
fn name_of(peer: &Peer) -> String {
    if let Some(name) = peer.name.as_deref().filter(|n| !n.trim().is_empty()) {
        return name.to_owned();
    }
    let folder = peer
        .cwd
        .as_deref()
        .and_then(|c| c.file_name())
        .map(|f| f.to_string_lossy().into_owned())
        .unwrap_or_else(|| "chat".to_owned());
    format!("desktop {folder}")
}

/// A Codex thread's chat name: the one the person gave it, else the app and its folder.
fn codex_name_of(thread: &Thread) -> String {
    if let Some(name) = thread.name.as_deref().filter(|n| !n.trim().is_empty()) {
        return name.to_owned();
    }
    let folder = thread
        .cwd
        .as_deref()
        .and_then(|c| c.file_name())
        .map(|f| f.to_string_lossy().into_owned())
        .unwrap_or_else(|| "chat".to_owned());
    format!("codex {folder}")
}

/// `name`, with `suffix` (the app's pid, a thread id's start) after it when another chat has
/// that name already (two desktop sessions in one folder, or a chat named like the session),
/// and a count after that while that is taken too, so each is addressed alone.
fn unique_name(name: &str, suffix: &str, taken: impl Fn(&str) -> bool) -> String {
    if !taken(name) {
        return name.to_owned();
    }
    let with_pid = format!("{name} ({suffix})");
    (1..)
        .map(|n| if n == 1 { with_pid.clone() } else { format!("{with_pid} {n}") })
        .find(|n| !taken(n))
        .unwrap_or(with_pid)
}

/// Provenance tags, from the registry entry the session wrote.
pub(super) fn tags_of(peer: &Peer) -> Value {
    let mut tags = json!({
        "bridge": "claude",
        "origin": peer.entrypoint.as_deref().unwrap_or("claude"),
        "origin.pid": peer.pid.to_string(),
    });
    if let (Some(v), Some(map)) = (peer.version.as_deref(), tags.as_object_mut()) {
        map.insert("origin.version".to_owned(), json!(v));
    }
    tags
}

/// A Codex thread's provenance tags, from the row Codex wrote.
pub(super) fn codex_tags_of(thread: &Thread) -> Value {
    let mut tags = json!({"bridge": "codex", "origin": thread.originator});
    if let (Some(v), Some(map)) = (thread.version.as_deref(), tags.as_object_mut()) {
        map.insert("origin.version".to_owned(), json!(v));
    }
    tags
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "desktop_bridge_tests.rs"]
mod tests;
