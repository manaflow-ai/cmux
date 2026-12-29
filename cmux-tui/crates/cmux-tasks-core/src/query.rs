//! Pure reads: `task.list`, `task.get` and the view shape clients render.

use serde::{Deserialize, Serialize};

use crate::ids::Principal;
use std::collections::BTreeMap;

use crate::model::{
    AgentSession, Category, Comment, Priority, Relation, State, Status, Task, TeamSettings,
    format_task_key,
};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Order {
    /// Manual order (sort keys).
    #[default]
    Manual,
    Priority,
    Updated,
    Created,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ListFilter {
    /// Tasks assigned to the caller's person or delegated to the caller.
    #[serde(default)]
    pub mine: bool,
    /// Status ids, names or category names.
    #[serde(default)]
    pub status: Vec<String>,
    /// Only open categories (triage..started).
    #[serde(default)]
    pub open: bool,
    /// `me`, `usr_…` or `agt_…` (matches the delegate).
    #[serde(default)]
    pub assignee: Option<String>,
    #[serde(default)]
    pub label: Vec<String>,
    #[serde(default)]
    pub project: Option<String>,
    /// Case-insensitive substring of key, title or description.
    #[serde(default)]
    pub search: Option<String>,
    /// Only tasks that need attention (the inbox).
    #[serde(default)]
    pub attention: bool,
    #[serde(default)]
    pub archived: bool,
    #[serde(default)]
    pub order: Order,
    #[serde(default)]
    pub limit: Option<usize>,
}

/// A task as clients see it: the entity plus derived fields.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskView {
    pub key: String,
    pub category: Category,
    pub status_name: String,
    #[serde(flatten)]
    pub task: Task,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskDetail {
    #[serde(flatten)]
    pub view: TaskView,
    pub comments: Vec<Comment>,
    pub relations: Vec<Relation>,
    pub sessions: Vec<AgentSession>,
    pub children: Vec<String>,
}

pub fn view(state: &State, task: &Task) -> TaskView {
    view_owned(&state.settings, &state.statuses, task.clone())
}

pub(crate) fn view_owned(
    settings: &TeamSettings,
    statuses: &BTreeMap<String, Status>,
    task: Task,
) -> TaskView {
    let status = statuses.get(&task.status);
    TaskView {
        key: format_task_key(&settings.key_prefix, task.number),
        category: status.map_or(Category::Backlog, |s| s.category),
        status_name: status.map_or_else(String::new, |s| s.name.clone()),
        task,
    }
}

fn priority_rank(priority: Priority) -> u8 {
    match priority {
        Priority::Urgent => 0,
        Priority::High => 1,
        Priority::Medium => 2,
        Priority::Low => 3,
        Priority::None => 4,
    }
}

fn is_mine(task: &Task, caller: &Principal) -> bool {
    task.assignee.as_ref().is_some_and(|a| a.id() == caller.human())
        || task.delegate.as_ref().is_some_and(|d| d.principal == caller.id())
}

#[inline]
fn swar_zero_bytes(x: u64) -> u64 {
    const MASK7F: u64 = 0x7f7f_7f7f_7f7f_7f7f;
    const HI: u64 = 0x8080_8080_8080_8080;
    !(((x & MASK7F).wrapping_add(MASK7F)) | x) & HI
}

#[inline]
fn contains_ascii_ci(haystack: &[u8], needle_lower: &[u8]) -> bool {
    let nlen = needle_lower.len();
    let Some(&first_lo) = needle_lower.first() else {
        return true;
    };
    if haystack.len() < nlen {
        return false;
    }
    let last_idx = nlen.saturating_sub(1);
    let last_lo = needle_lower.get(last_idx).copied().unwrap_or(first_lo);
    let end = haystack.len().saturating_sub(nlen).saturating_add(1);
    let fold_first = if first_lo.is_ascii_lowercase() { 0x20u8 } else { 0u8 };
    let fold_last = if last_lo.is_ascii_lowercase() { 0x20u8 } else { 0u8 };
    let fold_mask_first = u64::from_ne_bytes([fold_first; 8]);
    let splat_first = u64::from_ne_bytes([first_lo; 8]);
    let fold_mask_last = u64::from_ne_bytes([fold_last; 8]);
    let splat_last = u64::from_ne_bytes([last_lo; 8]);

    let mut pos = 0usize;
    while pos.saturating_add(8) <= end {
        let Some(first_chunk) = haystack.get(pos..pos.saturating_add(8)) else { break };
        let Some(last_chunk) = haystack
            .get(pos.saturating_add(last_idx)..pos.saturating_add(last_idx).saturating_add(8))
        else {
            break;
        };
        let Ok(first_arr) = <[u8; 8]>::try_from(first_chunk) else { break };
        let Ok(last_arr) = <[u8; 8]>::try_from(last_chunk) else { break };
        let w_first = u64::from_ne_bytes(first_arr);
        let w_last = u64::from_ne_bytes(last_arr);
        let mut hits = swar_zero_bytes((w_first | fold_mask_first) ^ splat_first)
            & swar_zero_bytes((w_last | fold_mask_last) ^ splat_last);
        while hits != 0 {
            #[cfg(target_endian = "little")]
            let lane = (hits.trailing_zeros() >> 3) as usize;
            #[cfg(target_endian = "big")]
            let lane = 7usize.saturating_sub((hits.trailing_zeros() >> 3) as usize);
            let cand = pos.saturating_add(lane);
            if nlen <= 2
                || haystack
                    .get(cand.saturating_add(1)..cand.saturating_add(last_idx))
                    .zip(needle_lower.get(1..last_idx))
                    .is_some_and(|(h, n)| h.eq_ignore_ascii_case(n))
            {
                return true;
            }
            hits &= hits.wrapping_sub(1);
        }
        pos = pos.saturating_add(8);
    }
    while pos < end {
        let f_ok = haystack.get(pos).is_some_and(|&b| (b | fold_first) == first_lo);
        if f_ok
            && haystack
                .get(pos.saturating_add(last_idx))
                .is_some_and(|&b| (b | fold_last) == last_lo)
            && (nlen <= 2
                || haystack
                    .get(pos.saturating_add(1)..pos.saturating_add(last_idx))
                    .zip(needle_lower.get(1..last_idx))
                    .is_some_and(|(h, n)| h.eq_ignore_ascii_case(n)))
        {
            return true;
        }
        pos = pos.saturating_add(1);
    }
    false
}

#[inline]
fn contains_ci(haystack: &str, needle_lower: &str) -> bool {
    if needle_lower.is_empty() {
        return true;
    }
    if haystack.is_ascii() {
        if !needle_lower.is_ascii() || haystack.len() < needle_lower.len() {
            return false;
        }
        return contains_ascii_ci(haystack.as_bytes(), needle_lower.as_bytes());
    }
    haystack.to_lowercase().contains(needle_lower)
}

fn task_key_matches(key_prefix_lower: &str, number: u64, needle_lower: &str) -> bool {
    let mut num_buf = [0u8; 20];
    let mut pos = num_buf.len();
    let mut n = number;
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = num_buf.get_mut(pos) {
            *slot = b'0'.saturating_add((n % 10) as u8);
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    let digits = num_buf.get(pos..).unwrap_or_default();
    let total = key_prefix_lower.len().saturating_add(1).saturating_add(digits.len());
    if total <= 64 {
        let mut stack = [0u8; 64];
        let p_len = key_prefix_lower.len();
        if let Some(dst) = stack.get_mut(..p_len) {
            dst.copy_from_slice(key_prefix_lower.as_bytes());
        }
        if let Some(dash) = stack.get_mut(p_len) {
            *dash = b'-';
        }
        if let Some(dst) = stack.get_mut(p_len.saturating_add(1)..total) {
            dst.copy_from_slice(digits);
        }
        if let Some(key_bytes) = stack.get(..total)
            && let Ok(key_str) = std::str::from_utf8(key_bytes)
        {
            return key_str.contains(needle_lower);
        }
    }
    format!("{key_prefix_lower}-{number}").contains(needle_lower)
}

fn sort_or_top_k<F>(out: &mut Vec<&Task>, limit: Option<usize>, mut cmp: F)
where
    F: FnMut(&&Task, &&Task) -> std::cmp::Ordering,
{
    if let Some(k) = limit {
        if k == 0 {
            out.clear();
            return;
        }
        if k < out.len() {
            out.select_nth_unstable_by(k, &mut cmp);
            out.truncate(k);
        }
    }
    out.sort_unstable_by(cmp);
}

pub fn list(state: &State, caller: &Principal, filter: &ListFilter) -> Vec<TaskView> {
    if filter.limit == Some(0) {
        return Vec::new();
    }
    let allowed_statuses: Option<Vec<&str>> = if filter.open || !filter.status.is_empty() {
        let statuses: Vec<(Option<String>, Option<Category>)> =
            filter.status.iter().map(|s| (state.resolve_status(s), Category::parse(s))).collect();
        let allowed: Vec<&str> = state
            .statuses
            .values()
            .filter(|s| {
                (!filter.open || s.category.is_open())
                    && (statuses.is_empty()
                        || statuses.iter().any(|(id, cat)| {
                            id.as_deref() == Some(s.id.as_str()) || *cat == Some(s.category)
                        }))
            })
            .map(|s| s.id.as_str())
            .collect();
        if allowed.is_empty() {
            return Vec::new();
        }
        Some(allowed)
    } else {
        None
    };
    let mut labels: Vec<String> = Vec::with_capacity(filter.label.len());
    for l in &filter.label {
        let Some(resolved) = state.resolve_label(l) else {
            return Vec::new();
        };
        labels.push(resolved);
    }
    let project: Option<String> = match filter.project.as_deref() {
        None => None,
        Some(p) => {
            let Some(resolved) = state.resolve_project(p) else {
                return Vec::new();
            };
            Some(resolved)
        }
    };
    let search = filter.search.as_deref().map(str::to_lowercase);
    let key_prefix_lower = search.as_ref().map(|_| state.settings.key_prefix.to_lowercase());
    let mut out: Vec<&Task> = state
        .live_tasks()
        .filter(|t| t.archived == filter.archived)
        .filter(|t| !filter.mine || is_mine(t, caller))
        .filter(|t| !filter.attention || t.attention.is_some())
        .filter(|t| {
            allowed_statuses.as_ref().is_none_or(|allowed| allowed.contains(&t.status.as_str()))
        })
        .filter(|t| match filter.assignee.as_deref() {
            None => true,
            Some("me") => is_mine(t, caller),
            Some(id) => {
                t.assignee.as_ref().is_some_and(|a| a.id() == id)
                    || t.delegate.as_ref().is_some_and(|d| d.principal == id)
            }
        })
        .filter(|t| labels.iter().all(|l| t.labels.contains(l)))
        .filter(|t| project.as_ref().is_none_or(|p| t.project.as_ref() == Some(p)))
        .filter(|t| match (&search, &key_prefix_lower) {
            (Some(q), Some(kp)) => {
                task_key_matches(kp, t.number, q)
                    || contains_ci(&t.title, q)
                    || contains_ci(&t.description.text, q)
            }
            _ => true,
        })
        .collect();
    match filter.order {
        Order::Manual => sort_or_top_k(&mut out, filter.limit, |a, b| {
            a.sort_key.cmp(&b.sort_key).then_with(|| a.id.cmp(&b.id))
        }),
        Order::Priority => sort_or_top_k(&mut out, filter.limit, |a, b| {
            priority_rank(a.priority)
                .cmp(&priority_rank(b.priority))
                .then_with(|| a.sort_key.cmp(&b.sort_key))
                .then_with(|| a.id.cmp(&b.id))
        }),
        Order::Updated => sort_or_top_k(&mut out, filter.limit, |a, b| {
            b.updated_at
                .cmp(&a.updated_at)
                .then_with(|| a.number.cmp(&b.number))
                .then_with(|| a.id.cmp(&b.id))
        }),
        Order::Created => sort_or_top_k(&mut out, filter.limit, |a, b| {
            b.number.cmp(&a.number).then_with(|| a.id.cmp(&b.id))
        }),
    }
    out.into_iter().map(|task| view(state, task)).collect()
}

pub fn detail(state: &State, reference: &str) -> Option<TaskDetail> {
    let id = state.resolve_task(reference)?;
    let task = state.tasks.get(&id)?;
    let mut comments: Vec<Comment> =
        state.comments.values().filter(|c| c.task == id && !c.deleted).cloned().collect();
    comments.sort_by(|a, b| a.created_at.cmp(&b.created_at).then(a.id.cmp(&b.id)));
    Some(TaskDetail {
        view: view(state, task),
        comments,
        relations: state
            .relations
            .values()
            .filter(|r| r.from == id || r.to == id)
            .cloned()
            .collect(),
        sessions: state.sessions.values().filter(|s| s.task == id).cloned().collect(),
        children: state
            .live_tasks()
            .filter(|t| t.parent.as_deref() == Some(id.as_str()))
            .map(|t| state.task_key(t))
            .collect(),
    })
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;

    #[test]
    fn contains_ascii_ci_matches_lowercase_contains_across_lengths_and_boundaries() {
        let hay = "01234567AbCdEfGh89!@#Hello_World-XYZ_tail";
        for needle in [
            "",
            "a",
            "z",
            "0",
            "ab",
            "gh",
            "tail",
            "abcdefgh",
            "hello_world",
            "xyz_tail",
            "7abcdef",
            "01234567abcdefgh89!@#hello_world-xyz_tail",
            "notfound",
            "tail!",
            "01234567abcdefgh89!@#hello_world-xyz_tail_longer",
        ] {
            assert_eq!(
                contains_ci(hay, needle),
                hay.to_lowercase().contains(needle),
                "needle={needle:?}"
            );
        }
    }
}
