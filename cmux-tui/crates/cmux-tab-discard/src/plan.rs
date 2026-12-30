//! Which hidden pages are discarded now, and when to look again; which freeze.

use crate::setting::{Mode, Setting};
use serde::{Deserialize, Serialize};
use std::cmp::Ordering;
use std::collections::{BTreeMap, HashSet};

/// The system's memory pressure (the app's `MemoryPressureLevel`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Pressure {
    #[default]
    Normal,
    Warning,
    Critical,
}

/// One hidden page that could freeze or be discarded: what the app knows of it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Candidate {
    pub key: String,
    /// Seconds since the page was last visible.
    pub hidden_for: f64,
    pub host: Option<String>,
    pub is_pinned: bool,
    pub has_dev_tools: bool,
    /// Camera or microphone in use (Page Info); the probe finds the rest.
    pub is_capturing: bool,
    /// The engine can save and restore its history.
    pub can_restore: bool,
    /// The shown document came from a POST (BR-R1).
    pub shows_form_submission: bool,
    /// Times the person showed the tab in the last hour.
    pub recent_focus_count: i64,
    /// The page's memory (its renderers' footprint, shared ones split), when sampled.
    pub memory_bytes: Option<u64>,
    /// A download the page started still runs.
    pub is_downloading: bool,
    /// An agent holds the page's browser lease.
    pub has_agent_lease: bool,
    /// The probe kept the page lately (it played or held form input): under pressure it ranks
    /// after the others, so it does not hold up the relief of the rest.
    pub recently_kept: bool,
    /// The page's site may show notifications: the timeout keeps it, memory pressure does not
    /// (Chrome's kNotificationsEnabled, proactive discards only).
    pub allows_notifications: bool,
}

impl Default for Candidate {
    fn default() -> Self {
        Candidate {
            key: String::new(),
            hidden_for: 0.0,
            host: None,
            is_pinned: false,
            has_dev_tools: false,
            is_capturing: false,
            can_restore: true,
            shows_form_submission: false,
            recent_focus_count: 0,
            memory_bytes: None,
            is_downloading: false,
            has_agent_lease: false,
            recently_kept: false,
            allows_notifications: false,
        }
    }
}

/// Why a page is not discarded (reported by the app's `debug.surfaces`). The app adds its own
/// (`neighbor`, `agent_driving`, `agent_busy`, ...); the ones the rules here give are below.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Exemption {
    Disabled,
    Excluded,
    Pinned,
    #[serde(rename = "devtools")]
    DevTools,
    Capturing,
    Unsupported,
    /// The probe heard it play (an element, Picture in Picture).
    Audio,
    /// The person's edits in a field.
    FormInput,
    /// A running Web Audio context.
    WebAudio,
    /// The page would ask before it unloads.
    BeforeUnload,
    #[serde(rename = "web_rtc")]
    WebRtc,
    ConnectedDevice,
    /// The person moved into a child frame whose fields cannot be read.
    UnreadableFrame,
    /// The page's site may show notifications; kept from the timeout, not from memory pressure.
    Notifications,
    /// The page shows a form result (BR-R1).
    FormSubmission,
    /// The page did not answer the probe and still gets the benefit of the doubt.
    Unanswered,
    Downloading,
    AgentLease,
    /// The setting only freezes hidden pages: they keep their state and are never discarded on
    /// their own ([`Setting::discards_automatically`]).
    KeepsState,
}

/// How many pages one pass discards and how soon the next pass runs while more are due, so pages
/// never all close at once.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
pub struct Pace {
    pub per_pass: usize,
    pub interval: f64,
    /// Pages hidden less than this never go (the person just left them).
    pub minimum_hidden: f64,
}

impl Pace {
    pub const NORMAL: Pace = Pace { per_pass: 2, interval: 5.0, minimum_hidden: 0.0 };
    pub const WARNING: Pace = Pace { per_pass: 1, interval: 15.0, minimum_hidden: 60.0 };
    pub const CRITICAL: Pace = Pace { per_pass: 3, interval: 3.0, minimum_hidden: 10.0 };

    pub fn at(pressure: Pressure) -> Pace {
        match pressure {
            Pressure::Normal => Pace::NORMAL,
            Pressure::Warning => Pace::WARNING,
            Pressure::Critical => Pace::CRITICAL,
        }
    }
}

/// The result of a pass.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Plan {
    /// Keys to discard now (after the probe), or to freeze.
    pub due: Vec<String>,
    /// Seconds until the next page reaches its deadline; `None` when none will.
    pub next_check: Option<f64>,
    pub exemptions: BTreeMap<String, Exemption>,
}

/// Seconds hidden before a page is discarded; `None` means never.
pub fn threshold(setting: &Setting, pressure: Pressure) -> Option<f64> {
    let mode = setting.effective_mode();
    let minutes = mode.hidden_minutes()?;
    Some(match pressure {
        Pressure::Normal => minutes * 60.0,
        Pressure::Warning if mode == Mode::Aggressive => 0.0,
        Pressure::Warning => minutes.min(10.0) * 60.0,
        Pressure::Critical => 0.0,
    })
}

