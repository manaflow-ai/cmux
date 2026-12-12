//! The session pool's policy, apart from processes. Per cwd at most two
//! entries are wanted: the harness used before the current one (`LastUsed`)
//! and the one the pane hints at (`Hinted`). Apart from those, each harness
//! the machine used keeps one spare (`Spare`): an entry of the shape of its
//! newest session, in that session's folder, so the next new session of it
//! takes a running agent instead of a cold start; a newer session of the
//! harness elsewhere moves the spare there. Across folders a harness keeps
//! at most `hinted_per_harness` hinted entries (default 1, the newest hint
//! wins): typing in new chats in several folders never leaves a warm agent
//! per folder. A hint can be released (`release`). An entry no role wants is
//! evicted, an idle entry expires at its deadline, the whole pool stays
//! under an RSS cap (the oldest entry goes first), and an entry whose key
//! changed is discarded, never served. A remote-origin key is never pooled
//! or served (REMOTE-FLOOR v3). `T` is the pooled session (a live agent host
//! in the hub, a plain value in these tests).

use std::path::PathBuf;
use std::time::Duration;
use tokio::sync::watch;

/// Where the session that would take an entry is requested from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Origin {
    Local,
    Remote,
}

/// Everything that shapes a pooled session. A session takes an entry only
/// when every field matches.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct PoolKey {
    pub origin: Origin,
    pub cwd: PathBuf,
    pub harness: String,
    pub preset: Option<String>,
    /// The final argv: profile argv, preset args, system prompt file.
    pub args: Vec<String>,
    /// The preset's system prompt file sha256.
    pub system_prompt_sha256: Option<String>,
    /// Fingerprint of the resolved spawn env and the credential env and
    /// files (`auth.rs`). Never a secret itself.
    pub auth: String,
    /// Fingerprint of the logged-in account, where a login file names one.
    pub account: Option<String>,
    /// The delivered machine files' metadata stamp (`vault::machine_stamp`,
    /// never a value) when the key was made: a claim checks it again, so a
    /// host from before a delivery or revocation never reaches a chat.
    pub machine: Option<String>,
    /// The `agents.promptSuggestions` switch a Claude or Codex agent reads once as its host
    /// starts (`suggestions_at_start`); `None` for a harness that reads none. A change since
    /// leaves the key unmatched, so the entry is discarded, never served under the old switch.
    pub prompt_suggestions: Option<bool>,
    /// The agent tool servers a session of this shape gets now (`agent_tools::current`, scoped to
    /// its spawn env), by name: a pooled agent was given its servers as it started, so a change
    /// since (the cmux tools setting, `agents.cmuxMcp`; `mcp.enabled`; Computer Use
    /// off) leaves its key unmatched and the entry is discarded, never served with the old servers.
    pub tool_servers: String,
    /// The settings file a session of this shape is told to read (`user_settings::resolved_path`,
    /// which its `cmux` server's env names, `agent_tools::cmux_server`): a pooled agent's server
    /// was given the file of its start, so another file since leaves its key unmatched.
    pub settings_file: PathBuf,
    /// The model a Claude Code agent was started on (its `--model`, `started_on`); `None` for
    /// its own default or a harness whose model is in `args` or set after start. A chat that
    /// asked for another model never takes it: Claude Code cannot switch a new session's model
    /// without a slow check (`profile_takes_model_at_spawn`), so a mismatch ran the older model.
    pub model: Option<String>,
    /// The effort a Claude Code agent was started on (its `--effort`), as `model`.
    pub effort: Option<String>,
    /// The owner's connection binding its delivered credential carries (`AgentCredential::
    /// connection`), never a secret: a withdrawal of that binding (Cloud opt-out, Disconnect)
    /// ends the entry as it ends the chats bound to it (`pool_withdraw_bindings`).
    pub binding: Option<String>,
    /// cmux's rules its `session/new` carried (`context_inventory::session_rules`); `None` for a
    /// harness that takes them another way. Its agent keeps them with the session, so a chat
    /// that captured other rules never takes it.
    pub session_rules: Option<String>,
}

