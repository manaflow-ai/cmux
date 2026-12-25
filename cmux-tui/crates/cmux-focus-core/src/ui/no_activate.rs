//! The no-activate keyboard guard (Swift `NoActivateKeyboardGuard`): when the
//! app comes to the front with no sign the person asked for it (no click,
//! no Command held, no reopen, no Space switch, no recent input), the
//! activation is given back to the app they were in.
//!
//! The state is plain data the app round-trips; each event reads the host's
//! facts (`HostReading`) and answers the effects to apply, in order. The app
//! keeps the `NSRunningApplication` it hands back to and the timer: a
//! [`Effect::Schedule`] asks for a [`Event::SettleWait`] with its generation
//! after `delay_ns`.

use serde::{Deserialize, Serialize};

const MS: i64 = 1_000_000;
/// How recent input must be to count as the reason for an activation.
pub const USER_INPUT_WINDOW_NS: i64 = 1_000 * MS;
/// How long an activation waits for its click, reopen or Space switch.
pub const INTENT_ARRIVAL_WINDOW_NS: i64 = 300 * MS;
/// After launch, activations give back without waiting, and Space switches
/// are not intent.
pub const LAUNCH_ACTIVATION_GRACE_NS: i64 = 2_000 * MS;
/// The give-backs kept for inspection.
pub const KEPT_GIVE_BACKS: usize = 32;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Trigger {
    AppActivated,
    WindowKey,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GiveBack {
    pub trigger: Trigger,
    pub cause: String,
    pub restored_to: Option<i32>,
}

/// The facts the app reads when an event arrives.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HostReading {
    pub mouse_button_down: bool,
    pub command_held: bool,
    pub is_app_active: bool,
    pub now_ns: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Event {
    Start,
    BeginOtherAppActivation,
    #[serde(rename_all = "camelCase")]
    OtherAppActivated {
        #[serde(default)]
        pid: Option<i32>,
        #[serde(default)]
        sequence: Option<u64>,
    },
    UserInput {
        #[serde(default = "yes")]
        pointer: bool,
    },
    ReopenRequested,
    ActiveSpaceChanged,
    AppDidBecomeActive,
    WindowDidBecomeKey,
    AppDidResignActive,
    SettleWait {
        generation: u64,
    },
    SetEnabled {
        enabled: bool,
    },
    #[serde(rename_all = "camelCase")]
    IgnoreHeldInputUntil {
        #[serde(default)]
        until_ns: Option<i64>,
    },
}

fn yes() -> bool {
    true
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Effect {
    /// Give the activation back to the previous app, then report the give-back.
    #[serde(rename_all = "camelCase")]
    GiveBack { trigger: Trigger, cause: String, restored_to: Option<i32> },
    /// The same activation's other notification: give it back again, uncounted.
    StepAside,
    /// The person chose this activation (`onUserChose`).
    Chose,
    /// Send `SettleWait { generation }` after `delay_ns`.
    #[serde(rename_all = "camelCase")]
    Schedule { delay_ns: i64, generation: u64 },
}

/// What one event answers besides its effects.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Answer {
    pub effects: Vec<Effect>,
    /// `BeginOtherAppActivation`'s sequence.
    pub sequence: Option<u64>,
    /// `OtherAppActivated`: whether the app takes it as the previous app.
    pub accepted: Option<bool>,
}

/// Exclusive lifecycle phase of [`NoActivateGuard`].
///
/// Replaces the loosely coupled `is_enabled`, `in_chosen_activation`,
/// `in_given_back_activation`, `waiting_trigger`, and `wait_started_at_ns`
/// fields so impossible states (such as waiting while disabled or waiting while
/// already given back) cannot be represented.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ActivationPhase {
    Disabled,
    #[default]
    Inactive,
    Waiting {
        trigger: Trigger,
        started_at_ns: i64,
        generation: u64,
    },
    Chosen,
    GivenBack,
}