/// Why `candidate` is never discarded by the timeout or pressure, before its page is asked.
pub fn exemption(candidate: &Candidate, setting: &Setting) -> Option<Exemption> {
    if !setting.is_enabled() {
        return Some(Exemption::Disabled);
    }
    if !candidate.can_restore {
        return Some(Exemption::Unsupported);
    }
    if candidate.has_agent_lease {
        return Some(Exemption::AgentLease);
    }
    if candidate.is_downloading {
        return Some(Exemption::Downloading);
    }
    if candidate.shows_form_submission {
        return Some(Exemption::FormSubmission);
    }
    if candidate.has_dev_tools {
        return Some(Exemption::DevTools);
    }
    if candidate.is_capturing {
        return Some(Exemption::Capturing);
    }
    if candidate.is_pinned && !setting.includes_pinned_tabs {
        return Some(Exemption::Pinned);
    }
    if setting.excludes(candidate.host.as_deref()) {
        return Some(Exemption::Excluded);
    }
    None
}

/// Which hidden pages freeze now, and when the next one will: after `freeze_seconds` hidden,
/// whatever the hibernation mode, except pinned tabs (unless they hibernate too), excluded hosts,
/// open DevTools, capture and an agent's lease.
pub fn freeze_plan(setting: &Setting, candidates: &[Candidate]) -> Plan {
    let mut plan = Plan::default();
    let Some(threshold) = setting.freeze_seconds else { return plan };
    for candidate in candidates {
        if candidate.has_dev_tools
            || candidate.is_capturing
            || candidate.has_agent_lease
            || setting.excludes(candidate.host.as_deref())
            || (candidate.is_pinned && !setting.includes_pinned_tabs)
        {
            continue;
        }
        let remaining = threshold - candidate.hidden_for;
        if remaining <= 0.0 {
            plan.due.push(candidate.key.clone());
        } else {
            plan.next_check = Some(plan.next_check.map_or(remaining, |next| next.min(remaining)));
        }
    }
    plan
}

/// The share of the timeout each doubling of recent focus buys: at the 30 minute default a tab
/// shown 15 times in the last hour (4 doublings) is discarded 20 minutes later than one never
/// shown. A share, not a fixed time, so a short timeout stays short.
pub const FOCUS_CREDIT_PER_DOUBLING: f64 = 1.0 / 6.0;

/// Seconds a page's memory counts as extra idleness under memory pressure: one minute per
/// 100 MB, at most 10.
pub fn memory_credit(bytes: Option<u64>) -> f64 {
    let Some(bytes) = bytes else { return 0.0 };
    (bytes as f64 / (100u64 << 20) as f64).min(10.0) * 60.0
}

/// How idle a page counts as: seconds hidden, plus its memory under pressure, less its recent
/// focus (a share of `timeout`). Larger is less valuable: it goes first and sooner.
pub fn idleness(candidate: &Candidate, pressure: Pressure, timeout: f64) -> f64 {
    let focus_count = candidate.recent_focus_count.clamp(0, 63) as f64;
    let focus = (1.0 + focus_count).log2() * FOCUS_CREDIT_PER_DOUBLING * timeout;
    let memory =
        if pressure == Pressure::Normal { 0.0 } else { memory_credit(candidate.memory_bytes) };
    candidate.hidden_for + memory - focus
}

struct Ranked<'a> {
    key: &'a str,
    idleness: f64,
    hidden_for: f64,
    kept: bool,
}

