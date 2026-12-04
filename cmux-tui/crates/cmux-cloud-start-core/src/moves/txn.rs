//! Cloud moves and starts as transactions (RFD draft `cloud-moves-as-transactions`): one holder per
//! chat named by an epoch, and every move or start as a durable intent that a reconciler drives to
//! done or rolls back.
//!
//! Leo, 2026-12-04: "i want to be able to just rapid click toggle on/off any machine any whatever
//! the rendering state doesn't change interactivity doesn't change because my local can still be
//! the fallback or the cloud can still be the fallback depending on what's most reliable source of
//! truth at the instant like in between tool calls etc it should be able to go".
//!
//! Pure. The daemon keeps a [`ChatMoves`] per chat on disk (it is `Serialize`), tells it what it
//! observed ([`ChatMoves::observe`]) and runs what [`ChatMoves::next`] asks for. The rules:
//!
//! - **One holder, by epoch.** The holder runs turns and appends to the log; every write carries
//!   the writer's epoch and [`Fence::admit`] refuses one lower than the newest seen. The holder
//!   changes only by [`Witness::cas`], one compare-and-set of `(epoch, place)`.
//! - **Every click is an intent** with an idempotency key. The same key returns the same intent.
//!   A new key bumps the chat's generation and supersedes the last intent: the newest target wins.
//!   A superseded intent's work is parked (its machine and replica kept warm for the next click to
//!   the same side), never torn down mid-turn.
//! - **The holder keeps running until the switch.** The switch waits for the target's replica to
//!   reach the log's head and for a turn boundary (or a point between tool calls); the composer is
//!   never blocked, because a prompt is just an append on the current holder.
//! - **Saga.** Every phase before [`Phase::Switched`] has a compensation; the switch is the pivot;
//!   after it the intent only goes forward. A crash before the pivot rolls back, never "partly
//!   copied".
//! - **Dividers.** The transcript gets one handoff divider per real switch (cmux#72561's inline
//!   divider), at the seq where the holder changed. A click whose target is already the holder ends
//!   at once with no switch and no divider, so a burst of toggles never spams dividers.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// The ownership epoch: only goes up; the holder of the highest one is the chat's source of truth.
pub type Epoch = u64;

/// Where a chat runs.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Place {
    /// The person's own computer.
    Local,
    /// A Cloud machine, by id.
    Cloud(String),
}

/// Which side a click asks for. A Cloud click names no machine: [`Action::Claim`] picks one.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Target {
    Local,
    Cloud,
}

impl Target {
    /// Whether `place` is on this side.
    pub fn holds(self, place: &Place) -> bool {
        matches!((self, place), (Target::Local, Place::Local) | (Target::Cloud, Place::Cloud(_)))
    }
}

/// The chat's holder: the place that may run it, and the epoch it holds.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Holder {
    pub epoch: Epoch,
    pub place: Place,
}

/// Why a write or a switch was refused.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Fenced {
    /// The writer's epoch is older than the newest seen: it is no longer the holder.
    StaleEpoch { wrote: Epoch, current: Epoch },
    /// The writer holds the epoch number but is not the place that holds it.
    WrongPlace { epoch: Epoch },
}

/// A fencing token check, kept by everything a holder writes to (the chat log, the projection
/// writer, the agent runner). Kleppmann's rule: refuse a token lower than one already seen.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Fence {
    pub seen: Epoch,
}

impl Fence {
    /// Admits a write carrying `epoch`, raising the newest seen; refuses an older one.
    pub fn admit(&mut self, epoch: Epoch) -> Result<(), Fenced> {
        if epoch < self.seen {
            return Err(Fenced::StaleEpoch { wrote: epoch, current: self.seen });
        }
        self.seen = epoch;
        Ok(())
    }
}

/// The witness register: the one place the switch is decided (cmux-platform's moves row in
/// production). A Mac that sleeps mid-switch never blocks it, and a target never runs on a guess.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Witness {
    pub holder: Holder,
}

impl Witness {
    /// A new chat held at `place`, epoch 1.
    pub fn new(place: Place) -> Self {
        Self { holder: Holder { epoch: 1, place } }
    }

    /// The switch: `(expect + 1, to)` if the epoch is still `expect`, else refused with the
    /// current one. Atomic in the register; the pivot of every move.
    pub fn cas(&mut self, expect: Epoch, to: Place) -> Result<Holder, Fenced> {
        if self.holder.epoch != expect {
            return Err(Fenced::StaleEpoch { wrote: expect, current: self.holder.epoch });
        }
        self.holder = Holder { epoch: expect + 1, place: to };
        Ok(self.holder.clone())
    }

