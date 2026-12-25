//! Pure reads: `task.list`, `task.get` and the view shape clients render.

use serde::{Deserialize, Serialize};

use crate::ids::Principal;
use crate::model::{AgentSession, Category, Comment, Priority, Relation, State, Task};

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
    let status = state.statuses.get(&task.status);
    TaskView {
        key: state.task_key(task),
        category: status.map_or(Category::Backlog, |s| s.category),
        status_name: status.map_or_else(String::new, |s| s.name.clone()),
        task: task.clone(),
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
fn contains_ci(haystack: &str, needle_lower: &str, scratch: &mut String) -> bool {
    if needle_lower.is_empty() {
        return true;
    }
    if haystack.is_ascii() {
        if !needle_lower.is_ascii() || haystack.len() < needle_lower.len() {
            return false;
        }
        scratch.clear();
        scratch.push_str(haystack);
        scratch.make_ascii_lowercase();
        return scratch.contains(needle_lower);
    }
    haystack.to_lowercase().contains(needle_lower)
}

fn task_key_matches(key_prefix_lower: &str, number: u64, needle_lower: &str) -> bool {
    let mut num_buf = [0u8; 20];
    let mut pos = num_buf.len();
    let mut n = number;
    loop {
        pos -= 1;
        if let Some(slot) = num_buf.get_mut(pos) {
            *slot = b'0' + (n % 10) as u8;
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    let digits = num_buf.get(pos..).unwrap_or_default();
    let total = key_prefix_lower.len() + 1 + digits.len();
    if total <= 64 {
        let mut stack = [0u8; 64];
        let p_len = key_prefix_lower.len();
        if let Some(dst) = stack.get_mut(..p_len) {
            dst.copy_from_slice(key_prefix_lower.as_bytes());
        }
        if let Some(dash) = stack.get_mut(p_len) {
            *dash = b'-';
        }
        if let Some(dst) = stack.get_mut(p_len + 1..total) {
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
    let mut scratch = String::new();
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
                    || contains_ci(&t.title, q, &mut scratch)
                    || contains_ci(&t.description.text, q, &mut scratch)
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
    let task = &state.tasks[&id];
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
