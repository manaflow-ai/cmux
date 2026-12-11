//! AutoCloud per-plan caps (RFD 0172, implementation step 4: per-user quotas and noisy-neighbor
//! limits on the shared pool).
//!
//! Leo, 2026-11-30: "do we want to put a maximum concurrent ram usage on users per tier?"
//!
//! A user's **active RAM** is summed across all their AutoCloud machines: the agent VMs and the
//! interactive VM. A machine that is provisioning, running or paused in memory holds its RAM; one
//! paused to disk or stopped holds none. Each plan caps three things ([`caps`]): active RAM,
//! concurrent active machines, and saved disk.
//!
//! [`decide`] answers one start:
//! - under the cap: admit;
//! - over it, by at most the plan's burst, while the pool stays under 70% used: admit as a
//!   burst (a burst machine is the first one reclaimed when the pool runs short);
//! - otherwise: queue, never fail, with a reason the agent is told;
//! - a start that can never fit the plan (bigger than the cap itself, or a plan with no
//!   AutoCloud): refuse, naming the upgrade.
//!
//! The interactive VM comes first (a person beats a fan-out): its RAM is held back from the
//! user's agents even while it is paused, so it can always resume; it is not counted against the
//! machine cap; and in a full pool it reclaims burst machines, then the biggest fan-out's newest
//! agent machine (paused to disk: nothing is lost). [`Queue::drain`] serves interactive starts
//! first, then the users round-robin, so one user's 50 queued starts never sit ahead of another
//! user's one.
//!
//! The whole thing is behind `autocloud.tierCaps` ([`enabled_in`], default off) until measured.
//! Amounts are MiB, as the VM service counts `memoryMb`.

use serde_json::{Value, json};
use std::collections::{BTreeMap, VecDeque};

/// The setting's key; off by default.
pub const KEY: &str = "autocloud.tierCaps";

/// Whether a parsed settings document turns the caps on: `{"autocloud":{"tierCaps":true}}` or
/// the flat `{"autocloud.tierCaps":true}`. Anything else, including no settings, is off.
pub fn enabled_in(doc: &Value) -> bool {
    doc.pointer("/autocloud/tierCaps")
        .or_else(|| doc.get(KEY))
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

const GIB: u64 = 1024;

/// A plan tier, as `web/services/billing/planTier.ts` orders them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Tier {
    Free,
    /// Plan id `go` (Plus).
    Plus,
    /// Plan ids `pro`, `team`, `founders`.
    Pro,
    Max,
}

impl Tier {
    /// The tier a plan id grants; an unknown id is Free, as `planTierRank` treats it.
    pub fn of_plan_id(id: &str) -> Self {
        match id.trim().to_ascii_lowercase().as_str() {
            "go" => Self::Plus,
            "pro" | "team" | "founders" => Self::Pro,
            "max" => Self::Max,
            _ => Self::Free,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Free => "free",
            Self::Plus => "plus",
            Self::Pro => "pro",
            Self::Max => "max",
        }
    }

    fn upgrade(self) -> Option<Self> {
        match self {
            Self::Free => Some(Self::Plus),
            Self::Plus => Some(Self::Pro),
            Self::Pro => Some(Self::Max),
            Self::Max => None,
        }
    }
}

/// One plan's caps.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Caps {
    /// Concurrent active RAM, all the user's machines together.
    pub active_ram_mb: u64,
    /// How far past `active_ram_mb` agent machines may go while the pool has slack.
    pub burst_ram_mb: u64,
    /// Concurrent active agent machines (the interactive VM is not counted).
    pub machines: u32,
    /// Saved disk, every machine in any state.
    pub disk_mb: u64,
}

/// The table: RFD 0172's decided caps (hq#43539, set at or above the market at each price
/// point). Plus is the $20-class row, Pro $50, Max $200. Burst is a quarter of the RAM cap, and
/// only while the pool stays under [`BURST_POOL_PCT`]. Change the numbers here only.
pub const TABLE: [(Tier, Caps); 4] = [
    (Tier::Free, Caps { active_ram_mb: 0, burst_ram_mb: 0, machines: 0, disk_mb: 0 }),
    (
        Tier::Plus,
        Caps { active_ram_mb: 128 * GIB, burst_ram_mb: 32 * GIB, machines: 10, disk_mb: 200 * GIB },
    ),
    (
        Tier::Pro,
        Caps {
            active_ram_mb: 512 * GIB,
            burst_ram_mb: 128 * GIB,
            machines: 40,
            disk_mb: 500 * GIB,
        },
    ),
    (
        Tier::Max,
        Caps {
            active_ram_mb: 1024 * GIB,
            burst_ram_mb: 256 * GIB,
            machines: 100,
            disk_mb: 2048 * GIB,
        },
    ),
];