    /// Whether `place` holding `epoch` may write now.
    pub fn may_write(&self, place: &Place, epoch: Epoch) -> Result<(), Fenced> {
        if epoch < self.holder.epoch {
            return Err(Fenced::StaleEpoch { wrote: epoch, current: self.holder.epoch });
        }
        if *place != self.holder.place {
            return Err(Fenced::WrongPlace { epoch });
        }
        Ok(())
    }
}

/// Where an intent stands. Its order is the saga's order up to [`Phase::Done`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Phase {
    /// Written; the constraint check (profile, build, sandbox, plan) not answered yet.
    Pending,
    /// The target said yes before any side effect.
    Admitted,
    /// A machine is claimed for it (a running spare, a paused one, or a new one).
    Claimed,
    /// The folder's projection manifest is on the target.
    Projected,
    /// The target's replica of the log reached the head as last read.
    Replicated,
    /// The target's agent started and its sandbox canary passed.
    Warm,
    /// The pivot: the witness moved the epoch to the target.
    Switched,
    /// The chat's tab is open at the new place.
    Attached,
    /// Ended: at the target, or the target was already the holder.
    Done,
    /// Superseded before the pivot; its machine and replica are kept warm for its lease.
    Parked,
    /// Superseded; nothing of it is held (released, or handed to a newer intent).
    Superseded,
    /// The target refused it before any side effect, with its code.
    Refused,
    /// Failed before the pivot: its compensations are running.
    RollingBack,
    /// Failed before the pivot and compensated: the chat never left.
    RolledBack,
}

impl Phase {
    /// No more work will run for it.
    pub fn ended(self) -> bool {
        matches!(self, Phase::Done | Phase::Superseded | Phase::Refused | Phase::RolledBack)
    }

    /// Past the pivot: it only goes forward.
    pub fn past_pivot(self) -> bool {
        matches!(self, Phase::Switched | Phase::Attached | Phase::Done)
    }

    /// The wire name.
    pub fn name(self) -> &'static str {
        match self {
            Phase::Pending => "pending",
            Phase::Admitted => "admitted",
            Phase::Claimed => "claimed",
            Phase::Projected => "projected",
            Phase::Replicated => "replicated",
            Phase::Warm => "warm",
            Phase::Switched => "switched",
            Phase::Attached => "attached",
            Phase::Done => "done",
            Phase::Parked => "parked",
            Phase::Superseded => "superseded",
            Phase::Refused => "refused",
            Phase::RollingBack => "rollingBack",
            Phase::RolledBack => "rolledBack",
        }
    }
}

/// What undoes a step before the pivot.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Compensation {
    /// Give the claimed machine back to the spare pool (or pause it).
    ReleaseMachine(String),
    /// Drop the folder projection on the machine.
    DropProjection(Place),
    /// Stop the target's warmed agent.
    StopAgent(Place),
}

/// One move or start: durable from the click until it ends.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Intent {
    /// The client's idempotency key, one per click.
    pub key: String,
    /// The chat's generation when it was written; the newest generation wins.
    pub generation: u64,
    pub target: Target,
    /// The holder's epoch it was written against (moved on when another intent switched).
    pub from_epoch: Epoch,
    pub phase: Phase,
    /// The place it moves the chat to, once known (Local at once; Cloud at claim).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub place: Option<Place>,
    /// The target replica's last seq.
    #[serde(default)]
    pub replica_seq: u64,
    /// What undoes what it did so far, in the order it was done.
    #[serde(default)]
    pub compensations: Vec<Compensation>,
    /// The refusal's or failure's code.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub why: Option<String>,
    /// Milliseconds (the caller's clock) at each phase it reached, for the latency budget.
    #[serde(default)]
    pub phase_at_ms: BTreeMap<String, u64>,
}

impl Intent {
    fn enter(&mut self, phase: Phase, now_ms: u64) {
        self.phase = phase;
        self.phase_at_ms.entry(phase.name().to_owned()).or_insert(now_ms);
    }
}

