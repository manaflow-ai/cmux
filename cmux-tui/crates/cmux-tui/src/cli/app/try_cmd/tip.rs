//! `cmux app try tip`: lease one of a few always-running cmux copies at the latest tip, drive it over its
//! socket, give it back with `--drop`. Behind `CMUX_APP_TRY_TIP=1` (a new verb, default off).
//!
//! Leo (2026-11-29): "we should be aebl to have a few copies of cmux at latest tip where you can just try
//! random stuff out and you can literally just have that there and it just loads and it just works." And: "like
//! some persistent simulator in which changes can just ship onto them asap isntead of blah blah then you get to
//! start it angain then you get to NAH THAT".
//!
//! The pool is a folder (`pool.json` under one file lock, `leases.jsonl`, `updates.jsonl`) on a preview Mac.
//! Each slot is a side instance `tip-K` (scripts/cmux-next/side-instance.sh, a copy of the NIGHTLY with its own
//! bundle id, data, socket and daemon), launched parked and left running.
//!
//! - `cmux app try tip` takes the freshest idle slot, checks its socket answers, marks it leased and prints
//!   its socket (`cmux --app-socket SOCKET ...` drives it). Every lease appends its phase times.
//! - `cmux app try tip --drop [COPY]` gives it back: the slot is marked dirty and the keeper resets it.
//! - `cmux app try tip --keep [--size N] [--once]` is the keeper: it makes and launches missing slots, follows
//!   the signed nightly-live pointer, and swaps each new publication into every idle slot live (the copy's own
//!   `app try channel`: binaries swapped, daemon handed over, the app process kept). A leased slot takes the
//!   publication once it is dropped. Every swap appends publish time, applied time and whether the app
//!   relaunched, so `status` can say how stale a slot is and how many updates in a row needed no relaunch.
//! - `cmux app try tip --status` prints the slots, lease p95 and the update streak.
//!
//! The decisions (which slot, when it is stale, what a drop does) are pure functions over [`Pool`] and are
//! tested below; the side-instance and socket work sits behind [`Host`].

use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_process::Command as Process;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::super::super::{GlobalArgs, OutputMode};

/// The flag that turns the verb on.
pub(super) const FLAG_ENV: &str = "CMUX_APP_TRY_TIP";
/// The pool's folder, when not the default.
const DIR_ENV: &str = "CMUX_TIP_POOL_DIR";
/// The app each copy is made from, when not the installed nightly.
const FROM_ENV: &str = "CMUX_TIP_POOL_FROM";
/// Slots the keeper holds when `--size` names none.
pub(super) const DEFAULT_SIZE: usize = 3;
/// How often the keeper looks again.
const KEEP_EVERY: Duration = Duration::from_secs(20);
/// A lease never left alone for this long is taken back by the keeper (its holder died).
const LEASE_MAX_SECS: u64 = 4 * 3600;
/// How many lease and update records `status` reads back.
const HISTORY: usize = 200;

/// `cmux app try tip ...`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Action {
    Lease { holder: Option<String> },
    Drop { slot: Option<String> },
    Status,
    Keep { size: usize, once: bool },
}

/// Parses the words after `app try tip`.
pub(super) fn parse(words: &[String]) -> Result<Action, String> {
    let mut action = None::<&str>;
    let mut slot = None;
    let mut holder = None;
    let mut size = DEFAULT_SIZE;
    let mut once = false;
    let mut iter = words.iter();
    let set = |name: &'static str, action: &mut Option<&str>| {
        if action.is_some_and(|seen| seen != name) {
            return Err(format!("--{name} does not go with --{}", action.unwrap_or_default()));
        }
        *action = Some(name);
        Ok(())
    };
    while let Some(word) = iter.next() {
        match word.as_str() {
            "--drop" => set("drop", &mut action)?,
            "--status" | "status" => set("status", &mut action)?,
            "--keep" => set("keep", &mut action)?,
            "--once" => once = true,
            "--size" => {
                let value = iter.next().ok_or("--size takes a number")?;
                size = value.parse().map_err(|_| format!("--size {value}: not a number"))?;
                if size == 0 || size > 8 {
                    return Err("--size is 1 to 8".to_owned());
                }
            }
            "--as" => holder = Some(iter.next().ok_or("--as takes a name")?.clone()),
            other if other.starts_with('-') => return Err(format!("unexpected argument {other}")),
            other if slot.is_none() => slot = Some(other.to_owned()),
            other => return Err(format!("unexpected argument {other}")),
        }
    }
    let keep_only = once || size != DEFAULT_SIZE;
    match action {
        Some("drop") => Ok(Action::Drop { slot }),
        Some("keep") if slot.is_none() => Ok(Action::Keep { size, once }),
        Some("status") if slot.is_none() && !keep_only => Ok(Action::Status),
        None if slot.is_none() && !keep_only => Ok(Action::Lease { holder }),
        _ => Err("usage: cmux app try tip [--as NAME] | --drop [COPY] | --status | --keep [--size N] [--once]"
            .to_owned()),
    }
}