/// A burst is allowed only while the pool, this start included, stays under this percent used.
pub const BURST_POOL_PCT: u64 = 70;

/// A tier's caps from [`TABLE`].
pub fn caps(tier: Tier) -> Caps {
    TABLE.iter().find(|(t, _)| *t == tier).map(|(_, c)| *c).unwrap_or(TABLE[0].1)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// The person's own VM.
    Interactive,
    /// An agent VM (a fan-out).
    Agent,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Provisioning,
    Running,
    PausedInMemory,
    PausedToDisk,
    Stopped,
}

impl State {
    /// Whether a machine in this state holds RAM (and counts as active).
    pub fn holds_ram(self) -> bool {
        matches!(self, Self::Provisioning | Self::Running | Self::PausedInMemory)
    }
}

/// A machine the placer knows.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Machine {
    pub id: String,
    pub user: String,
    pub kind: Kind,
    pub state: State,
    pub ram_mb: u64,
    pub disk_mb: u64,
    /// Admitted past the cap on pool slack: reclaimed first.
    pub burst: bool,
    /// Start order, for "newest first" when reclaiming.
    pub seq: u64,
}

/// A start (create, resume, fork) waiting for a decision.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    pub id: String,
    pub user: String,
    pub tier: Tier,
    pub kind: Kind,
    pub ram_mb: u64,
    /// New saved disk this start adds (0 for a resume).
    pub disk_mb: u64,
}

/// The shared pool the users draw from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Pool {
    pub capacity_ram_mb: u64,
}

impl Pool {
    pub fn new(capacity_ram_mb: u64) -> Self {
        Self { capacity_ram_mb }
    }

    /// Whether `used_mb` after a start keeps the pool under [`BURST_POOL_PCT`].
    fn burst_room(&self, used_mb: u64) -> bool {
        used_mb.saturating_mul(100) < self.capacity_ram_mb.saturating_mul(BURST_POOL_PCT)
    }
}

/// Which cap a queued start waits on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Axis {
    Ram,
    Machines,
    Disk,
    Pool,
}