impl PoolKey {
    /// The fields of `self` another key differs in, by name (never a value: `auth` and
    /// `account` are fingerprints, and none is logged). A discard logs them, so a spare that
    /// keeps missing says why.
    pub fn differing(&self, other: &PoolKey) -> Vec<&'static str> {
        let mut out = Vec::new();
        let mut check = |name: &'static str, same: bool| {
            if !same {
                out.push(name);
            }
        };
        check("origin", self.origin == other.origin);
        check("cwd", self.cwd == other.cwd);
        check("harness", self.harness == other.harness);
        check("preset", self.preset == other.preset);
        check("args", self.args == other.args);
        check("systemPromptSha256", self.system_prompt_sha256 == other.system_prompt_sha256);
        check("auth", self.auth == other.auth);
        check("account", self.account == other.account);
        check("machine", self.machine == other.machine);
        check("promptSuggestions", self.prompt_suggestions == other.prompt_suggestions);
        check("toolServers", self.tool_servers == other.tool_servers);
        check("settingsFile", self.settings_file == other.settings_file);
        check("model", self.model == other.model);
        check("effort", self.effort == other.effort);
        check("binding", self.binding == other.binding);
        check("sessionRules", self.session_rules == other.session_rules);
        out
    }

    /// Entries in one slot compete: a new key for a slot replaces the old one.
    fn same_slot(&self, other: &PoolKey) -> bool {
        self.origin == other.origin
            && self.cwd == other.cwd
            && self.harness == other.harness
            && self.preset == other.preset
    }
}

/// Why a key is wanted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    /// The harness used in this cwd before the current one.
    LastUsed,
    /// The harness the pane is about to switch to (`_acpmux/prewarm`).
    Hinted,
    /// The shape of this harness's newest session: one per harness across
    /// folders (`pool.spare`), kept for `pool.spareIdleMinutes`.
    Spare,
    /// The folder a Cloud machine's next home chat will take (`reserved.rs`):
    /// kept like a spare, but one per folder and never refilled; once a chat
    /// takes it, a fresh folder is reserved in its place.
    Reserved,
}

enum Slot<T> {
    Empty,
    Warming(u64),
    Ready(T),
}

struct Entry<T> {
    key: PoolKey,
    last_used: bool,
    hinted: bool,
    spare: bool,
    reserved: bool,
    /// When the newest hint for this key came (the per-harness cap keeps the newest).
    hinted_at: Duration,
    slot: Slot<T>,
    deadline: Duration,
    /// When the entry became ready (eviction order under the RSS cap).
    ready_at: Duration,
    /// Bumped when a start ends (ready, failed, evicted); a take that found
    /// the key warming waits on it.
    settled: watch::Sender<u64>,
}

impl<T> Entry<T> {
    fn wanted(&self) -> bool {
        self.last_used || self.hinted || self.spare || self.reserved
    }

    fn settle(&self) {
        self.settled.send_modify(|n| *n += 1);
    }
}

/// What `take` found.
pub enum Take<T> {
    /// A ready session for this key, removed from the pool.
    Ready(T),
    /// A start for this key is running: wait on the receiver, then take again.
    Warming(watch::Receiver<u64>),
    /// Nothing for this key (or a remote-origin key).
    Miss,
    /// The slot held a session under another key: end it, start cold. With the fields the
    /// keys differed in (`PoolKey::differing`).
    Discard(Option<T>, Vec<&'static str>),
}

/// What `want` asks the caller to do.
pub struct Wanted<T> {
    /// Start a session for the key under this generation.
    pub start: Option<u64>,
    /// Sessions nothing wants anymore, or held under an old key: end them.
    pub evicted: Vec<T>,
}

impl<T> Default for Wanted<T> {
    fn default() -> Self {
        Self { start: None, evicted: Vec::new() }
    }
}

pub struct Pool<T> {
    entries: Vec<Entry<T>>,
    idle: Duration,
    /// A spare's idle time (`pool.spareIdleMinutes`), never under `idle`.
    spare_idle: Duration,
    next_generation: u64,
    /// Most hinted entries one harness keeps across folders (at least 1).
    hinted_per_harness: usize,
}

/// How one entry looks, for status replies and tests.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EntryView {
    pub key: PoolKey,
    pub last_used: bool,
    pub hinted: bool,
    pub spare: bool,
    pub reserved: bool,
    pub state: &'static str,
    pub deadline: Duration,
}