/// What the reconciler asks the daemon to do next for the newest intent.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Action {
    /// Ask the target side the constraint check (no side effect).
    Admit { key: String, target: Target },
    /// Claim a machine: a running spare, then a paused one, then create (under `key`).
    Claim { key: String },
    /// Put the projection manifest on `place`.
    Project { key: String, place: Place },
    /// Stream the log to `place` from `from_seq` up to the head.
    Replicate { key: String, place: Place, from_seq: u64 },
    /// Start the agent on `place` and run its sandbox canary.
    Warm { key: String, place: Place },
    /// At the next turn boundary or between tool calls: CAS the witness from `expect` to `place`.
    Switch { key: String, expect: Epoch, place: Place },
    /// Open the chat's tab at the new place.
    Attach { key: String, place: Place },
    /// Run these compensations of `key`.
    Compensate { key: String, steps: Vec<Compensation> },
}

/// What the daemon observed.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Observed {
    Admitted,
    Refused {
        code: String,
    },
    Claimed {
        machine: String,
    },
    Projected,
    /// The target's replica reached `seq`.
    Replicated {
        seq: u64,
    },
    Warm,
    /// The witness CAS answered (it applies even when the intent was superseded meanwhile).
    Switched {
        holder: Holder,
    },
    /// The witness refused the CAS: someone else switched first.
    SwitchRefused {
        current: Holder,
    },
    Attached,
    /// A step before the pivot failed.
    Failed {
        code: String,
    },
    /// The compensations asked for ran.
    Compensated,
}

/// What the composer chip says: a function of the newest intent and the holder, so "already
/// moving" and "already on Cloud" can never disagree.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Chip {
    /// On this side now, with no move under way.
    On(Place),
    /// On `from` now (it keeps running there) and moving to `to`.
    Moving { from: Place, to: Target },
    /// The last click did not move it; it runs at `on`.
    NotMoved { on: Place, why: String },
}

/// A chat's moves: its holder, the epoch it last saw, and its intents by key.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatMoves {
    pub holder: Holder,
    pub generation: u64,
    /// The log's head seq on the holder.
    pub head_seq: u64,
    pub intents: BTreeMap<String, Intent>,
    /// The seqs at which the holder switched: one handoff divider each.
    pub dividers: Vec<u64>,
}

impl ChatMoves {
    pub fn new(holder: Holder) -> Self {
        Self { holder, generation: 0, head_seq: 0, intents: BTreeMap::new(), dividers: Vec::new() }
    }

    /// The newest intent, by generation.
    pub fn newest(&self) -> Option<&Intent> {
        self.intents.values().max_by_key(|i| i.generation)
    }

    fn newest_key(&self) -> Option<String> {
        self.newest().map(|i| i.key.clone())
    }

    /// A click (or Auto, Evacuate, `cmux move`): writes an intent and returns it. The same key
    /// returns the intent it made. A new key supersedes the previous one: its work before the
    /// pivot is parked; a target that is already the holder ends at once with no switch.
    pub fn submit(&mut self, key: &str, target: Target, now_ms: u64) -> Intent {
        if let Some(existing) = self.intents.get(key) {
            return existing.clone();
        }
        self.generation += 1;
        for old in self.intents.values_mut() {
            // Only work not yet past the pivot and not rolling back is parked: a rollback runs out.
            if old.phase < Phase::Switched {
                let holds_work = old.place.as_ref().is_some_and(|p| *p != self.holder.place)
                    && old.phase >= Phase::Claimed;
                old.phase = if holds_work { Phase::Parked } else { Phase::Superseded };
            }
        }
        let mut intent = Intent {
            key: key.to_owned(),
            generation: self.generation,
            target,
            from_epoch: self.holder.epoch,
            phase: Phase::Pending,
            place: None,
            replica_seq: 0,
            compensations: Vec::new(),
            why: None,
            phase_at_ms: BTreeMap::new(),
        };
        intent.phase_at_ms.insert(Phase::Pending.name().to_owned(), now_ms);
        if target.holds(&self.holder.place) {
            intent.place = Some(self.holder.place.clone());
            intent.enter(Phase::Done, now_ms);
        } else if let Some(old) = self.adoptable(target).and_then(|k| self.intents.get_mut(&k)) {
            // A parked intent to the same side hands over its machine and replica: a burst of
            // toggles reuses one warm Cloud machine instead of claiming one per click.
            intent.place = old.place.clone();
            intent.replica_seq = old.replica_seq;
            intent.compensations = std::mem::take(&mut old.compensations);
            let phase = old.phase_reached();
            old.phase = Phase::Superseded;
            intent.enter(Phase::Admitted, now_ms);
            if phase > Phase::Admitted {
                intent.enter(phase.min(Phase::Warm), now_ms);
            }
        } else if target == Target::Local {
            intent.place = Some(Place::Local);
        }
        self.intents.insert(key.to_owned(), intent.clone());
        intent
    }

