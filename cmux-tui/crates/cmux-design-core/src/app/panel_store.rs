//! The made-ahead open panel's decisions (CmuxNextDesign/MadeAheadPanelStore.swift): when a
//! warm-up check is armed, what a check's answer does, which panel a click gets, and when a dead
//! panel (no prompt: its view service never answered) stops every later warm-up.
//!
//! The store is a state machine over the app's reports. The app makes the panels (`makePanel`),
//! answers the gate (`warmCheck`, see [`super::open_panel::check`]) and the make record
//! (`OpenPanelMakeHistory.warmUpRefusal()`), and logs the lines this hands back. Stays in Swift:
//! the panel objects, `OpenPanelMakeHistory` (its UserDefaults record and the make timing), the
//! `checksRan` stream and `DemandTimer`. The store's timer is the machine's own clock
//! (`nowNs`), moved by `advance`; a fired check stops the advance until the app answers it.

use super::ns;
use super::open_panel::{OpenPanelDefaults, WarmCheck};
use serde::{Deserialize, Serialize};

/// The first warm-up check's delay (`check(after: .seconds(2), triesLeft: 10)`), in seconds.
pub const FIRST_CHECK: f64 = 2.0;
/// A busy check's next try, in seconds.
pub const BUSY_RETRY: f64 = 1.0;
/// Checks one warm-up gets.
pub const TRIES: u32 = 10;

/// What the store waits on the app for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Awaiting {
    /// The warm check's answer (a [`StoreEvent::Checked`]); `tries_left` counts this one.
    Check { tries_left: u32 },
    /// The panel a `MakePanel` asked for (a [`StoreEvent::Made`]).
    Panel { speculative: bool },
}

/// `MadeAheadPanelStore`'s state.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PanelStore {
    /// The kept panel's defaults; none when no panel is kept (`isMade` false).
    pub made: Option<OpenPanelDefaults>,
    /// A dead panel stopped the warm-up until a click makes a working one.
    pub warm_gave_up: bool,
    /// Dead panels dropped so far.
    pub dropped_panels: u32,
    /// Warm-up checks that fired.
    pub warm_checks: u32,
    /// The machine's clock.
    pub now_ns: i64,
    /// When the armed check fires, and the tries it then has; none: not warming.
    pub check_at_ns: Option<i64>,
    /// The tries the armed check has.
    pub tries_left: u32,
    /// What the store waits on the app for.
    pub awaiting: Option<Awaiting>,
    /// The "warm-up off" line was logged.
    pub said_never: bool,
    /// The "warm-up skipped" line was logged.
    pub said_unproven: bool,
}

/// What the app reports.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum StoreEvent {
    /// `warmWhenIdle()`: a chat or Home view reached a window.
    WarmWhenIdle,
    /// Time passes (seconds as an f64 count).
    Advance { seconds: f64 },
    /// The answer to `Check`: the gate's, and the make record's refusal when it gave one.
    Checked {
        check: WarmCheck,
        #[serde(default)]
        refusal: Option<String>,
    },
    /// `panel()`: a click wants a panel; `kept_is_free` is the kept panel's `isFreeForReuse`.
    Click {
        #[serde(default)]
        kept_is_free: bool,
    },
    /// The panel `MakePanel` asked for, by its texts (a nil prompt: dead).
    Made {
        #[serde(default)]
        prompt: Option<String>,
        #[serde(default)]
        message: Option<String>,
    },
}

/// What the app does.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum StoreEffect {
    /// Run the warm check now and report `checked`.
    Check,
    /// Make a panel (through `OpenPanelMakeHistory`'s will/did marks) and report `made`.
    MakePanel { speculative: bool },
    /// Keep the panel just made.
    Keep,
    /// Let go of the panel just made: it is dead.
    Drop,
    /// Reset the kept panel's choices, give it these texts, and hand it to the click.
    Reuse { prompt: String, message: String },
    /// Hand the panel just made to the click.
    HandOut,
    /// The click gets no panel (it was dead).
    HandOutNone,
    /// A notice line for the `openPanel` log.
    Log { text: String },
}

impl PanelStore {
    /// `isMade`.
    pub fn is_made(&self) -> bool {
        self.made.is_some()
    }

    /// `isWarming`: a check is armed.
    pub fn is_warming(&self) -> bool {
        self.check_at_ns.is_some()
    }

