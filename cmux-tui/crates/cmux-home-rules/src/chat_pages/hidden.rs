//! `HiddenChatPages` (CmuxNextHibernation/HiddenChatPages.swift): which hidden chat pages stay awake or
//! loaded, and when each freezes or goes. Times are seconds.

use serde::{Deserialize, Serialize};

/// Why a page stays: `HibernationPlanner.Exemption`'s raw values.
pub type Exemption = Option<&'static str>;

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KeepsReq {
    /// `release`: the setting is on; `freeze`: it is on and sets `freezeSeconds`.
    #[serde(default)]
    pub setting_enabled: bool,
    /// The tab is an untouched New Tab beyond the warm-page cap (release only).
    #[serde(default)]
    pub excess_new_tab: bool,
    #[serde(default)]
    pub held_awake: bool,
    /// The App's own reasons allow it (`pageMayRelease` or `pageMayFreeze`).
    pub may: bool,
    #[serde(default)]
    pub paired_face: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub includes_pinned: bool,
    pub turns_known: bool,
    pub busy: bool,
}

fn tail(req: &KeepsReq) -> Exemption {
    if !req.may {
        return Some("unsupported");
    }
    if req.paired_face {
        return Some("paired_face");
    }
    if req.pinned && !req.includes_pinned {
        return Some("pinned");
    }
    if !req.turns_known {
        return Some("agent_turns_unknown");
    }
    if req.busy {
        return Some("agent_busy");
    }
    None
}

/// `keepsPage`: a chat goes once hidden and idle; an untouched New Tab beyond the cap follows the setting.
pub fn keeps_page(req: &KeepsReq) -> Exemption {
    if !req.setting_enabled && req.excess_new_tab {
        return Some("disabled");
    }
    if req.held_awake {
        return Some("keeps_state");
    }
    tail(req)
}