impl Ranked<'_> {
    fn cmp_rank(&self, other: &Self) -> Ordering {
        self.kept
            .cmp(&other.kept)
            .then_with(|| other.idleness.total_cmp(&self.idleness))
            .then_with(|| self.key.cmp(other.key))
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DueTier {
    FreshDue,
    FreshAny,
    OldDue,
    OldAny,
    None,
}

impl DueTier {
    fn matches(self, page: &Ranked<'_>, minimum_hidden: f64, threshold: f64) -> bool {
        if page.hidden_for < minimum_hidden {
            return false;
        }
        match self {
            DueTier::FreshDue => !page.kept && page.idleness >= threshold,
            DueTier::FreshAny => !page.kept,
            DueTier::OldDue => page.idleness >= threshold,
            DueTier::OldAny => true,
            DueTier::None => false,
        }
    }
}

/// The pages to discard now, least valuable first, and when to look again.
///
/// A page is due once its idleness reaches the timeout (10 minutes at most under pressure).
/// Under memory pressure, when no page is due, the least valuable page hidden at least
/// [`Pace::minimum_hidden`] goes anyway, to relieve it. Each pass takes at most
/// [`Pace::per_pass`] pages and looks again after [`Pace::interval`] while more are waiting.
///
/// Without [`Setting::discards_automatically`] no page is due, at any memory pressure: a
/// discarded page reloads when it wakes, which the person did not ask for.
pub fn plan(setting: &Setting, pressure: Pressure, candidates: &[Candidate]) -> Plan {
    let mut plan = Plan::default();
    if setting.is_enabled() && !setting.discards_automatically {
        for candidate in candidates {
            let reason = exemption(candidate, setting).unwrap_or(Exemption::KeepsState);
            plan.exemptions.insert(candidate.key.clone(), reason);
        }
        return plan;
    }
    let base = if pressure == Pressure::Critical { Pressure::Warning } else { pressure };
    let Some(threshold) = threshold(setting, base) else {
        for candidate in candidates {
            plan.exemptions.insert(candidate.key.clone(), Exemption::Disabled);
        }
        return plan;
    };
    let pace = Pace::at(pressure);
    let mut ranked: Vec<Ranked<'_>> = Vec::with_capacity(candidates.len());
    let mut has_fresh_due = false;
    let mut has_fresh_any = false;
    let mut has_old_due = false;
    let mut has_old_any = false;
    for candidate in candidates {
        if let Some(reason) = exemption(candidate, setting) {
            plan.exemptions.insert(candidate.key.clone(), reason);
            continue;
        }
        // Only memory pressure takes a page that may show notifications (Chrome: urgent discards only).
        if candidate.allows_notifications && pressure == Pressure::Normal {
            plan.exemptions.insert(candidate.key.clone(), Exemption::Notifications);
            continue;
        }
        let page = Ranked {
            key: &candidate.key,
            idleness: idleness(candidate, pressure, threshold),
            hidden_for: candidate.hidden_for,
            kept: pressure != Pressure::Normal && candidate.recently_kept,
        };
        if page.hidden_for >= pace.minimum_hidden {
            has_old_any = true;
            let past_threshold = page.idleness >= threshold;
            if past_threshold {
                has_old_due = true;
            }
            if !page.kept {
                has_fresh_any = true;
                if past_threshold {
                    has_fresh_due = true;
                }
            }
        }
        ranked.push(page);
    }

    // Pick the first non-empty tier in priority order (fresh past timeout, fresh under pressure,
    // any past timeout, any old enough under pressure) in O(N) without sorting every candidate.
    let active_tier = if has_fresh_due {
        DueTier::FreshDue
    } else if has_fresh_any && pressure != Pressure::Normal {
        DueTier::FreshAny
    } else if has_old_due {
        DueTier::OldDue
    } else if has_old_any && pressure != Pressure::Normal {
        DueTier::OldAny
    } else {
        DueTier::None
    };

    let mut top: Vec<&Ranked<'_>> = Vec::with_capacity(pace.per_pass);
    let mut due_count = 0usize;
    if active_tier != DueTier::None {
        for page in &ranked {
            if !active_tier.matches(page, pace.minimum_hidden, threshold) {
                continue;
            }
            due_count += 1;
            if pace.per_pass == 0 {
                continue;
            }
            let pos = top.iter().position(|cur| page.cmp_rank(cur) == Ordering::Less);
            match pos {
                Some(idx) => {
                    if top.len() == pace.per_pass {
                        top.pop();
                    }
                    top.insert(idx, page);
                }
                None if top.len() < pace.per_pass => top.push(page),
                None => {}
            }
        }
    }
    plan.due = top.into_iter().map(|page| page.key.to_owned()).collect();
    if due_count > plan.due.len() || (pressure != Pressure::Normal && !plan.due.is_empty()) {
        plan.next_check = Some(pace.interval);
    }

    // Lazily populate `due_keys` only when a non-due page could actually tighten `next_check`,
    // preserving exact duplicate-key semantics while avoiding HashSet allocation in the common case.
    let mut due_keys: Option<HashSet<&str>> = None;
    for page in &ranked {
        if active_tier.matches(page, pace.minimum_hidden, threshold) {
            continue;
        }
        let young = pace.minimum_hidden - page.hidden_for;
        let mut wait = (threshold - page.idleness).max(young);
        // Under pressure any page old enough is relief: look again once this one is.
        if pressure != Pressure::Normal {
            wait = wait.min(young.max(pace.interval));
        }
        let wait = wait.max(0.001);
        if plan.next_check.is_some_and(|next| wait.partial_cmp(&next) != Some(Ordering::Less)) {
            continue;
        }
        if due_count > 0 {
            let keys = due_keys.get_or_insert_with(|| {
                let mut set = HashSet::with_capacity(due_count);
                for p in &ranked {
                    if active_tier.matches(p, pace.minimum_hidden, threshold) {
                        set.insert(p.key);
                    }
                }
                set
            });
            if keys.contains(page.key) {
                continue;
            }
        }
        plan.next_check = Some(wait);
    }
    plan
}