    /// The parked intent to `target`'s side holding the most work, if one.
    fn adoptable(&self, target: Target) -> Option<String> {
        self.intents
            .values()
            .filter(|i| {
                i.phase == Phase::Parked
                    && i.target == target
                    && i.place.as_ref().is_some_and(|p| *p != self.holder.place)
            })
            .max_by_key(|i| (i.phase_reached(), i.generation))
            .map(|i| i.key.clone())
    }

    /// A new prompt or event appended on the holder by a writer at `place` holding `epoch`. Never
    /// waits on a move: refused only for a writer that is not the holder.
    pub fn append(&mut self, place: &Place, epoch: Epoch) -> Result<u64, Fenced> {
        if epoch < self.holder.epoch {
            return Err(Fenced::StaleEpoch { wrote: epoch, current: self.holder.epoch });
        }
        if *place != self.holder.place {
            return Err(Fenced::WrongPlace { epoch });
        }
        self.head_seq += 1;
        Ok(self.head_seq)
    }

    /// Records what the daemon observed for intent `key`.
    pub fn observe(&mut self, key: &str, what: Observed, now_ms: u64) {
        if let Observed::Switched { holder } = &what {
            self.switched(key, holder.clone(), now_ms);
            return;
        }
        let head = self.head_seq;
        let Some(intent) = self.intents.get_mut(key) else { return };
        match what {
            Observed::Admitted if intent.phase == Phase::Pending => {
                intent.enter(Phase::Admitted, now_ms);
                if intent.target == Target::Local {
                    // Nothing to claim on the person's own computer.
                    intent.enter(Phase::Claimed, now_ms);
                }
            }
            Observed::Refused { code } if intent.phase == Phase::Pending => {
                intent.why = Some(code);
                intent.enter(Phase::Refused, now_ms);
            }
            Observed::Claimed { machine } if intent.phase == Phase::Admitted => {
                intent.compensations.push(Compensation::ReleaseMachine(machine.clone()));
                intent.place = Some(Place::Cloud(machine));
                intent.enter(Phase::Claimed, now_ms);
            }
            Observed::Projected if intent.phase == Phase::Claimed => {
                if let Some(place) = intent.place.clone() {
                    intent.compensations.push(Compensation::DropProjection(place));
                }
                intent.enter(Phase::Projected, now_ms);
            }
            Observed::Replicated { seq } => {
                intent.replica_seq = intent.replica_seq.max(seq);
                if intent.phase == Phase::Projected && intent.replica_seq >= head {
                    intent.enter(Phase::Replicated, now_ms);
                }
            }
            Observed::Warm if intent.phase == Phase::Replicated => {
                if let Some(place) = intent.place.clone() {
                    intent.compensations.push(Compensation::StopAgent(place));
                }
                intent.enter(Phase::Warm, now_ms);
            }
            Observed::SwitchRefused { current } => {
                self.holder = current;
                self.rebase();
            }
            Observed::Attached if intent.phase == Phase::Switched => {
                intent.enter(Phase::Attached, now_ms);
                intent.enter(Phase::Done, now_ms);
            }
            Observed::Failed { code } if !intent.phase.past_pivot() && !intent.phase.ended() => {
                intent.why = Some(code);
                intent.enter(Phase::RollingBack, now_ms);
            }
            Observed::Compensated => {
                intent.compensations.clear();
                match intent.phase {
                    Phase::RollingBack => intent.enter(Phase::RolledBack, now_ms),
                    Phase::Parked => intent.phase = Phase::Superseded,
                    _ => {}
                }
            }
            _ => {}
        }
    }

    /// The witness moved the holder (by `key`'s CAS, or anyone's): the new holder is the source of
    /// truth; one divider at the head; every open intent is re-read against it.
    fn switched(&mut self, key: &str, holder: Holder, now_ms: u64) {
        if holder.epoch <= self.holder.epoch {
            return;
        }
        let changed_place = holder.place != self.holder.place;
        self.holder = holder;
        if changed_place {
            self.dividers.push(self.head_seq);
        }
        let newest = self.newest_key();
        if let Some(intent) = self.intents.get_mut(key) {
            // The machine is the holder now: nothing of it is compensated any more. A switch whose
            // click was superseded while its CAS flew still happened; the newest intent goes on
            // from the new holder.
            intent.compensations.clear();
            if Some(key) == newest.as_deref() {
                intent.enter(Phase::Switched, now_ms);
            } else {
                intent.phase = Phase::Superseded;
            }
        }
        self.rebase();
    }

