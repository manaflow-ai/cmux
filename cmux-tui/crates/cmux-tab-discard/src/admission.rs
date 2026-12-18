//! Which hidden pages a hibernation pass may plan at all, and the per-page graces that keep the
//! rest awake: beside a shown tab (a neighbor), hovered, or called by an agent lately. Also the
//! gate a discard passes again after its probe, the freeze gate, the prewarm restore gate, the
//! person's Hibernate Tab refusals, the cause a due page is discarded with and the pass's next
//! deadline.
//!
//! Pure: the app keeps the clocks (each fact is seconds since it happened) and its per-page
//! bookkeeping, and applies what these say (an exemption to set or clear, a grace to forget).

use serde::{Deserialize, Serialize};

/// Seconds a page an agent called stays awake (`cmux browser`, MCP, the REPL).
pub const AGENT_GRACE: f64 = 30.0;
/// Seconds a hovered page stays awake after its hover.
pub const HOVER_GRACE: f64 = 30.0;
/// Seconds a page its probe kept ranks as recently kept.
pub const KEPT_BACKOFF: f64 = 60.0;
/// Seconds a memory sample stays fresh under pressure.
pub const MEMORY_MAX_AGE: f64 = 30.0;
/// Milliseconds a pass's deadline runs past the moment it is due.
pub const DEADLINE_SLACK_MS: i64 = 50;

/// Why a hidden page stays awake, as these rules say it (the app's exemption raw values).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Keep {
    Neighbor,
    AgentDriving,
    AgentLease,
    Disabled,
    KeepsState,
    Unsupported,
    FormSubmission,
}

impl Keep {
    /// The exemption's raw value.
    pub fn raw(self) -> &'static str {
        match self {
            Keep::Neighbor => "neighbor",
            Keep::AgentDriving => "agent_driving",
            Keep::AgentLease => "agent_lease",
            Keep::Disabled => "disabled",
            Keep::KeepsState => "keeps_state",
            Keep::Unsupported => "unsupported",
            Keep::FormSubmission => "form_submission",
        }
    }
}

/// The `browser.hibernation` setting as these gates read it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Gates {
    pub enabled: bool,
    pub discards_automatically: bool,
}

/// The hover grace of one page: nil when it was not hovered.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Hover {
    /// Seconds since the hover; absent when none is recorded.
    pub hovered_for: Option<f64>,
    /// Pages the hover budget still wakes (none left: no hover grace).
    pub budget_pages: i64,
}

/// What [`hover_left`] says: the grace left, and whether the app forgets the hover (it ended).
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HoverLeft {
    pub left: Option<f64>,
    pub forget: bool,
}

/// Seconds until the hover grace ends; none when it is not hovered, the grace ended or the
/// hover budget has no page left (then the app forgets the hover).
pub fn hover_left(hover: Hover) -> HoverLeft {
    let Some(at) = hover.hovered_for else { return HoverLeft { left: None, forget: false } };
    let left = HOVER_GRACE - at;
    if left > 0.0 && hover.budget_pages > 0 {
        HoverLeft { left: Some(left), forget: false }
    } else {
        HoverLeft { left: None, forget: true }
    }
}

/// One hidden page's facts at a pass.
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct PageFacts {
    pub key: String,
    /// Seconds hidden; absent when the app holds no hidden clock for it.
    pub hidden_for: Option<f64>,
    /// Its discard probe runs.
    pub probing: bool,
    /// Beside a pane's shown tab.
    pub neighbor: bool,
    pub hover: Hover,
    /// Seconds since an agent last called it.
    pub agent_used_for: Option<f64>,
    /// An agent holds its lease.
    pub leased: bool,
    /// Its workspace hibernates.
    pub workspace_due: bool,
    /// Seconds since its probe last kept it.
    pub kept_for: Option<f64>,
    /// Its exemption now (raw value).
    pub exemption: Option<String>,
}

/// What a pass does with one page.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Step {
    /// Not planned, nothing changes (being probed, or no hidden clock).
    Skip,
    /// Kept awake by a grace (`exemption` says which).
    Exempt,
    /// Planned (the app builds its candidate).
    Consider,
}