impl ActivationPhase {
    pub fn phase_label(self) -> &'static str {
        match self {
            Self::Disabled => "disabled",
            Self::Inactive => "inactive",
            Self::Waiting { .. } => "waiting",
            Self::Chosen => "chosen",
            Self::GivenBack => "given_back",
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(from = "NoActivateGuardWire", into = "NoActivateGuardWire")]
pub struct NoActivateGuard {
    pub give_backs: std::collections::VecDeque<GiveBack>,
    pub total_give_backs: u64,
    pub previous_app_pid: Option<i32>,
    pub pending_application_sequence: u64,
    pub phase: ActivationPhase,
    pub next_wait_generation: u64,
    pub ignores_held_input_until_ns: Option<i64>,
    pub last_user_input_ns: Option<i64>,
    pub last_reopen_ns: Option<i64>,
    pub last_space_change_ns: Option<i64>,
    pub launch_activation_until_ns: Option<i64>,
}

/// Wire snapshot DTO preserving the exact camelCase JSON shape exchanged with
/// the macOS app over `focus_ui_no_activate`.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct NoActivateGuardWire {
    give_backs: std::collections::VecDeque<GiveBack>,
    total_give_backs: u64,
    previous_app_pid: Option<i32>,
    pending_application_sequence: u64,
    is_enabled: bool,
    ignores_held_input_until_ns: Option<i64>,
    last_user_input_ns: Option<i64>,
    last_reopen_ns: Option<i64>,
    last_space_change_ns: Option<i64>,
    in_chosen_activation: bool,
    wait_started_at_ns: Option<i64>,
    launch_activation_until_ns: Option<i64>,
    in_given_back_activation: bool,
    waiting_trigger: Option<Trigger>,
    wait_generation: u64,
}

impl Default for NoActivateGuardWire {
    fn default() -> Self {
        Self {
            give_backs: std::collections::VecDeque::new(),
            total_give_backs: 0,
            previous_app_pid: None,
            pending_application_sequence: 0,
            is_enabled: true,
            ignores_held_input_until_ns: None,
            last_user_input_ns: None,
            last_reopen_ns: None,
            last_space_change_ns: None,
            in_chosen_activation: false,
            wait_started_at_ns: None,
            launch_activation_until_ns: None,
            in_given_back_activation: false,
            waiting_trigger: None,
            wait_generation: 0,
        }
    }
}

impl From<NoActivateGuardWire> for NoActivateGuard {
    fn from(wire: NoActivateGuardWire) -> Self {
        let (phase, next_wait_generation) = if !wire.is_enabled {
            let next_gen = if wire.waiting_trigger.is_some() {
                wire.wait_generation.wrapping_add(1)
            } else {
                wire.wait_generation
            };
            (ActivationPhase::Disabled, next_gen)
        } else if wire.in_chosen_activation {
            (ActivationPhase::Chosen, wire.wait_generation)
        } else if wire.in_given_back_activation {
            (ActivationPhase::GivenBack, wire.wait_generation)
        } else if let Some(trigger) = wire.waiting_trigger {
            (
                ActivationPhase::Waiting {
                    trigger,
                    started_at_ns: wire.wait_started_at_ns.unwrap_or(0),
                    generation: wire.wait_generation,
                },
                wire.wait_generation,
            )
        } else {
            (ActivationPhase::Inactive, wire.wait_generation)
        };
        Self {
            give_backs: wire.give_backs,
            total_give_backs: wire.total_give_backs,
            previous_app_pid: wire.previous_app_pid,
            pending_application_sequence: wire.pending_application_sequence,
            phase,
            next_wait_generation,
            ignores_held_input_until_ns: wire.ignores_held_input_until_ns,
            last_user_input_ns: wire.last_user_input_ns,
            last_reopen_ns: wire.last_reopen_ns,
            last_space_change_ns: wire.last_space_change_ns,
            launch_activation_until_ns: wire.launch_activation_until_ns,
        }
    }
}

impl From<NoActivateGuard> for NoActivateGuardWire {
    fn from(guard: NoActivateGuard) -> Self {
        let (
            is_enabled,
            in_chosen_activation,
            in_given_back_activation,
            waiting_trigger,
            wait_started_at_ns,
            wait_generation,
        ) = match guard.phase {
            ActivationPhase::Disabled => {
                (false, false, false, None, None, guard.next_wait_generation)
            }
            ActivationPhase::Inactive => {
                (true, false, false, None, None, guard.next_wait_generation)
            }
            ActivationPhase::Waiting { trigger, started_at_ns, generation } => {
                (true, false, false, Some(trigger), Some(started_at_ns), generation)
            }
            ActivationPhase::Chosen => (true, true, false, None, None, guard.next_wait_generation),
            ActivationPhase::GivenBack => {
                (true, false, true, None, None, guard.next_wait_generation)
            }
        };
        Self {
            give_backs: guard.give_backs,
            total_give_backs: guard.total_give_backs,
            previous_app_pid: guard.previous_app_pid,
            pending_application_sequence: guard.pending_application_sequence,
            is_enabled,
            ignores_held_input_until_ns: guard.ignores_held_input_until_ns,
            last_user_input_ns: guard.last_user_input_ns,
            last_reopen_ns: guard.last_reopen_ns,
            last_space_change_ns: guard.last_space_change_ns,
            in_chosen_activation,
            wait_started_at_ns,
            launch_activation_until_ns: guard.launch_activation_until_ns,
            in_given_back_activation,
            waiting_trigger,
            wait_generation,
        }
    }
}