// ---------------------------------------------------------------- the pool state

/// Where a slot is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum State {
    /// Not made or not running: the keeper makes and launches it.
    Missing,
    /// Running at `commit`, nobody holds it.
    Idle,
    /// Someone holds it.
    Leased,
    /// Given back: its state is wiped before anyone else gets it.
    Dirty,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Slot {
    pub name: String,
    pub state: State,
    #[serde(default)]
    pub socket: Option<String>,
    /// The commit the running copy is at.
    #[serde(default)]
    pub commit: Option<String>,
    /// The publication (`committed_at` of the nightly-live pointer) the copy carries.
    #[serde(default)]
    pub publication: Option<u64>,
    #[serde(default)]
    pub holder: Option<String>,
    #[serde(default)]
    pub leased_at: Option<u64>,
    /// Launches since the slot was first made (1 is the first launch).
    #[serde(default)]
    pub launches: u64,
    /// Publications swapped in with the app kept running.
    #[serde(default)]
    pub live_swaps: u64,
}

impl Slot {
    fn new(name: String) -> Self {
        Self {
            name,
            state: State::Missing,
            socket: None,
            commit: None,
            publication: None,
            holder: None,
            leased_at: None,
            launches: 0,
            live_swaps: 0,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Pool {
    #[serde(default)]
    pub slots: Vec<Slot>,
    /// The newest publication the keeper has seen: `(committed_at, commit, published_at)`.
    #[serde(default)]
    pub newest: Option<(u64, String, u64)>,
}

pub(super) fn slot_name(index: usize) -> String {
    format!("tip-{}", index + 1)
}

impl Pool {
    /// Grows the pool to `size` slots (never shrinks a leased one away).
    pub(super) fn sized(&mut self, size: usize) {
        while self.slots.len() < size {
            let name = slot_name(self.slots.len());
            self.slots.push(Slot::new(name));
        }
    }

    /// The idle slot to lease: the one at the newest publication, first by name among equals.
    pub(super) fn pick(&self) -> Option<usize> {
        self.slots
            .iter()
            .enumerate()
            .filter(|(_, slot)| slot.state == State::Idle && slot.socket.is_some())
            .max_by(|(ai, a), (bi, b)| a.publication.cmp(&b.publication).then(bi.cmp(ai)))
            .map(|(index, _)| index)
    }

    /// The slot `--drop` names, else the only leased one (or the one `holder` holds).
    pub(super) fn to_drop(
        &self,
        named: Option<&str>,
        holder: Option<&str>,
    ) -> Result<usize, String> {
        if let Some(name) = named {
            return self
                .slots
                .iter()
                .position(|slot| slot.name == name)
                .ok_or_else(|| format!("no copy {name} in the pool"));
        }
        let leased: Vec<usize> = (0..self.slots.len())
            .filter(|&index| {
                self.slots.get(index).is_some_and(|slot| {
                    slot.state == State::Leased
                        && (holder.is_none() || slot.holder.as_deref() == holder)
                })
            })
            .collect();
        match leased.as_slice() {
            [one] => Ok(*one),
            [] => Err("no copy is leased".to_owned()),
            _ => Err("more than one copy is leased: name it (`--drop tip-N`)".to_owned()),
        }
    }

    /// Idle slots that do not carry the newest publication.
    pub(super) fn behind(&self) -> Vec<usize> {
        let Some((newest, _, _)) = &self.newest else { return Vec::new() };
        self.slots
            .iter()
            .enumerate()
            .filter(|(_, slot)| {
                slot.state == State::Idle && slot.publication.is_none_or(|at| at < *newest)
            })
            .map(|(index, _)| index)
            .collect()
    }

    /// Leases older than [`LEASE_MAX_SECS`]: their holder is gone.
    pub(super) fn abandoned(&self, now: u64) -> Vec<usize> {
        self.slots
            .iter()
            .enumerate()
            .filter(|(_, slot)| {
                slot.state == State::Leased
                    && slot.leased_at.is_some_and(|at| now.saturating_sub(at) > LEASE_MAX_SECS)
            })
            .map(|(index, _)| index)
            .collect()
    }
}

/// p95 of `values` (nearest rank), `None` when empty.
pub(super) fn p95(values: &[u64]) -> Option<u64> {
    if values.is_empty() {
        return None;
    }
    let mut sorted = values.to_vec();
    sorted.sort_unstable();
    let rank = (sorted.len() * 95).div_ceil(100).max(1);
    sorted.get(rank - 1).copied()
}

/// How many update records in a row, newest first, kept the app running.
pub(super) fn no_relaunch_streak(updates: &[Value]) -> usize {
    updates
        .iter()
        .rev()
        .take_while(|update| update.get("relaunched").and_then(Value::as_bool) == Some(false))
        .count()
}

// ---------------------------------------------------------------- the host

/// The side-instance and socket work.
pub(super) trait Host {
    /// Makes (or remakes, wiping its state) slot `name` from the golden copy and launches it parked; its socket.
    fn launch(&self, name: &str) -> Result<String, String>;
    /// The commit the slot's app is at.
    fn commit(&self, name: &str) -> Option<String>;
    /// Swaps the nightly-live publication into the running slot; `true` when the app process was kept.
    fn swap(&self, name: &str) -> Result<bool, String>;
    /// Whether the slot's socket accepts a connection.
    fn answers(&self, socket: &str) -> bool;
    /// Whether the slot's app is running.
    fn running(&self, name: &str) -> bool;
    /// Wipes what a holder left in the running app (its workspaces, so their tabs, chats and terminals) and keeps
    /// the process; the Home workspace stays, as a close never takes it.
    fn reset(&self, name: &str) -> Result<(), String>;
    /// The newest signed publication: `(committed_at, commit, published_at)`.
    fn newest(&self) -> Result<(u64, String, u64), String>;
}

/// Every workspace id (`ws_...`) in a `workspace list` reply.
pub(super) fn workspace_ids(value: &Value, ids: &mut Vec<String>) {
    match value {
        Value::Array(items) => items.iter().for_each(|item| workspace_ids(item, ids)),
        Value::Object(map) => {
            if let Some(Value::String(id)) = map.get("id")
                && id.starts_with("ws_")
                && !ids.contains(id)
            {
                ids.push(id.clone());
            }
            map.values().for_each(|item| workspace_ids(item, ids));
        }
        _ => {}
    }
}

/// The real host: side-instance.sh from a cmux checkout, the NIGHTLY as the golden copy.
pub(super) struct SideHost {
    pub engine: PathBuf,
    pub from: PathBuf,
}

impl SideHost {
    fn side(&self, args: &[&str]) -> Result<String, String> {
        let output = Process::new("bash")
            .arg(&self.engine)
            .args(args)
            .output()
            .map_err(|error| format!("side-instance.sh: {error}"))?;
        if !output.status.success() {
            let err = String::from_utf8_lossy(&output.stderr);
            let tail: String =
                err.chars().rev().take(400).collect::<Vec<_>>().into_iter().rev().collect();
            return Err(format!("side-instance.sh {}: {}", args.join(" "), tail.trim()));
        }
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_owned())
    }

    fn pid(&self, name: &str) -> Option<u32> {
        let list = self.side(&["list"]).ok()?;
        list.lines()
            .find(|line| line.split_whitespace().next() == Some(name))
            .and_then(|line| line.split("pid ").nth(1))
            .and_then(|rest| rest.trim_end_matches(')').trim().parse().ok())
    }
}

impl Host for SideHost {
    fn launch(&self, name: &str) -> Result<String, String> {
        let _ = self.side(&["stop", name]);
        let from = self.from.to_string_lossy();
        self.side(&["make", name, "--from", &from, "--label", &format!("cmux {name}")])?;
        self.side(&["launch", name, "--parked"])?;
        self.side(&["socket", name])
    }

    fn commit(&self, name: &str) -> Option<String> {
        let app = self.side(&["path", name]).ok()?;
        super::app_commit(Path::new(&app))
    }

    fn swap(&self, name: &str) -> Result<bool, String> {
        let before = self.pid(name);
        self.side(&["cli", name, "--", "--json", "app", "try", "channel"])?;
        let after = self.pid(name);
        Ok(before.is_some() && before == after)
    }

    fn answers(&self, socket: &str) -> bool {
        probe(Path::new(socket))
    }

    fn running(&self, name: &str) -> bool {
        self.pid(name).is_some()
    }

    fn reset(&self, name: &str) -> Result<(), String> {
        let list = self.side(&["cli", name, "--", "--json", "workspace", "list"])?;
        let list: Value =
            serde_json::from_str(&list).map_err(|error| format!("workspace list: {error}"))?;
        let mut ids = Vec::new();
        workspace_ids(&list, &mut ids);
        for id in ids {
            // The Home workspace refuses a close; every other one goes.
            let _ = self.side(&["cli", name, "--", "workspace", "close", &id]);
        }
        Ok(())
    }

    fn newest(&self) -> Result<(u64, String, u64), String> {
        let url = super::live::channel_url();
        let body = super::live::get_small(&url, super::live::LIVE_MAX_BYTES)?
            .ok_or("the nightly-live channel is missing")?;
        let payload = super::live::verify_channel(
            &body,
            &cmux_host::updater::channel::trusted_keys(),
            super::now(),
        )?;
        Ok((payload.committed_at, payload.commit, payload.published_at))
    }
}

/// Whether a unix socket accepts a connection. A unix connect does not wait on the peer: it is accepted into the
/// backlog or refused at once, so there is no thread and no timeout to own here.
fn probe(socket: &Path) -> bool {
    std::os::unix::net::UnixStream::connect(socket).is_ok()
}

// ---------------------------------------------------------------- the store

pub(super) struct Store {
    pub root: PathBuf,
}

impl Store {
    pub(super) fn default_root() -> Option<PathBuf> {
        if let Some(dir) = std::env::var_os(DIR_ENV).filter(|dir| !dir.is_empty()) {
            return Some(PathBuf::from(dir));
        }
        let home = std::env::var_os("HOME").map(PathBuf::from)?;
        Some(home.join("Library/Application Support/cmux-tip-pool"))
    }

    fn lock(&self) -> Result<cmux_file_lock::FileLock, String> {
        fs::create_dir_all(&self.root).map_err(|e| format!("{}: {e}", self.root.display()))?;
        let file = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(self.root.join("lock"))
            .map_err(|e| e.to_string())?;
        cmux_file_lock::FileLock::take(file, cmux_file_lock::Kind::Exclusive)
            .map_err(|e| e.to_string())
    }

    pub(super) fn read(&self) -> Result<Pool, String> {
        let path = self.root.join("pool.json");
        match fs::read(&path) {
            Ok(body) => {
                serde_json::from_slice(&body).map_err(|e| format!("{}: {e}", path.display()))
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Pool::default()),
            Err(error) => Err(format!("{}: {error}", path.display())),
        }
    }

    pub(super) fn write(&self, pool: &Pool) -> Result<(), String> {
        fs::create_dir_all(&self.root).map_err(|e| e.to_string())?;
        let part = tempfile::NamedTempFile::new_in(&self.root).map_err(|e| e.to_string())?;
        let body = serde_json::to_vec_pretty(pool).map_err(|e| e.to_string())?;
        fs::write(part.path(), body).map_err(|e| e.to_string())?;
        part.persist(self.root.join("pool.json")).map_err(|e| e.to_string())?;
        Ok(())
    }

    fn append(&self, file: &str, value: &Value) {
        let _ = fs::create_dir_all(&self.root);
        if let Ok(mut out) =
            fs::OpenOptions::new().create(true).append(true).open(self.root.join(file))
        {
            let _ = writeln!(out, "{value}");
        }
    }

    fn tail(&self, file: &str) -> Vec<Value> {
        let body = fs::read_to_string(self.root.join(file)).unwrap_or_default();
        let lines: Vec<Value> =
            body.lines().filter_map(|line| serde_json::from_str(line).ok()).collect();
        let skip = lines.len().saturating_sub(HISTORY);
        lines.into_iter().skip(skip).collect()
    }
}

fn ms(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_millis()).unwrap_or(u64::MAX)
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

// ---------------------------------------------------------------- the verbs

/// Takes a slot. Its phases: `lock`, `pick` (read the pool), `probe` (the socket answers), `total`.
pub(super) fn lease(
    store: &Store,
    host: &dyn Host,
    holder: Option<String>,
) -> Result<Value, String> {
    let started = Instant::now();
    let _lock = store.lock()?;
    let lock_ms = ms(started);
    let mut pool = store.read()?;
    let picked = Instant::now();
    let mut probe_ms = 0;
    let mut skipped = Vec::new();
    loop {
        let Some(slot) = pool.pick().and_then(|index| pool.slots.get_mut(index)) else {
            let idle = pool.slots.iter().filter(|slot| slot.state == State::Idle).count();
            return Err(format!(
                "no idle tip copy is ready ({} slots, {idle} idle{}); is the keeper running? `cmux app try tip --keep`",
                pool.slots.len(),
                if skipped.is_empty() {
                    String::new()
                } else {
                    format!(", not answering: {}", skipped.join(", "))
                },
            ));
        };
        let probe = Instant::now();
        let socket = slot.socket.clone().unwrap_or_default();
        let ok = host.answers(&socket);
        probe_ms += ms(probe);
        if !ok {
            // A copy that stopped answering goes back to the keeper.
            skipped.push(slot.name.clone());
            slot.state = State::Missing;
            continue;
        }
        slot.state = State::Leased;
        slot.holder = holder.clone();
        slot.leased_at = Some(now());
        let slot = slot.clone();
        store.write(&pool)?;
        let stale =
            pool.newest.as_ref().is_some_and(|(at, _, _)| slot.publication.is_none_or(|p| p < *at));
        let record = json!({
            "at": now(), "copy": slot.name, "holder": holder, "commit": slot.commit,
            "publication": slot.publication, "stale": stale,
            "phases_ms": {
                "lock": lock_ms,
                "pick": ms(picked).saturating_sub(probe_ms),
                "probe": probe_ms,
                "total": ms(started),
            },
        });
        store.append("leases.jsonl", &record);
        return Ok(
            json!({ "copy": slot.name, "socket": socket, "commit": slot.commit, "stale": stale, "lease": record }),
        );
    }
}

/// Gives a slot back: dirty until the keeper resets it in place.
pub(super) fn drop_slot(store: &Store, named: Option<&str>) -> Result<Value, String> {
    let _lock = store.lock()?;
    let mut pool = store.read()?;
    let index = pool.to_drop(named, None)?;
    let slot = pool.slots.get_mut(index).ok_or_else(|| format!("no copy {index} in the pool"))?;
    slot.state = State::Dirty;
    slot.holder = None;
    slot.leased_at = None;
    let name = slot.name.clone();
    store.write(&pool)?;
    store.append("drops.jsonl", &json!({ "at": now(), "copy": name }));
    Ok(json!({ "copy": name, "dropped": true }))
}

/// One keeper pass: size the pool, take back abandoned leases, reset dirty slots, launch missing ones, and swap
/// the newest publication into every idle slot behind it. The lock is held only to read and write the pool,
/// never across a launch or a swap, so leases stay fast while the keeper works.
pub(super) fn keep_once(store: &Store, host: &dyn Host, size: usize) -> Result<Value, String> {
    let mut done = Vec::new();
    let mut work: Vec<(usize, State)> = {
        let _lock = store.lock()?;
        let mut pool = store.read()?;
        pool.sized(size);
        for index in pool.abandoned(now()) {
            if let Some(slot) = pool.slots.get_mut(index) {
                slot.state = State::Dirty;
            }
        }
        for slot in &mut pool.slots {
            if slot.state == State::Idle && !host.running(&slot.name) {
                slot.state = State::Missing;
            }
        }
        match host.newest() {
            Ok(newest) => pool.newest = Some(newest),
            Err(error) => done.push(json!({ "newest": "unread", "error": error })),
        }
        store.write(&pool)?;
        pool.slots
            .iter()
            .enumerate()
            .filter(|(_, slot)| matches!(slot.state, State::Missing | State::Dirty))
            .map(|(index, slot)| (index, slot.state))
            .collect()
    };
    let behind = { store.read()?.behind() };
    work.extend(behind.into_iter().map(|index| (index, State::Idle)));
    for (index, was) in work {
        let started = Instant::now();
        let name = slot_name(index);
        let newest = store.read()?.newest;
        let result = match was {
            // A dropped copy that still runs is reset in place: its workspaces closed, then the newest
            // publication swapped in, the process kept. Only when that fails is it remade and relaunched.
            State::Dirty if host.running(&name) => {
                match host.reset(&name).and_then(|()| host.swap(&name)) {
                    Ok(true) => Ok((None, false, "reset")),
                    _ => host.launch(&name).map(|socket| (Some(socket), true, "launch")),
                }
            }
            State::Missing | State::Dirty => {
                host.launch(&name).map(|socket| (Some(socket), true, "launch"))
            }
            State::Idle | State::Leased => host.swap(&name).map(|kept| (None, !kept, "swap")),
        };
        let commit = host.commit(&name);
        let _lock = store.lock()?;
        let mut pool = store.read()?;
        let Some(slot) = pool.slots.get_mut(index) else { continue };
        // A slot leased while we worked on it (an idle one being swapped) keeps its lease.
        let record = match result {
            Ok((socket, relaunched, kind)) => {
                if let Some(socket) = socket {
                    slot.socket = Some(socket);
                }
                if slot.state != State::Leased {
                    slot.state = State::Idle;
                }
                if relaunched {
                    slot.launches += 1;
                } else {
                    slot.live_swaps += 1;
                }
                slot.commit = commit.clone();
                // A fresh launch from the golden copy carries whatever the golden copy is; only a swap is known
                // to carry the publication, so a launched slot is swapped on the next pass when behind.
                if kind != "launch" {
                    slot.publication = newest.as_ref().map(|(at, _, _)| *at);
                }
                json!({
                    "at": now(), "copy": name, "kind": kind,
                    "from": format!("{was:?}").to_lowercase(), "relaunched": relaunched, "commit": commit,
                    "publication": newest.as_ref().map(|(at, _, _)| at),
                    "published_at": newest.as_ref().map(|(_, _, published)| published),
                    "ms": ms(started), "ok": true,
                })
            }
            Err(error) => {
                if matches!(was, State::Missing | State::Dirty) {
                    slot.state = State::Missing;
                }
                json!({ "at": now(), "copy": name, "from": format!("{was:?}").to_lowercase(), "ms": ms(started), "ok": false, "error": error })
            }
        };
        store.write(&pool)?;
        if matches!(was, State::Idle) {
            store.append("updates.jsonl", &record);
        } else {
            store.append("launches.jsonl", &record);
        }
        done.push(record);
    }
    Ok(json!({ "pass": done }))
}

/// The pool, lease p95, staleness and the update streak.
pub(super) fn status(store: &Store) -> Result<Value, String> {
    let pool = store.read()?;
    let leases = store.tail("leases.jsonl");
    let totals: Vec<u64> = leases
        .iter()
        .filter_map(|lease| lease.pointer("/phases_ms/total").and_then(Value::as_u64))
        .collect();
    let updates = store.tail("updates.jsonl");
    let stale_leases =
        leases.iter().filter(|lease| lease.get("stale") == Some(&Value::Bool(true))).count();
    Ok(json!({
        "slots": pool.slots,
        "newest": pool.newest.as_ref().map(|(at, commit, published)| json!({ "committed_at": at, "commit": commit, "published_at": published })),
        "leases": { "count": totals.len(), "p95_ms": p95(&totals), "stale": stale_leases },
        "updates": {
            "count": updates.len(),
            "no_relaunch_streak": no_relaunch_streak(&updates),
            "relaunched": updates.iter().filter(|u| u.get("relaunched") == Some(&Value::Bool(true))).count(),
        },
    }))
}

fn human_status(value: &Value) -> String {
    let mut lines = Vec::new();
    for slot in value.get("slots").and_then(Value::as_array).into_iter().flatten() {
        let commit = slot.get("commit").and_then(Value::as_str).unwrap_or("-");
        lines.push(format!(
            "{}  {}  {}  launches {}  live swaps {}{}",
            slot.get("name").and_then(Value::as_str).unwrap_or("?"),
            slot.get("state").and_then(Value::as_str).unwrap_or("?"),
            commit.get(..10).unwrap_or(commit),
            slot.get("launches").and_then(Value::as_u64).unwrap_or(0),
            slot.get("live_swaps").and_then(Value::as_u64).unwrap_or(0),
            slot.get("holder")
                .and_then(Value::as_str)
                .map(|h| format!("  held by {h}"))
                .unwrap_or_default(),
        ));
    }
    let leases = &value["leases"];
    lines.push(format!(
        "leases: {} (p95 {} ms, {} stale)",
        leases["count"],
        leases["p95_ms"].as_u64().map_or("-".to_owned(), |v| v.to_string()),
        leases["stale"],
    ));
    let updates = &value["updates"];
    lines.push(format!(
        "updates: {} ({} in a row with no relaunch, {} relaunched)",
        updates["count"], updates["no_relaunch_streak"], updates["relaunched"]
    ));
    lines.join("\n")
}

fn engine() -> Option<PathBuf> {
    let repo = std::env::var_os(super::copy::REPO_ENV)
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    let output = Process::new("git")
        .arg("-C")
        .arg(&repo)
        .args(["rev-parse", "--show-toplevel"])
        .output()
        .ok()?;
    let top = PathBuf::from(String::from_utf8_lossy(&output.stdout).trim());
    let engine = top.join("scripts/cmux-next/side-instance.sh");
    engine.is_file().then_some(engine)
}

/// Runs `cmux app try tip ...`.
pub(super) fn run(global: &GlobalArgs, action: &Action) -> i32 {
    if std::env::var(FLAG_ENV).ok().as_deref() != Some("1") {
        return super::failure(
            "try.tip_off",
            &format!("`cmux app try tip` is behind a flag: set {FLAG_ENV}=1"),
            global.output,
        );
    }
    let Some(root) = Store::default_root() else {
        return super::failure("try.no_state", "no HOME for the tip pool", global.output);
    };
    let store = Store { root };
    let host = || -> Result<SideHost, String> {
        let engine = engine().ok_or_else(|| {
            format!(
                "no cmux checkout with scripts/cmux-next/side-instance.sh here or at ${}",
                super::copy::REPO_ENV
            )
        })?;
        // A runner with no installed nightly names an unpacked one here.
        let from = std::env::var_os(FROM_ENV)
            .filter(|from| !from.is_empty())
            .map_or_else(|| PathBuf::from(super::copy::DEFAULT_FROM), PathBuf::from);
        Ok(SideHost { engine, from })
    };
    let result = match action {
        Action::Lease { holder } => host().and_then(|host| lease(&store, &host, holder.clone())),
        Action::Drop { slot } => drop_slot(&store, slot.as_deref()),
        Action::Status => status(&store),
        Action::Keep { size, once } => host().and_then(|host| {
            loop {
                let pass = keep_once(&store, &host, *size);
                if *once || pass.is_err() {
                    break pass;
                }
                if global.output == OutputMode::Human {
                    if let Ok(pass) = &pass {
                        for step in pass["pass"].as_array().into_iter().flatten() {
                            println!("{step}");
                        }
                    }
                }
                std::thread::sleep(KEEP_EVERY);
            }
        }),
    };
    match result {
        Err(error) => super::failure("try.tip_failed", &error, global.output),
        Ok(value) if global.output == OutputMode::Human => {
            match action {
                Action::Lease { .. } => println!(
                    "{} at {} ({} ms)\n  cmux --app-socket {} ...\n  give it back: cmux app try tip --drop {}",
                    value.get("copy").and_then(Value::as_str).unwrap_or("?"),
                    value.get("commit").and_then(Value::as_str).unwrap_or("?"),
                    value.pointer("/lease/phases_ms/total").unwrap_or(&Value::Null),
                    value.get("socket").and_then(Value::as_str).unwrap_or("?"),
                    value.get("copy").and_then(Value::as_str).unwrap_or("?"),
                ),
                Action::Drop { .. } => println!(
                    "{} given back; the keeper resets it",
                    value.get("copy").and_then(Value::as_str).unwrap_or("?")
                ),
                Action::Status => println!("{}", human_status(&value)),
                Action::Keep { .. } => println!("{value}"),
            }
            0
        }
        Ok(value) => super::super::super::wire::print_local_success(&value, global.output),
    }
}

#[cfg(test)]
#[path = "tip_tests.rs"]
mod tests;