/// One page's admission and the bookkeeping the app applies.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Admission {
    pub key: String,
    pub step: Step,
    /// Sets the page's exemption.
    pub set_exemption: Option<Keep>,
    /// Clears the page's grace exemption (it no longer applies).
    pub clear_exemption: bool,
    /// The hover ended: forget it.
    pub forget_hover: bool,
    /// The agent grace ended: forget the agent's call.
    pub forget_agent_use: bool,
    /// A discard may go through now (no lease, the setting discards, or its workspace hibernates).
    pub may_discard: bool,
    /// Its probe kept it within [`KEPT_BACKOFF`].
    pub recently_kept: bool,
    /// The probe's keep is older than [`KEPT_BACKOFF`]: forget it.
    pub forget_kept: bool,
}

/// A pass's admissions, and the soonest a grace ends (seconds).
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Admissions {
    pub pages: Vec<Admission>,
    pub grace_ends: Option<f64>,
}

fn sooner(a: Option<f64>, b: f64) -> Option<f64> {
    Some(a.map_or(b, |a| a.min(b)))
}

/// Which hidden pages a pass plans, in order: a neighbor or hovered page stays awake (a neighbor
/// exemption), an agent's page within [`AGENT_GRACE`] stays while the setting is on; the rest are
/// planned, a page its probe kept within [`KEPT_BACKOFF`] marked recently kept.
pub fn admit(gates: Gates, pages: &[PageFacts]) -> Admissions {
    let mut grace_ends = None;
    let pages = pages
        .iter()
        .map(|page| {
            let mut out = Admission {
                key: page.key.clone(),
                step: Step::Skip,
                set_exemption: None,
                clear_exemption: false,
                forget_hover: false,
                forget_agent_use: false,
                may_discard: false,
                recently_kept: false,
                forget_kept: false,
            };
            if page.probing || page.hidden_for.is_none() {
                return out;
            }
            out.step = Step::Exempt;
            if page.neighbor {
                out.set_exemption = Some(Keep::Neighbor);
                return out;
            }
            let hover = hover_left(page.hover);
            out.forget_hover = hover.forget;
            if let Some(left) = hover.left {
                out.set_exemption = Some(Keep::Neighbor);
                grace_ends = sooner(grace_ends, left);
                return out;
            }
            let mut exemption = page.exemption.as_deref();
            if exemption == Some(Keep::Neighbor.raw()) {
                out.clear_exemption = true;
                exemption = None;
            }
            if let Some(used) = page.agent_used_for {
                let left = AGENT_GRACE - used;
                if left > 0.0 && gates.enabled {
                    out.clear_exemption = false;
                    out.set_exemption = Some(Keep::AgentDriving);
                    grace_ends = sooner(grace_ends, left);
                    return out;
                }
                out.forget_agent_use = true;
                if exemption == Some(Keep::AgentDriving.raw()) {
                    out.clear_exemption = true;
                }
            }
            out.step = Step::Consider;
            out.may_discard = !page.leased
                && gates.enabled
                && (gates.discards_automatically || page.workspace_due);
            if let Some(kept) = page.kept_for {
                if kept < KEPT_BACKOFF {
                    out.recently_kept = true;
                } else {
                    out.forget_kept = true;
                }
            }
            out
        })
        .collect();
    Admissions { pages, grace_ends }
}

/// The facts a discard is checked against again after each wait of its probe (the page is still
/// the same hidden page: the app checks that).
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct DiscardFacts {
    #[serde(flatten)]
    pub gates: Gates,
    /// The person's Hibernate Tab.
    pub user: bool,
    pub leased: bool,
    pub neighbor: bool,
    pub hover: Hover,
    pub workspace_due: bool,
    pub agent_used_for: Option<f64>,
}

/// Whether the discard goes (`keep` none) or why it stays; `forget_hover` when its hover ended.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscardCheck {
    pub keep: Option<Keep>,
    pub forget_hover: bool,
}

/// A leased page is never discarded (not even by Hibernate Tab); the person's Hibernate Tab goes;
/// a neighbor or hovered page stays; a workspace's discard goes while the setting is on; else the
/// setting must still discard on its own and no agent called the page within [`AGENT_GRACE`].
pub fn discard_check(facts: DiscardFacts) -> DiscardCheck {
    let keep = |keep| DiscardCheck { keep, forget_hover: false };
    if facts.leased {
        return keep(Some(Keep::AgentLease));
    }
    if facts.user {
        return keep(None);
    }
    if facts.neighbor {
        return keep(Some(Keep::Neighbor));
    }
    let hover = hover_left(facts.hover);
    let with_hover = |kept| DiscardCheck { keep: kept, forget_hover: hover.forget };
    if hover.left.is_some() {
        return with_hover(Some(Keep::Neighbor));
    }
    if facts.workspace_due {
        return with_hover((!facts.gates.enabled).then_some(Keep::Disabled));
    }
    if !facts.gates.enabled {
        return with_hover(Some(Keep::Disabled));
    }
    if !facts.gates.discards_automatically {
        return with_hover(Some(Keep::KeepsState));
    }
    if facts.agent_used_for.is_some_and(|used| used < AGENT_GRACE) {
        return with_hover(Some(Keep::AgentDriving));
    }
    with_hover(None)
}

