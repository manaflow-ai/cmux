//! Sign-ins and sign-outs made outside cmux (`claude auth login` in a terminal, `codex logout`,
//! `gh auth login`, an `opencode auth login`), pushed as `_acpmux/accounts_changed` like the ones
//! made here, so the composer and the new tab page follow them with no polling.
//!
//! One watch over the files each account's sign-in lives in ([`credential_files`]): the CLI's own
//! store for each built-in login (`agent_login::Cli::store`), each account route's home, and gh's
//! `hosts.yml`. macOS: `named_files_watch` (kqueue on each file and its folder, so a file saved by
//! rename or made later is seen). Linux: `quiet_dirs` (inotify, changes only). Elsewhere: none.
//! No timers: the task sleeps until the watch or a lifecycle change here wakes it ([`wake`]),
//! reads each account's sign-in again ([`snapshot`]: a few small files; gh only when its own file
//! changed) and records what changed and was not this daemon's own doing ([`external_changes`]).
//! The watch is made again only when the set of files changes (an account added or removed).

use std::collections::{BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, Weak};

use serde_json::Value;
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};

use super::{Agent, accounts, cli, field, flag, github_rows, own_sign_in};
use crate::account_lifecycle::{self as life, Event, Registry, State};
use crate::hub::Hub;

/// What the watch saw of each account, by id: its family and whether its files say signed in.
pub type Seen = HashMap<String, (String, bool)>;

/// The accounts whose files changed between `before` and `now`, as `(id, family, signed_in)`,
/// sorted. Left out: an account that is new or gone (an add or a removal records itself), one a
/// sign-in here is running for (`running`: its finish records it), and one the lifecycle already
/// has in that state (`known`: this daemon's own sign-in or sign-out, seen after it recorded it).
pub fn external_changes(
    before: &Seen,
    now: &Seen,
    known: &dyn Fn(&str) -> Option<bool>,
    running: &dyn Fn(&str) -> bool,
) -> Vec<(String, String, bool)> {
    let mut out: Vec<(String, String, bool)> = now
        .iter()
        .filter_map(|(id, (family, signed_in))| {
            let (_, was) = before.get(id)?;
            if was == signed_in || running(id) || known(id) == Some(*signed_in) {
                return None;
            }
            Some((id.clone(), family.clone(), *signed_in))
        })
        .collect();
    out.sort();
    out
}

/// The files `family`'s sign-in lives in under `store` (its CLI's store, or an account's home),
/// read as `server/accounts.rs` and `agent_login::signed_in_at` read them.
pub fn credential_files(family: &str, store: &Path) -> Vec<PathBuf> {
    match family {
        "codex" | "opencode" => vec![store.join("auth.json")],
        "claude" => {
            let mut files = vec![store.join(".credentials.json"), store.join(".claude.json")];
            // The CLI's own login keeps `.claude.json` beside `~/.claude`, not in it.
            if store.file_name().is_some_and(|n| n == ".claude")
                && let Some(home) = store.parent()
            {
                files.push(home.join(".claude.json"));
            }
            files
        }
        "antigravity" => vec![
            store.join("antigravity-acp/acp_token.json"),
            store.join("antigravity-cli/antigravity-oauth-token"),
            store.join(".env"),
            store.join("settings.json"),
        ],
        "github" => vec![store.join("hosts.yml")],
        _ => Vec::new(),
    }
}

/// Whether a change of `changed` asks gh again (`gh auth status`, the one read here that runs a
/// program): only its own file, or a wake that names no file.
pub fn asks_github(changed: &[PathBuf]) -> bool {
    changed.is_empty() || changed.iter().any(|p| p.file_name().is_some_and(|n| n == "hosts.yml"))
}

const FAMILIES: [(&str, Agent); 5] = [
    ("codex", Agent::Codex),
    ("claude", Agent::Claude),
    ("antigravity", Agent::Antigravity),
    ("opencode", Agent::OpenCode),
    ("github", Agent::Github),
];

/// Each account's sign-in now, and the files to watch. `with_github`: ask gh, else keep the
/// GitHub accounts of `last`.
async fn snapshot(hub: &Arc<Hub>, with_github: bool, last: &Seen) -> (Seen, BTreeSet<PathBuf>) {
    let mut seen = Seen::new();
    let mut files = BTreeSet::new();
    for (family, agent) in FAMILIES {
        let Ok(found) = cli(hub, agent).await else { continue };
        let store = found.store(agent);
        if matches!(agent, Agent::Antigravity | Agent::OpenCode) {
            seen.insert(
                super::state::own_login_id(family),
                (family.to_owned(), own_sign_in(hub, &found, agent)),
            );
        }
        files.extend(credential_files(family, &store));
    }
    if let Some(base) = crate::route_shadow::codex_base() {
        files.extend(credential_files("codex", &base));
    }
    for row in accounts(hub).await.unwrap_or_default() {
        let (Some(id), Some(family)) = (field(&row, "id"), field(&row, "family")) else { continue };
        // An API key has no sign-in files.
        if flag(&row, "key") || row.get("kind").and_then(Value::as_str).is_some() {
            continue;
        }
        seen.insert(id.to_owned(), (family.to_owned(), flag(&row, "signedIn")));
        if let Some(home) = field(&row, "home") {
            files.extend(credential_files(family, Path::new(home)));
        }
    }
    if with_github {
        for row in github_rows(hub).await {
            if let Some(id) = field(&row, "id") {
                seen.insert(id.to_owned(), ("github".to_owned(), flag(&row, "signedIn")));
            }
        }
    } else {
        seen.extend(
            last.iter().filter(|(_, (f, _))| f == "github").map(|(k, v)| (k.clone(), v.clone())),
        );
    }
    (seen, files)
}