impl Axis {
    fn name(self) -> &'static str {
        match self {
            Self::Ram => "ram",
            Self::Machines => "machines",
            Self::Disk => "disk",
            Self::Pool => "pool",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Decision {
    Admit,
    /// Admitted `over_mb` past the plan's cap on pool slack.
    Burst {
        over_mb: u64,
    },
    /// Admitted after pausing these machines to disk (an interactive start in a full pool).
    Reclaim {
        pause: Vec<String>,
    },
    /// Waits; `reason` is what the agent is told.
    Queue {
        axis: Axis,
        reason: String,
    },
    /// Can never fit this plan.
    Refuse {
        reason: String,
    },
}

impl Decision {
    pub fn admitted(&self) -> bool {
        matches!(self, Self::Admit | Self::Burst { .. } | Self::Reclaim { .. })
    }

    /// The wire form a place response carries.
    pub fn to_json(&self) -> Value {
        match self {
            Self::Admit => json!({"admit": "now"}),
            Self::Burst { over_mb } => json!({"admit": "burst", "overMb": over_mb}),
            Self::Reclaim { pause } => json!({"admit": "reclaim", "pause": pause}),
            Self::Queue { axis, reason } => {
                json!({"admit": "queue", "axis": axis.name(), "reason": reason})
            }
            Self::Refuse { reason } => json!({"admit": "refuse", "reason": reason}),
        }
    }
}

/// One user's use now.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Usage {
    pub active_ram_mb: u64,
    pub agent_ram_mb: u64,
    pub active_agents: u32,
    pub disk_mb: u64,
    /// RAM held back for the interactive VM: its size whenever it exists, paused or not.
    pub interactive_mb: u64,
}

/// What `user` uses now.
pub fn usage(user: &str, machines: &[Machine]) -> Usage {
    let mut u = Usage::default();
    for m in machines.iter().filter(|m| m.user == user) {
        u.disk_mb = u.disk_mb.saturating_add(m.disk_mb);
        if m.state.holds_ram() {
            u.active_ram_mb = u.active_ram_mb.saturating_add(m.ram_mb);
        }
        match m.kind {
            Kind::Interactive => u.interactive_mb = u.interactive_mb.max(m.ram_mb),
            Kind::Agent if m.state.holds_ram() => {
                u.agent_ram_mb = u.agent_ram_mb.saturating_add(m.ram_mb);
                u.active_agents = u.active_agents.saturating_add(1);
            }
            Kind::Agent => {}
        }
    }
    u
}

fn pool_used(machines: &[Machine]) -> u64 {
    machines.iter().filter(|m| m.state.holds_ram()).map(|m| m.ram_mb).sum()
}

fn gb(mb: u64) -> String {
    let g = mb as f64 / GIB as f64;
    if g.fract() == 0.0 { format!("{g:.0} GB") } else { format!("{g:.1} GB") }
}

fn upgrade_note(tier: Tier) -> String {
    tier.upgrade().map_or(String::new(), |t| format!(" The {} plan allows more.", t.name()))
}

/// The decision for one start, given every machine in the pool.
pub fn decide(req: &Request, machines: &[Machine], pool: Pool) -> Decision {
    let c = caps(req.tier);
    if c.active_ram_mb == 0 {
        return Decision::Refuse {
            reason: format!(
                "The {} plan has no AutoCloud machines.{}",
                req.tier.name(),
                upgrade_note(req.tier)
            ),
        };
    }
    if req.ram_mb > c.active_ram_mb {
        return Decision::Refuse {
            reason: format!(
                "A {} machine is bigger than the {} plan's {} of active RAM.{}",
                gb(req.ram_mb),
                req.tier.name(),
                gb(c.active_ram_mb),
                upgrade_note(req.tier)
            ),
        };
    }
    let u = usage(&req.user, machines);
    let pool_free = pool.capacity_ram_mb.saturating_sub(pool_used(machines));

    if req.kind == Kind::Interactive {
        if req.ram_mb <= pool_free {
            return Decision::Admit;
        }
        return match reclaim(req.ram_mb.saturating_sub(pool_free), machines) {
            Some(pause) => Decision::Reclaim { pause },
            None => Decision::Queue {
                axis: Axis::Pool,
                reason: "AutoCloud is full; your machine starts first when room frees up.".into(),
            },
        };
    }

    if u.disk_mb.saturating_add(req.disk_mb) > c.disk_mb {
        return Decision::Queue {
            axis: Axis::Disk,
            reason: format!(
                "Queued: your machines keep {} of saved disk and the {} plan allows {}. It starts \
                 when a machine is deleted.{}",
                gb(u.disk_mb),
                req.tier.name(),
                gb(c.disk_mb),
                upgrade_note(req.tier)
            ),
        };
    }
    if u.active_agents >= c.machines {
        return Decision::Queue {
            axis: Axis::Machines,
            reason: format!(
                "Queued: {} agent machines are active, the {} plan's most at once. It starts when \
                 one pauses or finishes.{}",
                u.active_agents,
                req.tier.name(),
                upgrade_note(req.tier)
            ),
        };
    }
    // The interactive VM's share is held back from agents whenever it exists.
    let agent_limit = c.active_ram_mb.saturating_sub(u.interactive_mb);
    let after = u.agent_ram_mb.saturating_add(req.ram_mb);
    if after <= agent_limit && req.ram_mb <= pool_free {
        return Decision::Admit;
    }
    if req.ram_mb > pool_free {
        return Decision::Queue {
            axis: Axis::Pool,
            reason: "Queued: AutoCloud is full right now; it starts when room frees up.".into(),
        };
    }
    let over = after.saturating_sub(agent_limit);
    let used_after = pool.capacity_ram_mb.saturating_sub(pool_free).saturating_add(req.ram_mb);
    if over <= c.burst_ram_mb && pool.burst_room(used_after) {
        return Decision::Burst { over_mb: over };
    }
    Decision::Queue {
        axis: Axis::Ram,
        reason: format!(
            "Queued: your agent machines use {} and the {} plan allows {} of active RAM at once{}. \
             It starts when one pauses or finishes.{}",
            gb(u.agent_ram_mb),
            req.tier.name(),
            gb(c.active_ram_mb),
            if u.interactive_mb > 0 {
                format!(" ({} kept for your own machine)", gb(u.interactive_mb))
            } else {
                String::new()
            },
            upgrade_note(req.tier)
        ),
    }
}

/// Agent machines to pause to disk for `need_mb`: burst machines first (newest first), then the
/// newest agent machines of whoever holds the most agent RAM. `None` when even that is short.
fn reclaim(need_mb: u64, machines: &[Machine]) -> Option<Vec<String>> {
    let mut by_user: BTreeMap<&str, u64> = BTreeMap::new();
    for m in machines.iter().filter(|m| m.kind == Kind::Agent && m.state.holds_ram()) {
        let t = by_user.entry(&m.user).or_default();
        *t = t.saturating_add(m.ram_mb);
    }
    let mut order: Vec<&Machine> =
        machines.iter().filter(|m| m.kind == Kind::Agent && m.state.holds_ram()).collect();
    order.sort_by(|a, b| {
        b.burst
            .cmp(&a.burst)
            .then(by_user.get(b.user.as_str()).cmp(&by_user.get(a.user.as_str())))
            .then(b.seq.cmp(&a.seq))
    });
    let mut freed = 0;
    let mut pause = Vec::new();
    for m in order {
        if freed >= need_mb {
            break;
        }
        freed = freed.saturating_add(m.ram_mb);
        pause.push(m.id.clone());
    }
    (freed >= need_mb).then_some(pause)
}

/// Starts waiting on a cap, served interactive first, then users round-robin, FIFO within a user.
#[derive(Clone, Debug, Default)]
pub struct Queue {
    items: VecDeque<Request>,
    next_seq: u64,
}

impl Queue {
    pub fn push(&mut self, req: Request) {
        self.items.push_back(req);
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    pub fn queued_for(&self, user: &str) -> usize {
        self.items.iter().filter(|r| r.user == user).count()
    }

    /// Admits every start that fits now into `machines` (as provisioning; reclaimed machines go
    /// to `PausedToDisk`) and returns what was admitted with its decision. A refused start leaves
    /// the queue with its decision.
    pub fn drain(&mut self, machines: &mut Vec<Machine>, pool: Pool) -> Vec<(Request, Decision)> {
        self.next_seq =
            self.next_seq.max(machines.iter().map(|m| m.seq.saturating_add(1)).max().unwrap_or(0));
        let mut out = Vec::new();
        // Interactive starts first, in arrival order.
        let mut i = 0;
        while let Some(head) = self.items.get(i) {
            if head.kind == Kind::Interactive {
                let d = decide(head, machines, pool);
                if d.admitted() || matches!(d, Decision::Refuse { .. }) {
                    if let Some(req) = self.items.remove(i) {
                        self.apply(&req, &d, machines);
                        out.push((req, d));
                    }
                    continue;
                }
            }
            i = i.saturating_add(1);
        }
        // Then one agent start per user per round, until no user's head fits.
        loop {
            let mut progressed = false;
            let mut seen: Vec<String> = Vec::new();
            let mut i = 0;
            while let Some(head) = self.items.get(i) {
                if seen.contains(&head.user) {
                    i = i.saturating_add(1);
                    continue;
                }
                seen.push(head.user.clone());
                let d = decide(head, machines, pool);
                if d.admitted() || matches!(d, Decision::Refuse { .. }) {
                    if let Some(req) = self.items.remove(i) {
                        self.apply(&req, &d, machines);
                        out.push((req, d));
                    }
                    progressed = true;
                } else {
                    i = i.saturating_add(1);
                }
            }
            if !progressed {
                return out;
            }
        }
    }

    fn apply(&mut self, req: &Request, d: &Decision, machines: &mut Vec<Machine>) {
        if !d.admitted() {
            return;
        }
        if let Decision::Reclaim { pause } = d {
            for m in machines.iter_mut().filter(|m| pause.contains(&m.id)) {
                m.state = State::PausedToDisk;
                m.burst = false;
            }
        }
        machines.push(Machine {
            id: req.id.clone(),
            user: req.user.clone(),
            kind: req.kind,
            state: State::Provisioning,
            ram_mb: req.ram_mb,
            disk_mb: req.disk_mb,
            burst: matches!(d, Decision::Burst { .. }),
            seq: self.next_seq,
        });
        self.next_seq = self.next_seq.saturating_add(1);
    }
}

/// The usage view a user sees: active RAM against the cap, machines, disk, and what waits.
pub fn usage_view(user: &str, tier: Tier, machines: &[Machine], queue: &Queue) -> Value {
    let c = caps(tier);
    let u = usage(user, machines);
    json!({
        "tier": tier.name(),
        "activeRamMb": u.active_ram_mb,
        "capRamMb": c.active_ram_mb,
        "burstRamMb": c.burst_ram_mb,
        "interactiveRamMb": u.interactive_mb,
        "activeAgentMachines": u.active_agents,
        "capMachines": c.machines,
        "diskMb": u.disk_mb,
        "capDiskMb": c.disk_mb,
        "queued": queue.queued_for(user),
    })
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