/// The facts a freeze is checked against after its probe.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct FreezeFacts {
    pub agent_used_for: Option<f64>,
    pub leased: bool,
    pub neighbor: bool,
    pub hover: Hover,
}

/// Whether the page may freeze; `forget_hover` when its hover ended.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FreezeCheck {
    pub may: bool,
    pub forget_hover: bool,
}

/// No agent called the page within [`AGENT_GRACE`] or holds its lease (its next call would wait
/// on a thaw), and it is no neighbor or hovered page.
pub fn may_freeze(facts: FreezeFacts) -> FreezeCheck {
    let no = FreezeCheck { may: false, forget_hover: false };
    if facts.agent_used_for.is_some_and(|used| used < AGENT_GRACE) || facts.leased || facts.neighbor
    {
        return no;
    }
    let hover = hover_left(facts.hover);
    FreezeCheck { may: hover.left.is_none(), forget_hover: hover.forget }
}

/// The facts of a prewarm restore.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct PrewarmFacts {
    #[serde(flatten)]
    pub gates: Gates,
    /// The person discarded it (Hibernate Tab or Hibernate Workspace).
    pub discarded_by_user: bool,
    pub hover: bool,
    pub workspace_due: bool,
}

/// Whether a neighbor or hover may restore a hibernated page before it shows. A restore reloads
/// the page, so a page the person discarded restores only when shown or woken; with no automatic
/// discards none restores early, except on a hover a page its workspace's hibernation discarded.
pub fn may_prewarm_restore(facts: PrewarmFacts) -> bool {
    facts.gates.enabled
        && !facts.discarded_by_user
        && (facts.gates.discards_automatically || facts.hover && facts.workspace_due)
}

/// The facts of the person's Hibernate Tab.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct HibernateNowFacts {
    pub can_restore: bool,
    pub leased: bool,
    pub shows_form_submission: bool,
}

/// Why Hibernate Tab does not discard the page, in order: its engine cannot restore it, an agent
/// holds its lease (its next call would find no page), it shows a form result. None: it goes.
pub fn hibernate_now_refusal(facts: HibernateNowFacts) -> Option<Keep> {
    if !facts.can_restore {
        Some(Keep::Unsupported)
    } else if facts.leased {
        Some(Keep::AgentLease)
    } else if facts.shows_form_submission {
        Some(Keep::FormSubmission)
    } else {
        None
    }
}

/// A due page's discard cause: `timeout hidden=Ns` at normal pressure, else
/// `memory-pressure=LEVEL hidden=Ns` (whole seconds, rounded down).
pub fn due_cause(pressure: &str, hidden_for: Option<f64>) -> String {
    let seconds = hidden_for.map_or(0, |hidden| hidden as i64);
    if pressure == "normal" {
        format!("timeout hidden={seconds}s")
    } else {
        format!("memory-pressure={pressure} hidden={seconds}s")
    }
}

/// Milliseconds until a pass runs again: the soonest of its deadlines plus
/// [`DEADLINE_SLACK_MS`]; none when nothing is due later.
pub fn deadline_ms(deadlines: &[Option<f64>]) -> Option<i64> {
    deadlines
        .iter()
        .flatten()
        .copied()
        .reduce(f64::min)
        .map(|next| (next * 1000.0) as i64 + DEADLINE_SLACK_MS)
}

/// Whether a pass under memory pressure samples the pages' memory: not at normal pressure, not
/// without a sampler or while one runs, and not while the last sample is fresher than
/// [`MEMORY_MAX_AGE`].
pub fn measures_memory(
    pressure: &str,
    can_measure: bool,
    measuring: bool,
    measured_for: Option<f64>,
) -> bool {
    pressure != "normal"
        && can_measure
        && !measuring
        && measured_for.is_none_or(|age| age >= MEMORY_MAX_AGE)
}