impl NoActivateGuard {
    /// A guard whose previous app is the frontmost one at launch.
    pub fn new(frontmost_pid: Option<i32>) -> Self {
        NoActivateGuard { previous_app_pid: frontmost_pid, ..Self::default() }
    }

    /// Stable label of the current activation phase for accessibility and debug inspection.
    pub fn phase_label(&self) -> &'static str {
        self.phase.phase_label()
    }

    /// Whether the guard is currently enabled.
    pub fn is_enabled(&self) -> bool {
        match self.phase {
            ActivationPhase::Disabled => false,
            ActivationPhase::Inactive
            | ActivationPhase::Waiting { .. }
            | ActivationPhase::Chosen
            | ActivationPhase::GivenBack => true,
        }
    }

    /// The give-backs over the guard's life.
    pub fn give_back_count(&self) -> u64 {
        self.total_give_backs
    }

    pub fn handle(&mut self, host: HostReading, event: Event) -> Answer {
        let mut answer = Answer::default();
        let effects = &mut answer.effects;
        match event {
            Event::Start => {
                self.launch_activation_until_ns =
                    Some(host.now_ns.saturating_add(LAUNCH_ACTIVATION_GRACE_NS));
                self.check(host, Trigger::AppActivated, false, effects);
            }
            Event::BeginOtherAppActivation => {
                self.pending_application_sequence =
                    self.pending_application_sequence.wrapping_add(1);
                answer.sequence = Some(self.pending_application_sequence);
            }
            Event::OtherAppActivated { pid, sequence } => {
                let accepted = sequence.is_none_or(|s| s == self.pending_application_sequence);
                if accepted {
                    self.previous_app_pid = pid;
                }
                answer.accepted = Some(accepted);
            }
            Event::UserInput { pointer } => {
                self.last_user_input_ns = Some(host.now_ns);
                if pointer {
                    self.keep_waiting_activation(host, effects);
                }
            }
            Event::ReopenRequested => {
                self.last_reopen_ns = Some(host.now_ns);
                self.keep_waiting_activation(host, effects);
            }
            Event::ActiveSpaceChanged => {
                if self.launch_activation_until_ns.is_some_and(|until| host.now_ns < until) {
                    return answer;
                }
                self.last_space_change_ns = Some(host.now_ns);
                self.keep_waiting_activation(host, effects);
            }
            Event::AppDidBecomeActive => self.check(host, Trigger::AppActivated, true, effects),
            Event::WindowDidBecomeKey => self.check(host, Trigger::WindowKey, true, effects),
            Event::AppDidResignActive => match self.phase {
                ActivationPhase::Disabled => {}
                ActivationPhase::Waiting { generation, .. } => {
                    self.next_wait_generation = generation.wrapping_add(1);
                    self.phase = ActivationPhase::Inactive;
                }
                ActivationPhase::Inactive
                | ActivationPhase::Chosen
                | ActivationPhase::GivenBack => {
                    self.phase = ActivationPhase::Inactive;
                }
            },
            Event::SettleWait { generation } => self.settle_wait(host, generation, effects),
            Event::SetEnabled { enabled } => match (self.phase, enabled) {
                (ActivationPhase::Disabled, true) => {
                    self.phase = ActivationPhase::Inactive;
                }
                (ActivationPhase::Disabled, false) => {}
                (ActivationPhase::Waiting { generation, .. }, false) => {
                    self.next_wait_generation = generation.wrapping_add(1);
                    self.phase = ActivationPhase::Disabled;
                }
                (
                    ActivationPhase::Inactive
                    | ActivationPhase::Chosen
                    | ActivationPhase::GivenBack,
                    false,
                ) => {
                    self.phase = ActivationPhase::Disabled;
                }
                (
                    ActivationPhase::Inactive
                    | ActivationPhase::Waiting { .. }
                    | ActivationPhase::Chosen
                    | ActivationPhase::GivenBack,
                    true,
                ) => {}
            },
            Event::IgnoreHeldInputUntil { until_ns } => self.ignores_held_input_until_ns = until_ns,
        }
        answer
    }

    fn keep_waiting_activation(&mut self, host: HostReading, effects: &mut Vec<Effect>) {
        if !host.is_app_active {
            return;
        }
        match self.phase {
            ActivationPhase::Waiting { generation, .. } => {
                self.next_wait_generation = generation.wrapping_add(1);
                self.chose(effects);
            }
            ActivationPhase::Disabled
            | ActivationPhase::Inactive
            | ActivationPhase::Chosen
            | ActivationPhase::GivenBack => {}
        }
    }

    fn chose(&mut self, effects: &mut Vec<Effect>) {
        self.phase = ActivationPhase::Chosen;
        effects.push(Effect::Chose);
    }

    fn user_intends(&self, host: HostReading, wait_started_at_ns: Option<i64>) -> bool {
        let now = host.now_ns;
        let held_counts = self.ignores_held_input_until_ns.is_none_or(|until| now >= until);
        if held_counts && (host.mouse_button_down || host.command_held) {
            return true;
        }
        let within =
            |at: Option<i64>, window: i64| at.is_some_and(|at| now.saturating_sub(at) <= window);
        if within(self.last_reopen_ns, INTENT_ARRIVAL_WINDOW_NS)
            || within(self.last_space_change_ns, INTENT_ARRIVAL_WINDOW_NS)
        {
            return true;
        }
        let Some(last_input) = self.last_user_input_ns else { return false };
        if now.saturating_sub(last_input) > USER_INPUT_WINDOW_NS {
            return false;
        }
        // Input during the wait: a click ended the wait already, so this is
        // a key typed after the activation began (meant for the person's app).
        wait_started_at_ns.is_none_or(|started| last_input < started)
    }

    fn check(
        &mut self,
        host: HostReading,
        trigger: Trigger,
        waits: bool,
        effects: &mut Vec<Effect>,
    ) {
        if !host.is_app_active {
            return;
        }
        match self.phase {
            // Disabled, or the person already put the app in front (another window becoming key is theirs too).
            ActivationPhase::Disabled | ActivationPhase::Chosen => {}
            ActivationPhase::GivenBack => {
                if self.user_intends(host, None) {
                    self.chose(effects);
                } else {
                    // The same activation's other notification: step aside again, count once.
                    effects.push(Effect::StepAside);
                }
            }
            ActivationPhase::Waiting { started_at_ns, generation, .. } => {
                if self.user_intends(host, Some(started_at_ns)) {
                    self.next_wait_generation = generation.wrapping_add(1);
                    self.chose(effects);
                    return;
                }
                let launching =
                    self.launch_activation_until_ns.is_some_and(|until| host.now_ns < until);
                if !waits || launching {
                    self.next_wait_generation = generation.wrapping_add(1);
                    self.give_back(trigger, effects);
                }
                // Otherwise: the activation's other notification while it waits; one wait settles it.
            }
            ActivationPhase::Inactive => {
                if self.user_intends(host, None) {
                    self.chose(effects);
                    return;
                }
                let launching =
                    self.launch_activation_until_ns.is_some_and(|until| host.now_ns < until);
                if !waits || launching {
                    self.give_back(trigger, effects);
                    return;
                }
                let generation = self.next_wait_generation;
                self.phase =
                    ActivationPhase::Waiting { trigger, started_at_ns: host.now_ns, generation };
                effects.push(Effect::Schedule { delay_ns: INTENT_ARRIVAL_WINDOW_NS, generation });
            }
        }
    }

    fn settle_wait(&mut self, host: HostReading, generation: u64, effects: &mut Vec<Effect>) {
        match self.phase {
            ActivationPhase::Waiting { trigger, started_at_ns, generation: active_generation } => {
                if generation != active_generation {
                    return;
                }
                // Read before the wait ends: a key typed during it is not intent.
                let intends = self.user_intends(host, Some(started_at_ns));
                self.next_wait_generation = active_generation.wrapping_add(1);
                self.phase = ActivationPhase::Inactive;
                if !host.is_app_active {
                    return;
                }
                if intends {
                    self.chose(effects);
                } else {
                    self.give_back(trigger, effects);
                }
            }
            ActivationPhase::Disabled
            | ActivationPhase::Inactive
            | ActivationPhase::Chosen
            | ActivationPhase::GivenBack => {}
        }
    }

    fn give_back(&mut self, trigger: Trigger, effects: &mut Vec<Effect>) {
        self.phase = ActivationPhase::GivenBack;
        let give_back = GiveBack {
            trigger,
            cause: "no_user_input".to_owned(),
            restored_to: self.previous_app_pid,
        };
        effects.push(Effect::GiveBack {
            trigger,
            cause: give_back.cause.clone(),
            restored_to: give_back.restored_to,
        });
        self.give_backs.push_back(give_back);
        self.total_give_backs = self.total_give_backs.saturating_add(1);
        if self.give_backs.len() > KEPT_GIVE_BACKS {
            self.give_backs.pop_front();
        }
    }
}

#[cfg(test)]
#[path = "no_activate_tests.rs"]
mod tests;