    /// Applies one event.
    pub fn apply(&mut self, event: StoreEvent, effects: &mut Vec<StoreEffect>) {
        match event {
            StoreEvent::WarmWhenIdle => {
                if self.made.is_none() && !self.warm_gave_up && !self.is_warming() {
                    self.arm(FIRST_CHECK, TRIES);
                }
            }
            StoreEvent::Advance { seconds } => self.advance(ns(seconds), effects),
            StoreEvent::Checked { check, refusal } => self.checked(check, refusal, effects),
            StoreEvent::Click { kept_is_free } => {
                if let (Some(kept), true) = (&self.made, kept_is_free) {
                    effects.push(StoreEffect::Reuse {
                        prompt: kept.prompt.clone(),
                        message: kept.message.clone(),
                    });
                    return;
                }
                self.awaiting = Some(Awaiting::Panel { speculative: false });
                effects.push(StoreEffect::MakePanel { speculative: false });
            }
            StoreEvent::Made { prompt, message } => self.made_panel(prompt, message, effects),
        }
    }

    fn arm(&mut self, after: f64, tries_left: u32) {
        self.check_at_ns = Some(self.now_ns.saturating_add(ns(after)));
        self.tries_left = tries_left;
    }

    fn advance(&mut self, by_ns: i64, effects: &mut Vec<StoreEffect>) {
        let until = self.now_ns.saturating_add(by_ns.max(0));
        let Some(at) = self.check_at_ns.filter(|&at| at <= until) else {
            self.now_ns = until;
            return;
        };
        self.now_ns = at;
        self.check_at_ns = None;
        self.warm_checks = self.warm_checks.saturating_add(1);
        if self.made.is_some() || self.warm_gave_up {
            self.now_ns = until;
            return;
        }
        self.awaiting = Some(Awaiting::Check { tries_left: self.tries_left });
        effects.push(StoreEffect::Check);
    }

    fn checked(
        &mut self,
        check: WarmCheck,
        refusal: Option<String>,
        effects: &mut Vec<StoreEffect>,
    ) {
        let Some(Awaiting::Check { tries_left }) = self.awaiting else { return };
        self.awaiting = None;
        match check {
            WarmCheck::Never { reason } => {
                if !self.said_never {
                    self.said_never = true;
                    effects.push(StoreEffect::Log {
                        text: format!(
                            "open panel warm-up off: {reason}; each click makes its panel"
                        ),
                    });
                }
            }
            WarmCheck::Busy => {
                if tries_left > 1 {
                    self.arm(BUSY_RETRY, tries_left - 1);
                }
            }
            WarmCheck::Ready => {
                if let Some(refusal) = refusal {
                    if !self.said_unproven {
                        self.said_unproven = true;
                        effects.push(StoreEffect::Log {
                            text: format!(
                                "open panel warm-up skipped: {refusal}; the click makes its panel"
                            ),
                        });
                    }
                    return;
                }
                self.awaiting = Some(Awaiting::Panel { speculative: true });
                effects.push(StoreEffect::MakePanel { speculative: true });
            }
        }
    }

    fn made_panel(
        &mut self,
        prompt: Option<String>,
        message: Option<String>,
        effects: &mut Vec<StoreEffect>,
    ) {
        let Some(Awaiting::Panel { speculative }) = self.awaiting else { return };
        self.awaiting = None;
        let defaults = OpenPanelDefaults::of(prompt.as_deref(), message.as_deref());
        if speculative {
            // keep(make(speculative: true))
            match defaults {
                Some(defaults) => self.keep(defaults, effects),
                None => self.drop_dead(false, effects),
            }
            return;
        }
        let Some(defaults) = defaults else {
            self.drop_dead(true, effects);
            effects.push(StoreEffect::HandOutNone);
            return;
        };
        if self.made.is_none() {
            self.keep(defaults, effects);
        }
        effects.push(StoreEffect::HandOut);
    }

    fn keep(&mut self, defaults: OpenPanelDefaults, effects: &mut Vec<StoreEffect>) {
        self.made = Some(defaults);
        self.warm_gave_up = false;
        effects.push(StoreEffect::Keep);
    }

    fn drop_dead(&mut self, on_click: bool, effects: &mut Vec<StoreEffect>) {
        self.warm_gave_up = true;
        self.dropped_panels = self.dropped_panels.saturating_add(1);
        let source = if on_click { "click (no picker shown)" } else { "warm-up" };
        effects.push(StoreEffect::Drop);
        effects.push(StoreEffect::Log {
            text: format!(
                "made-ahead open panel dropped from a {source} (no prompt, its view service never answered): {} so far; no warm-up until a click makes a working panel",
                self.dropped_panels
            ),
        });
    }
}