fn waker() -> &'static Mutex<Option<UnboundedSender<Vec<PathBuf>>>> {
    static WAKER: OnceLock<Mutex<Option<UnboundedSender<Vec<PathBuf>>>>> = OnceLock::new();
    WAKER.get_or_init(Default::default)
}

/// Reads every account again (a lifecycle change here may have added an account, whose files the
/// watch then follows too). Nothing when the watch is not running.
pub fn wake() {
    if let Some(tx) = waker().lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
        let _ = tx.send(Vec::new());
    }
}

/// The platform watch over `files`; each change sends the changed paths on `tx`.
struct Watch {
    #[cfg(target_os = "macos")]
    _named: crate::named_files_watch::NamedFilesWatch,
    #[cfg(target_os = "linux")]
    _dirs: crate::quiet_dirs::QuietDirs,
}

impl Watch {
    #[cfg(target_os = "macos")]
    fn start(files: &BTreeSet<PathBuf>, tx: UnboundedSender<Vec<PathBuf>>) -> Option<Self> {
        let named = crate::named_files_watch::NamedFilesWatch::start(
            files.iter().cloned().collect(),
            move |changed| tx.send(changed.to_vec()).is_err(),
        )?;
        Some(Self { _named: named })
    }

    #[cfg(target_os = "linux")]
    fn start(files: &BTreeSet<PathBuf>, tx: UnboundedSender<Vec<PathBuf>>) -> Option<Self> {
        let (events, received) = std::sync::mpsc::channel::<notify::Result<notify::Event>>();
        let targets =
            files.iter().cloned().map(crate::quiet_dirs::Target::File).collect::<Vec<_>>();
        let dirs = crate::quiet_dirs::QuietDirs::follow(events, "acpmux-account-watch", targets)
            .map_err(|e| tracing::warn!("account watch cannot start: {e}"))
            .ok()?;
        // Ends when the watch drops (its sender with it) or the task is gone.
        let _ = std::thread::Builder::new().name("acpmux-account-wake".into()).spawn(move || {
            for event in received {
                let paths = event.map(|e| e.paths).unwrap_or_default();
                if tx.send(paths).is_err() {
                    break;
                }
            }
        });
        Some(Self { _dirs: dirs })
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    fn start(_files: &BTreeSet<PathBuf>, _tx: UnboundedSender<Vec<PathBuf>>) -> Option<Self> {
        None
    }
}

/// Starts the watch, owned by the hub's scope. Call once, inside the runtime.
pub(crate) fn start(hub: &Arc<Hub>) {
    let weak = Arc::downgrade(hub);
    let _task = hub.scope.spawn_until_cancelled("account-watch", run(weak));
}

async fn run(hub: Weak<Hub>) {
    let (tx, mut rx) = unbounded_channel::<Vec<PathBuf>>();
    *waker().lock().unwrap_or_else(|e| e.into_inner()) = Some(tx.clone());
    let Some(first) = hub.upgrade() else { return };
    let (mut seen, mut files) = snapshot(&first, true, &Seen::new()).await;
    drop(first);
    let mut _watch = Watch::start(&files, tx.clone());
    while let Some(mut changed) = rx.recv().await {
        while let Ok(more) = rx.try_recv() {
            changed.extend(more);
        }
        let Some(hub) = hub.upgrade() else { break };
        let (now, now_files) = snapshot(&hub, asks_github(&changed), &seen).await;
        let registry = Registry::global();
        let marks = registry.marks();
        let at = life::now_ms();
        let running =
            |id: &str| life::effective(false, marks.get(id), at, None).state == State::SigningIn;
        let external = external_changes(&seen, &now, &|id| registry.files(id), &running);
        for (id, family, signed_in) in &external {
            let event = if *signed_in { Event::ExternalSignIn } else { Event::ExternalSignOut };
            tracing::info!(account = %id, family = %family, event = event.as_str(), "account changed outside cmux");
            super::state::note_quiet(&hub, id, family, event, *signed_in);
        }
        // Surfaces that follow `_acpmux/connections.changed` (Settings > Models and the composer's
        // model picker read their sign-ins from it) see the change too, with no change of theirs.
        if !external.is_empty() {
            crate::server::connections::announce_later(&hub);
        }
        seen = now;
        if now_files != files {
            files = now_files;
            _watch = Watch::start(&files, tx.clone());
        }
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "watch_tests.rs"]
mod tests;