/// `keepsAwake`: a page freezes whatever the mode; `setting_enabled` here is "freeze seconds are set".
pub fn keeps_awake(req: &KeepsReq) -> Exemption {
    if !req.setting_enabled || req.held_awake {
        return Some("disabled");
    }
    tail(req)
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThresholdReq {
    pub idle_wait: f64,
    pub idle_release_under_warning: f64,
    pub minimum_hidden: f64,
    pub pressure: String,
    /// The browser setting's own wait when it discards on its own.
    #[serde(default)]
    pub setting_threshold: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Threshold {
    /// `idleThreshold`.
    pub idle: f64,
    /// The wait of a warm hidden idle chat, floored at the minimum.
    pub chat: f64,
}

pub fn chat_threshold(req: &ThresholdReq) -> Threshold {
    let idle = match req.pressure.as_str() {
        "warning" => req.idle_wait.min(req.idle_release_under_warning),
        "critical" => 0.0,
        _ => req.idle_wait,
    };
    let chat = req.setting_threshold.unwrap_or(idle).min(idle).max(req.minimum_hidden);
    Threshold { idle, chat }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Page {
    pub key: String,
    /// Seconds hidden.
    pub hidden_for: f64,
    /// The page's release was kept and is asked again in this many seconds (negative: past due).
    #[serde(default)]
    pub retry_in: Option<f64>,
    #[serde(default)]
    pub workspace_due: bool,
    #[serde(default)]
    pub archived: bool,
    /// An untouched New Tab beyond the cap.
    #[serde(default)]
    pub excess_new_tab: bool,
    /// Kept while still in its window.
    #[serde(default)]
    pub kept_on_screen: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReleaseReq {
    /// The hidden pages nothing keeps off screen and no release runs for.
    pub pages: Vec<Page>,
    pub chat_threshold: f64,
    pub minimum_hidden: f64,
    pub warm_hidden: usize,
    pub on_screen_recheck: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReleasePlan {
    /// Pages to let go now, least recently seen first.
    pub release: Vec<String>,
    /// Pages whose retry came due: forget it.
    pub clear_retry: Vec<String>,
    /// Seconds until the next page needs a look.
    pub next: Option<f64>,
}

fn soonest(next: &mut Option<f64>, wait: f64) {
    *next = Some(next.map_or(wait, |n| n.min(wait)));
}

pub fn plan_release(req: &ReleaseReq) -> ReleasePlan {
    let mut due: Vec<&Page> = req.pages.iter().collect();
    // Longest hidden first (the least recently seen).
    due.sort_by(|a, b| b.hidden_for.total_cmp(&a.hidden_for));
    let warm: std::collections::HashSet<&str> = {
        let eligible: Vec<&str> = due
            .iter()
            .filter(|p| {
                p.retry_in.is_none() && !p.workspace_due && !p.archived && !p.excess_new_tab
            })
            .map(|p| p.key.as_str())
            .collect();
        let skip = eligible.len().saturating_sub(req.warm_hidden);
        eligible.into_iter().skip(skip).collect()
    };
    let mut plan = ReleasePlan { release: Vec::new(), clear_retry: Vec::new(), next: None };
    for page in due {
        if let Some(retry) = page.retry_in {
            if retry > 0.0 {
                soonest(&mut plan.next, retry);
                continue;
            }
            plan.clear_retry.push(page.key.clone());
        }
        let threshold = if page.excess_new_tab || !warm.contains(page.key.as_str()) {
            req.minimum_hidden
        } else {
            req.chat_threshold
        };
        let due_now = page.workspace_due || (!page.excess_new_tab && page.archived);
        let remaining = if due_now { 0.0 } else { threshold - page.hidden_for };
        if remaining > 0.0 {
            soonest(&mut plan.next, remaining);
        } else if !page.kept_on_screen {
            plan.release.push(page.key.clone());
        } else {
            soonest(&mut plan.next, req.on_screen_recheck.max(-remaining));
        }
    }
    plan
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BeginReq {
    pub hidden: f64,
    pub for_workspace: bool,
    pub new_tab: bool,
    pub archived: bool,
    #[serde(default)]
    pub setting_threshold: Option<f64>,
    pub minimum_hidden: f64,
    pub discards_automatically: bool,
    pub pressure: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Begun {
    pub hidden_for: i64,
    pub cause: String,
    pub requires_frame: bool,
}

pub fn begin_release(req: &BeginReq) -> Begun {
    let hidden_for = req.hidden as i64;
    let by_setting = req.setting_threshold.is_some_and(|t| req.hidden >= t.max(req.minimum_hidden));
    let by_idle = !req.for_workspace && !by_setting && !req.new_tab;
    let requires_frame = !req.for_workspace && !by_idle && !req.discards_automatically;
    let mut cause = if req.for_workspace {
        format!("workspace-idle hidden={hidden_for}s")
    } else if req.pressure == "normal" {
        format!("timeout hidden={hidden_for}s")
    } else {
        format!("memory-pressure={} hidden={hidden_for}s", req.pressure)
    };
    if by_idle {
        let lead = if !req.new_tab && req.archived { "archived-chat " } else { "idle-chat " };
        cause = format!("{lead}{cause}");
    }
    Begun { hidden_for, cause, requires_frame }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FreezePage {
    pub id: String,
    pub hidden_for: f64,
    /// Seconds since the page last had to stay awake.
    #[serde(default)]
    pub awake_for: Option<f64>,
    /// Kept awake while still in its window.
    #[serde(default)]
    pub kept_on_screen: bool,
    /// Its browser is still being made (no freeze control).
    #[serde(default)]
    pub control_missing: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FreezeReq {
    /// The hidden pages nothing keeps awake off screen, not releasing, not frozen.
    pub pages: Vec<FreezePage>,
    pub threshold: f64,
    pub on_screen_recheck: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct FreezePlan {
    /// Pages to freeze now; one the engine refuses is asked again `threshold` later.
    pub freeze: Vec<String>,
    pub next: Option<f64>,
}

pub fn plan_freeze(req: &FreezeReq) -> FreezePlan {
    let mut plan = FreezePlan { freeze: Vec::new(), next: None };
    for page in &req.pages {
        let mut remaining = req.threshold - page.hidden_for;
        if let Some(awake) = page.awake_for {
            remaining = remaining.max(req.threshold - awake);
        }
        if remaining > 0.0 {
            soonest(&mut plan.next, remaining);
        } else if page.kept_on_screen || page.control_missing {
            soonest(&mut plan.next, req.on_screen_recheck.max(-remaining));
        } else {
            plan.freeze.push(page.id.clone());
        }
    }
    plan
}