    /// Re-reads every open intent against the holder: one whose side now holds the chat is done
    /// (a newest one) or superseded; the rest move their `from_epoch` on.
    fn rebase(&mut self) {
        let epoch = self.holder.epoch;
        let holder = self.holder.place.clone();
        let newest = self.newest_key();
        for intent in self.intents.values_mut() {
            if intent.phase.ended() || intent.phase.past_pivot() {
                continue;
            }
            intent.from_epoch = epoch;
            if !intent.target.holds(&holder) || intent.phase == Phase::RollingBack {
                continue;
            }
            let is_newest = Some(&intent.key) == newest.as_ref();
            if intent.place.as_ref().is_some_and(|p| *p != holder)
                && !intent.compensations.is_empty()
            {
                // Its side holds the chat on another machine: what it claimed is kept warm for
                // its lease, then released.
                intent.phase = Phase::Parked;
            } else {
                intent.compensations.clear();
                intent.place = Some(holder.clone());
                intent.phase = if is_newest { Phase::Done } else { Phase::Superseded };
            }
        }
    }

    /// The reconciler: what to do next for the newest intent, and the compensations of parked
    /// ones past their lease (`lease_ms`). Level-triggered: the same state asks the same thing,
    /// so a daemon that restarts just asks again.
    pub fn next(&self, at_boundary: bool, now_ms: u64, lease_ms: u64) -> Vec<Action> {
        let mut out = Vec::new();
        let newest = self.newest_key();
        for intent in self.intents.values() {
            let key = intent.key.clone();
            if Some(&key) != newest.as_ref() {
                let parked_at = intent.phase_at_ms.values().max().copied().unwrap_or(0);
                if intent.phase == Phase::Parked
                    && now_ms.saturating_sub(parked_at) >= lease_ms
                    && !intent.compensations.is_empty()
                {
                    out.push(Action::Compensate { key, steps: rev(&intent.compensations) });
                } else if intent.phase == Phase::RollingBack {
                    out.push(Action::Compensate { key, steps: rev(&intent.compensations) });
                }
                continue;
            }
            let place = intent.place.clone();
            match (intent.phase, place) {
                (Phase::Pending, _) => out.push(Action::Admit { key, target: intent.target }),
                (Phase::Admitted, _) => out.push(Action::Claim { key }),
                (Phase::Claimed, Some(place)) => out.push(Action::Project { key, place }),
                (Phase::Projected, Some(place)) => {
                    out.push(Action::Replicate { key, place, from_seq: intent.replica_seq })
                }
                (Phase::Replicated, Some(place)) => out.push(Action::Warm { key, place }),
                (Phase::Warm, Some(place)) if intent.replica_seq < self.head_seq => {
                    out.push(Action::Replicate { key, place, from_seq: intent.replica_seq })
                }
                (Phase::Warm, Some(place)) if at_boundary => {
                    out.push(Action::Switch { key, expect: self.holder.epoch, place })
                }
                (Phase::Switched, Some(place)) => out.push(Action::Attach { key, place }),
                (Phase::RollingBack, _) => {
                    out.push(Action::Compensate { key, steps: rev(&intent.compensations) })
                }
                _ => {}
            }
        }
        out
    }

    /// The chip, from the newest intent and the holder.
    pub fn chip(&self) -> Chip {
        let on = self.holder.place.clone();
        match self.newest() {
            Some(i) if !i.phase.ended() && !i.phase.past_pivot() && i.phase != Phase::Parked => {
                Chip::Moving { from: on, to: i.target }
            }
            Some(i) if matches!(i.phase, Phase::Refused | Phase::RolledBack) => {
                Chip::NotMoved { on, why: i.why.clone().unwrap_or_default() }
            }
            _ => Chip::On(on),
        }
    }
}

impl Intent {
    /// The furthest saga phase it reached (for a parked one: what it holds).
    fn phase_reached(&self) -> Phase {
        [Phase::Warm, Phase::Replicated, Phase::Projected, Phase::Claimed, Phase::Admitted]
            .into_iter()
            .find(|p| self.phase_at_ms.contains_key(p.name()))
            .unwrap_or(Phase::Pending)
    }
}

fn rev(steps: &[Compensation]) -> Vec<Compensation> {
    steps.iter().rev().cloned().collect()
}

#[cfg(test)]
#[path = "txn_tests.rs"]
mod tests;
