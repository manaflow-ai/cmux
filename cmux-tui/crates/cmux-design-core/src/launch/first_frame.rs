//! The launch's first-frame gate (CmuxNextDesign/Launch/FirstFrameGate.swift): work that waits
//! for the first window frame to reach the screen, the backstop that opens the gate on a launch
//! that never draws one, the after-open steps run one per frame commit, and `FirstFrameHold`'s
//! one held piece of work.
//!
//! Both are state machines over the app's reports (`whenOpen`, `open`, a frame commit, time
//! passing); the effects name the work to run by the app's own ids. Stays in Swift: the closures,
//! `AfterFrameCommit` (the CATransaction completion that reports a commit), `DemandTimer` and the
//! `opened()` continuation (a `whenOpen` that resumes it).

use crate::app::ns;
use serde::{Deserialize, Serialize};

/// A piece of work waiting on the gate.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Waiter {
    /// `whenOpen(_:)`'s work.
    Work { id: String },
    /// `afterOpen(stop:_:)`'s steps (named: `afterOpen(stop:mark:_:)`, marked around each).
    Steps {
        id: String,
        steps: Vec<String>,
        #[serde(default)]
        marked: bool,
    },
}

/// After-open steps the gate runs, one per frame commit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Chain {
    /// The app's id for the `afterOpen` call (its `stop` is asked by it).
    pub id: String,
    /// The steps, first first.
    pub steps: Vec<String>,
    /// The index of the next step to run.
    pub next: usize,
    /// Each step is marked `after_open.NAME_start` and `after_open.NAME_done`.
    pub marked: bool,
}

/// `FirstFrameGate`'s state.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Gate {
    /// The first frame is in (or the backstop fired).
    pub is_open: bool,
    /// The work waiting, in the order given.
    pub waiters: Vec<Waiter>,
    /// After-open chains waiting on the next frame commit, in the order they started.
    pub chains: Vec<Chain>,
    /// The machine's clock.
    pub now_ns: i64,
    /// When the backstop opens the gate; none: not armed.
    pub backstop_at_ns: Option<i64>,
}

/// What the app reports.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum GateEvent {
    /// `whenOpen(_:)` or `afterOpen(...)`.
    WhenOpen { waiter: Waiter },
    /// `open()`: the first frame is on the screen.
    Open,
    /// `armBackstop(after:)`.
    ArmBackstop { seconds: f64 },
    /// Time passes.
    Advance { seconds: f64 },
    /// A frame committed (`AfterFrameCommit` ran); `stopped` names the chains whose `stop()`
    /// answers true now.
    Commit {
        #[serde(default)]
        stopped: Vec<String>,
    },
}

/// What the app runs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum GateEffect {
    /// Run this work now.
    Run { id: String },
    /// Run step `index` (its name `step`) of chain `id`.
    Step { id: String, index: usize, step: String },
    /// Record this launch mark.
    Mark { name: String },
}

impl Gate {
    /// Applies one event.
    pub fn apply(&mut self, event: GateEvent, effects: &mut Vec<GateEffect>) {
        match event {
            GateEvent::WhenOpen { waiter } => {
                if self.is_open {
                    self.start(waiter, effects);
                } else {
                    self.waiters.push(waiter);
                }
            }
            GateEvent::Open => self.open(effects),
            GateEvent::ArmBackstop { seconds } => {
                if !self.is_open {
                    // DemandTimer.schedule replaces a pending backstop.
                    self.backstop_at_ns = Some(self.now_ns.saturating_add(ns(seconds)));
                }
            }
            GateEvent::Advance { seconds } => {
                let until = self.now_ns.saturating_add(ns(seconds).max(0));
                if let Some(at) = self.backstop_at_ns.filter(|&at| at <= until) {
                    self.now_ns = at;
                    self.backstop_at_ns = None;
                    self.open(effects);
                }
                self.now_ns = until;
            }
            GateEvent::Commit { stopped } => self.commit(&stopped, effects),
        }
    }

    fn open(&mut self, effects: &mut Vec<GateEffect>) {
        if self.is_open {
            return;
        }
        self.is_open = true;
        self.backstop_at_ns = None;
        for waiter in std::mem::take(&mut self.waiters) {
            self.start(waiter, effects);
        }
    }

    fn start(&mut self, waiter: Waiter, effects: &mut Vec<GateEffect>) {
        match waiter {
            Waiter::Work { id } => effects.push(GateEffect::Run { id }),
            // runOnePerPass: an empty list runs nothing; else the first step waits on a commit.
            Waiter::Steps { id, steps, marked } => {
                if !steps.is_empty() {
                    self.chains.push(Chain { id, steps, next: 0, marked });
                }
            }
        }
    }

    fn commit(&mut self, stopped: &[String], effects: &mut Vec<GateEffect>) {
        // Each chain's next step was asked for at its last commit: a step's own steps (a chain
        // started by a step) wait for the commit after this one.
        for mut chain in std::mem::take(&mut self.chains) {
            if stopped.contains(&chain.id) {
                continue;
            }
            let Some(step) = chain.steps.get(chain.next).cloned() else { continue };
            let index = chain.next;
            if chain.marked {
                effects.push(GateEffect::Mark { name: format!("after_open.{step}_start") });
            }
            effects.push(GateEffect::Step { id: chain.id.clone(), index, step: step.clone() });
            if chain.marked {
                effects.push(GateEffect::Mark { name: format!("after_open.{step}_done") });
            }
            chain.next += 1;
            if chain.next < chain.steps.len() {
                self.chains.push(chain);
            }
        }
    }
}

/// `FirstFrameHold`'s state: the one piece of work it holds.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Hold {
    /// The held work's id.
    pub held: Option<String>,
    /// The gate opened; the held work runs at the next commit.
    pub gate_opened: bool,
}

/// The gate a hold's `run(after:)` is given.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GateIs {
    /// No gate (tests, a window with none).
    None,
    /// A gate not yet open.
    Closed,
    /// An open gate.
    Open,
}

/// What the app reports to a hold.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum HoldEvent {
    /// `run(after:_:)`.
    Run { id: String, gate: GateIs },
    /// The gate the held work waits on opened.
    GateOpened,
    /// A frame committed.
    Commit,
    /// `runNow()`.
    RunNow,
}

/// What a hold does with the work it is given.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum HoldEffect {
    /// Run this work now.
    Run { id: String },
    /// This work is dropped: another was held.
    Drop { id: String },
}

impl Hold {
    /// Applies one event.
    pub fn apply(&mut self, event: HoldEvent, effects: &mut Vec<HoldEffect>) {
        match event {
            HoldEvent::Run { id, gate } => {
                if self.held.is_some() {
                    effects.push(HoldEffect::Drop { id });
                    return;
                }
                if gate != GateIs::Closed {
                    effects.push(HoldEffect::Run { id });
                    return;
                }
                self.held = Some(id);
                self.gate_opened = false;
            }
            HoldEvent::GateOpened => {
                if self.held.is_some() {
                    self.gate_opened = true;
                }
            }
            HoldEvent::Commit => {
                if self.gate_opened {
                    self.gate_opened = false;
                    self.run_now(effects);
                }
            }
            HoldEvent::RunNow => self.run_now(effects),
        }
    }

    fn run_now(&mut self, effects: &mut Vec<HoldEffect>) {
        if let Some(id) = self.held.take() {
            effects.push(HoldEffect::Run { id });
        }
    }
}