impl<T> Pool<T> {
    pub fn new(idle: Duration) -> Self {
        Self {
            entries: Vec::new(),
            idle,
            spare_idle: idle,
            next_generation: 1,
            hinted_per_harness: 1,
        }
    }

    pub fn set_idle(&mut self, idle: Duration) {
        self.idle = idle;
    }

    /// How long a spare waits unused (`pool.spareIdleMinutes`).
    pub fn set_spare_idle(&mut self, idle: Duration) {
        self.spare_idle = idle;
    }

    /// Most hinted entries one harness keeps across folders (`pool.hintedPerHarness`); 0 counts as 1.
    pub fn set_hinted_per_harness(&mut self, n: usize) {
        self.hinted_per_harness = n.max(1);
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Point `role` in `key.cwd` at `key` (moving it off any other key of
    /// that cwd) and push the key's idle deadline to `now + idle`. A remote
    /// key is refused: nothing starts.
    pub fn want(&mut self, role: Role, key: PoolKey, now: Duration) -> Wanted<T> {
        if key.origin == Origin::Remote {
            return Wanted::default();
        }
        // A spare never takes a reserved home chat's slot (`reserved.rs`): the reserved entry is
        // this harness's warm agent in that folder already, on the key a home chat with no pick
        // asks for. A personal spare moved into the reserved folder on another model replaced it,
        // so the first home chat started cold (prod journey 45975681836, 11-27: warm-home answered
        // "another key holds its slot (ready), differing in model"). The spare starts nothing; a
        // chat that asks for its model starts cold as it would with no spare at all.
        if role == Role::Spare
            && self.entries.iter().any(|e| e.reserved && e.key != key && e.key.same_slot(&key))
        {
            return Wanted::default();
        }
        let mut evicted = Vec::new();
        // A new key for an occupied slot: the old entry is discarded.
        let mut i = 0;
        while i < self.entries.len() {
            if self.entries[i].key != key && self.entries[i].key.same_slot(&key) {
                let e = self.entries.remove(i);
                e.settle();
                if let Slot::Ready(t) = e.slot {
                    evicted.push(t);
                }
            } else {
                i += 1;
            }
        }
        for e in self.entries.iter_mut().filter(|e| e.key.cwd == key.cwd) {
            match role {
                Role::LastUsed => e.last_used = e.key == key,
                Role::Hinted => {
                    e.hinted = e.key == key;
                    if e.hinted {
                        e.hinted_at = now;
                    }
                }
                Role::Spare | Role::Reserved => {}
            }
        }
        // One spare per harness, whatever the folder: the newest session's shape.
        if role == Role::Spare {
            for e in self
                .entries
                .iter_mut()
                .filter(|e| e.key.origin == key.origin && e.key.harness == key.harness)
            {
                let was = e.spare;
                e.spare = e.key == key;
                // A role that only the spare held longer falls back to the pool's idle time.
                if was && !e.spare {
                    e.deadline = e.deadline.min(now + self.idle);
                }
            }
        }
        if role == Role::Hinted {
            self.cap_hinted(&key);
        }
        let (idle, spare_idle) = (self.idle, self.spare_idle.max(self.idle));
        let start = match self.entries.iter_mut().find(|e| e.key == key) {
            Some(e) => {
                // A spare waits its own (longer) time, whichever role wanted it now.
                e.deadline = now + if e.spare || e.reserved { spare_idle } else { idle };
                if matches!(e.slot, Slot::Empty) {
                    let generation = self.next_generation;
                    self.next_generation += 1;
                    e.slot = Slot::Warming(generation);
                    Some(generation)
                } else {
                    None
                }
            }
            None => {
                let generation = self.next_generation;
                self.next_generation += 1;
                self.entries.push(Entry {
                    last_used: role == Role::LastUsed,
                    hinted: role == Role::Hinted,
                    spare: role == Role::Spare,
                    reserved: role == Role::Reserved,
                    hinted_at: now,
                    key,
                    slot: Slot::Warming(generation),
                    deadline: now
                        + if matches!(role, Role::Spare | Role::Reserved) {
                            spare_idle
                        } else {
                            idle
                        },
                    ready_at: now,
                    settled: watch::channel(0).0,
                });
                Some(generation)
            }
        };
        evicted.extend(self.drop_unwanted());
        Wanted { start, evicted }
    }

    /// `key` was just hinted: other folders' hinted entries of its harness beyond the cap lose
    /// their hint, the oldest hint first (an entry no other role wants is then dropped).
    fn cap_hinted(&mut self, key: &PoolKey) {
        let mut others: Vec<(Duration, usize)> = self
            .entries
            .iter()
            .enumerate()
            .filter(|(_, e)| {
                e.hinted
                    && e.key.cwd != key.cwd
                    && e.key.origin == key.origin
                    && e.key.harness == key.harness
            })
            .map(|(i, e)| (e.hinted_at, i))
            .collect();
        // Newest first; `key` itself holds one of the harness's places.
        others.sort_by_key(|e| std::cmp::Reverse(e.0));
        for (_, i) in others.into_iter().skip(self.hinted_per_harness - 1) {
            if let Some(entry) = self.entries.get_mut(i) {
                entry.hinted = false;
            }
        }
    }

    /// Take back the hint on `cwd`'s entries (only `harness`'s when given): the person cleared
    /// the prompt or closed the new chat. Returns how many entries lost their hint, and the
    /// sessions no role wants any more, to end.
    pub fn release(&mut self, cwd: &std::path::Path, harness: Option<&str>) -> (usize, Vec<T>) {
        let mut released = 0;
        for e in self
            .entries
            .iter_mut()
            .filter(|e| e.hinted && e.key.cwd == cwd && harness.is_none_or(|h| e.key.harness == h))
        {
            e.hinted = false;
            released += 1;
        }
        (released, self.drop_unwanted())
    }

    /// A chat took `key`'s session: when that entry was the reserved one, it is reserved no more
    /// (its folder is the chat's now) and goes once nothing else wants it. Returns whether it was
    /// reserved, and what the pool no longer wants.
    pub fn end_reserved(&mut self, key: &PoolKey) -> (bool, Vec<T>) {
        let Some(e) = self.entries.iter_mut().find(|e| &e.key == key && e.reserved) else {
            return (false, Vec::new());
        };
        e.reserved = false;
        (true, self.drop_unwanted())
    }

    fn drop_unwanted(&mut self) -> Vec<T> {
        let mut out = Vec::new();
        let mut i = 0;
        while i < self.entries.len() {
            if self.entries[i].wanted() {
                i += 1;
                continue;
            }
            let e = self.entries.remove(i);
            e.settle();
            if let Slot::Ready(t) = e.slot {
                out.push(t);
            }
        }
        out
    }

    /// A start finished at `now`. Returns the session back when the pool no
    /// longer wants it (the key was evicted, expired or restarted meanwhile).
    pub fn complete(&mut self, key: &PoolKey, generation: u64, t: T, now: Duration) -> Option<T> {
        let Some(e) = self.entries.iter_mut().find(|e| &e.key == key) else {
            return Some(t);
        };
        if !matches!(e.slot, Slot::Warming(g) if g == generation) {
            return Some(t);
        }
        e.slot = Slot::Ready(t);
        e.ready_at = now;
        e.settle();
        None
    }

    /// A start failed: the key stays wanted but holds nothing.
    pub fn failed(&mut self, key: &PoolKey, generation: u64) {
        if let Some(e) = self.entries.iter_mut().find(|e| &e.key == key)
            && matches!(e.slot, Slot::Warming(g) if g == generation)
        {
            e.slot = Slot::Empty;
            e.settle();
        }
    }

    /// Take the ready session for `key`. A session in the same slot under
    /// another key is removed and handed back for ending.
    #[cfg(test)]
    pub fn take(&mut self, key: &PoolKey) -> Take<T> {
        self.take_or_keep(key, true)
    }

    /// [`take`](Self::take); with `discard_other` false, a session in the same
    /// slot under another key stays (a miss): a credentialed start never ends
    /// the uncredentialed spare of its folder, which it could never take.
    pub fn take_or_keep(&mut self, key: &PoolKey, discard_other: bool) -> Take<T> {
        if key.origin == Origin::Remote {
            return Take::Miss;
        }
        if let Some(e) = self.entries.iter_mut().find(|e| &e.key == key) {
            return match std::mem::replace(&mut e.slot, Slot::Empty) {
                Slot::Empty => Take::Miss,
                Slot::Warming(generation) => {
                    e.slot = Slot::Warming(generation);
                    Take::Warming(e.settled.subscribe())
                }
                Slot::Ready(t) => Take::Ready(t),
            };
        }
        if let Some(i) = self.entries.iter().position(|e| e.key.same_slot(key))
            && discard_other
        {
            let e = self.entries.remove(i);
            e.settle();
            let fields = e.key.differing(key);
            return Take::Discard(
                match e.slot {
                    Slot::Ready(t) => Some(t),
                    _ => None,
                },
                fields,
            );
        }
        Take::Miss
    }

    /// A taken session that no session used comes back. It returns to its
    /// entry only while that entry still wants exactly this key and holds
    /// nothing; otherwise (the key changed, the entry was evicted, expired or
    /// refilled) it is handed back for ending.
    pub fn restore(&mut self, key: &PoolKey, t: T, now: Duration) -> Option<T> {
        match self.entries.iter_mut().find(|e| &e.key == key) {
            Some(e) if matches!(e.slot, Slot::Empty) => {
                e.slot = Slot::Ready(t);
                e.ready_at = now;
                e.settle();
                None
            }
            _ => Some(t),
        }
    }

    /// Remove every entry whose idle deadline passed; returns their sessions.
    pub fn expire(&mut self, now: Duration) -> Vec<T> {
        let mut out = Vec::new();
        let mut i = 0;
        while i < self.entries.len() {
            if self.entries[i].deadline > now {
                i += 1;
                continue;
            }
            let e = self.entries.remove(i);
            e.settle();
            if let Slot::Ready(t) = e.slot {
                out.push(t);
            }
        }
        out
    }

    /// Keep the ready sessions' RSS (`rss`, bytes) at or under `cap`: the
    /// entry that became ready first is evicted first. Returns the evicted, each with whether it
    /// held the spare role (its spare is held then, `spare_guard.rs`).
    pub fn enforce_cap(&mut self, cap: u64, rss: impl Fn(&T) -> u64) -> Vec<(T, bool)> {
        let mut out = Vec::new();
        loop {
            let total: u64 = self
                .entries
                .iter()
                .filter_map(|e| match &e.slot {
                    Slot::Ready(t) => Some(rss(t)),
                    _ => None,
                })
                .sum();
            if total <= cap {
                return out;
            }
            let Some(i) = self
                .entries
                .iter()
                .enumerate()
                .filter(|(_, e)| matches!(e.slot, Slot::Ready(_)))
                .min_by_key(|(_, e)| e.ready_at)
                .map(|(i, _)| i)
            else {
                return out;
            };
            let e = self.entries.remove(i);
            e.settle();
            if let Slot::Ready(t) = e.slot {
                out.push((t, e.spare));
            }
        }
    }

    /// An entry holds or is starting a session for `key`.
    pub fn holds(&self, key: &PoolKey) -> bool {
        self.entries.iter().any(|e| &e.key == key && !matches!(e.slot, Slot::Empty))
    }

    /// Mutable access to every ready session (RSS updates).
    pub fn ready_mut(&mut self) -> impl Iterator<Item = &mut T> {
        self.entries.iter_mut().filter_map(|e| match &mut e.slot {
            Slot::Ready(t) => Some(t),
            _ => None,
        })
    }

    /// The earliest idle deadline, if anything is in the pool.
    pub fn next_deadline(&self) -> Option<Duration> {
        self.entries.iter().map(|e| e.deadline).min()
    }

    /// Wait handle for a key that is warming now.
    pub fn watch_warming(&self, key: &PoolKey) -> Option<watch::Receiver<u64>> {
        self.entries
            .iter()
            .find(|e| &e.key == key && matches!(e.slot, Slot::Warming(_)))
            .map(|e| e.settled.subscribe())
    }

    /// Remove the ready session `pick` chooses; its key stays wanted but holds nothing.
    pub fn remove_ready(&mut self, pick: impl Fn(&T) -> bool) -> Option<T> {
        let e = self.entries.iter_mut().find(|e| matches!(&e.slot, Slot::Ready(t) if pick(t)))?;
        let Slot::Ready(t) = std::mem::replace(&mut e.slot, Slot::Empty) else { return None };
        e.settle();
        Some(t)
    }

    /// A local entry of `harness` holds the spare role (ready, warming or empty).
    pub fn has_spare(&self, harness: &str) -> bool {
        self.entries
            .iter()
            .any(|e| e.spare && e.key.origin == Origin::Local && e.key.harness == harness)
    }

    /// Spares holding nothing (a start failed, or a dead one was removed): their keys, to start again.
    pub fn empty_spares(&self) -> Vec<PoolKey> {
        self.entries
            .iter()
            .filter(|e| e.spare && matches!(e.slot, Slot::Empty))
            .map(|e| e.key.clone())
            .collect()
    }

    /// Remove every entry whose key `pick` chooses, whatever it holds: a start still warming
    /// for one finds its key gone and its session comes back to be ended (`complete`).
    /// Returns the ready sessions, to end.
    pub fn remove_keys(&mut self, pick: impl Fn(&PoolKey) -> bool) -> Vec<T> {
        let (gone, kept): (Vec<_>, Vec<_>) =
            std::mem::take(&mut self.entries).into_iter().partition(|e| pick(&e.key));
        self.entries = kept;
        let mut out = Vec::new();
        for e in gone {
            e.settle();
            if let Slot::Ready(t) = e.slot {
                out.push(t);
            }
        }
        out
    }

    /// Empty the pool (config reload, shutdown); returns every ready session.
    pub fn clear(&mut self) -> Vec<T> {
        let mut out = Vec::new();
        for e in self.entries.drain(..) {
            e.settle();
            if let Slot::Ready(t) = e.slot {
                out.push(t);
            }
        }
        out
    }

    pub fn view(&self) -> Vec<EntryView> {
        self.entries
            .iter()
            .map(|e| EntryView {
                key: e.key.clone(),
                last_used: e.last_used,
                hinted: e.hinted,
                spare: e.spare,
                reserved: e.reserved,
                state: match e.slot {
                    Slot::Empty => "empty",
                    Slot::Warming(_) => "warming",
                    Slot::Ready(_) => "ready",
                },
                deadline: e.deadline,
            })
            .collect()
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "policy_tests.rs"]
mod tests;
