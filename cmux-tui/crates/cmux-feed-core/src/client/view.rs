//! `feed.view.read`'s answer (plans/cmux-next/feed-page.md section 2): the
//! layouts of Swift `FeedListSections` and `FeedInboxGroups`, read from the
//! mirror's ordered list (no sort per read), with each item's row content,
//! pending mark and GitHub detail.

use std::collections::HashMap;

use serde::Deserialize;
use serde_json::{Number, Value, json};

use super::filter::{Filter, Matcher};
use super::github::{self, GitHubSync};
use super::item::FeedItem;
use super::mirror::Mirror;
use super::row::{Place, Row};

/// `feed.view.read` answers at most this many entries.
pub const MAX_VIEW_ENTRIES: usize = 2000;
const DAY_MS: i64 = 86_400_000;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Layout {
    /// Open requests pinned on top (by priority, then newest), the rest
    /// below, newest first.
    #[default]
    List,
    /// Needs you, Today and Earlier; thread members collapse under the newest.
    Inbox,
    /// The open requests only.
    NeedsYou,
}

/// `feed.view.read` params.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ViewRequest {
    #[serde(default)]
    pub layout: Layout,
    #[serde(default)]
    pub filter: Option<Filter>,
    /// The reader's offset from UTC in minutes (Today is its calendar day).
    #[serde(default)]
    pub tz_offset_min: Option<i32>,
    #[serde(default)]
    pub limit: Option<usize>,
}

/// The account a view is for: the cloud lease's person (`id`, the lease
/// identity, which names the project or server too; `user`, the person's user
/// id). A reader that keeps anything from a view keys it by `id`, so another
/// account's view never inherits it, even before its first snapshot.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ViewAccount<'a> {
    pub id: &'a str,
    pub user: Option<&'a str>,
}

/// What a view reads besides the mirror.
pub struct ViewContext<'a> {
    pub mirror: &'a Mirror,
    /// The lease's person; `None` signed out (no lease, or a chief token's).
    pub account: Option<ViewAccount<'a>>,
    pub now: i64,
    pub github: Option<&'a GitHubSync>,
    pub github_enabled: bool,
    pub reports_available: bool,
    /// Names an item's agent, workspace and tab from the daemon's store.
    pub place: &'a dyn Fn(&FeedItem) -> Option<Place>,
}

impl ViewContext<'_> {
    /// One item as the page reads it: its wire JSON, `pending`, `row`, and
    /// for a GitHub item `github` and `github_actions`.
    pub fn item(&self, item: &FeedItem) -> Value {
        let mut value = item.to_value();
        let place = (self.place)(item);
        let detail = self.github.and_then(|github| github.detail(item));
        if let Some(object) = value.as_object_mut() {
            object.insert("pending".to_owned(), Value::Bool(self.mirror.is_pending(&item.id)));
            object.insert("row".to_owned(), Row::of(item, place.as_ref()).into_value());
            if let Some(detail) = detail {
                object.insert("github".to_owned(), detail.to_value());
            }
            if let Some(actions) = github::actions(item, detail) {
                object.insert(
                    "github_actions".to_owned(),
                    Value::Array(
                        actions.into_iter().map(|a| Value::String(a.to_owned())).collect(),
                    ),
                );
            }
        }
        value
    }

    /// The whole view.
    // perf-hot: 12ms feed-view-read (the page's read on open and on every feed change)
    pub fn view(&self, request: &ViewRequest) -> Value {
        let matcher = Matcher::new(request.filter.clone().unwrap_or_default());
        let limit = request.limit.unwrap_or(MAX_VIEW_ENTRIES).min(MAX_VIEW_ENTRIES);
        // Each group: its id, the entries built (at least the shown ones),
        // and how many entries it has in all.
        let mut groups: Vec<(&str, Vec<Entry<'_>>, usize)> = Vec::with_capacity(3);
        let everything = matcher.is_everything();
        match request.layout {
            // Unfiltered, the list is already in group order (open requests
            // first, counted by the ledger): build the page only, O(page)
            // however many items the feed holds.
            Layout::List | Layout::NeedsYou if everything => {
                let open = self.mirror.counts().open_requests.min(self.mirror.list_len());
                let mut list = self.mirror.list();
                let shown = open.min(limit);
                let id = if request.layout == Layout::List { "requests" } else { "needs_you" };
                groups.push((id, list.by_ref().take(shown).map(Entry::single).collect(), open));
                if request.layout == Layout::List {
                    let rest_shown = if shown == open { limit.saturating_sub(shown) } else { 0 };
                    let rest = list.take(rest_shown).map(Entry::single).collect();
                    groups.push(("rest", rest, self.mirror.list_len().saturating_sub(open)));
                }
            }
            Layout::List => {
                // Single pass over the mirror list: open requests always precede the rest, so
                // `reqs.len()` is already final when the first non-request arrives.
                let mut reqs = Vec::new();
                let mut req_total = 0usize;
                let mut rest = Vec::new();
                let mut rest_total = 0usize;
                for item in self.mirror.list() {
                    if !matcher.keeps(item) {
                        continue;
                    }
                    if item.is_open_request() {
                        if reqs.len() < limit {
                            reqs.push(Entry::single(item));
                        }
                        req_total += 1;
                    } else {
                        if reqs.len() + rest.len() < limit {
                            rest.push(Entry::single(item));
                        }
                        rest_total += 1;
                    }
                }
                groups.push(("requests", reqs, req_total));
                groups.push(("rest", rest, rest_total));
            }
            Layout::NeedsYou => {
                // Open requests occupy the prefix of `mirror.list()`; stop at the first non-request.
                let mut reqs = Vec::new();
                let mut req_total = 0usize;
                for item in self.mirror.list().take_while(|item| item.is_open_request()) {
                    if matcher.keeps(item) {
                        if reqs.len() < limit {
                            reqs.push(Entry::single(item));
                        }
                        req_total += 1;
                    }
                }
                groups.push(("needs_you", reqs, req_total));
            }
            Layout::Inbox => {
                // Single pass over `mirror.list()`, collapsing Today and Earlier threads inline
                // without building intermediate item vectors or running `matcher.keeps` twice.
                let offset = i64::from(request.tz_offset_min.unwrap_or(0)).saturating_mul(60_000);
                let day = |ms: i64| ms.saturating_add(offset).div_euclid(DAY_MS);
                let today = day(self.now);
                let mut needs_you = Vec::new();
                let mut needs_you_total = 0usize;
                let mut today_entries: Vec<Entry<'_>> = Vec::new();
                let mut today_index: HashMap<&str, usize> = HashMap::new();
                let mut earlier_entries: Vec<Entry<'_>> = Vec::new();
                let mut earlier_index: HashMap<&str, usize> = HashMap::new();
                for item in self.mirror.list() {
                    if !everything && !matcher.keeps(item) {
                        continue;
                    }
                    if item.is_open_request() {
                        if needs_you.len() < limit {
                            needs_you.push(Entry::single(item));
                        }
                        needs_you_total += 1;
                    } else if day(item.created_at) == today {
                        push_threaded(&mut today_entries, &mut today_index, item);
                    } else {
                        push_threaded(&mut earlier_entries, &mut earlier_index, item);
                    }
                }
                groups.push(("needs_you", needs_you, needs_you_total));
                groups.push(whole("today", today_entries));
                groups.push(whole("earlier", earlier_entries));
            }
        }
        let total: usize = groups.iter().map(|(_, _, len)| len).sum();
        let mut left = limit;
        let groups: Vec<Value> = groups
            .into_iter()
            .map(|(id, entries, _)| {
                let shown = entries.len().min(left);
                left = left.saturating_sub(shown);
                let entries: Vec<Value> =
                    entries.iter().take(shown).map(|entry| entry.to_value(self)).collect();
                object([("id", Value::String(id.to_owned())), ("entries", Value::Array(entries))])
            })
            .collect();
        let counts = self.mirror.counts();
        let connection = self.mirror.connection();
        let connection_value = match connection.reason() {
            Some(reason) => json!({"state": connection.state(), "reason": reason}),
            None => json!({"state": connection.state()}),
        };
        let mut view = json!({
            "revision": self.mirror.revision(),
            "loaded": self.mirror.loaded(),
            "account": self.account.map(|account| json!({"id": account.id, "user": account.user})),
            "connection": connection_value,
            "counts": {
                "open_requests": counts.open_requests,
                "unread_notices": counts.unread_notices,
                "badge": counts.badge(),
                "unread": counts.unread,
            },
            "github": {"enabled": self.github_enabled},
            "reports": {"available": self.reports_available},
            "total": total,
        });
        // Moved in, not through `json!`: it serializes an embedded `Value`
        // again, which deep-copied every entry (three times per item).
        if let Value::Object(members) = &mut view {
            members.insert("groups".to_owned(), Value::Array(groups));
        }
        view
    }
}

/// One row: an item, or a collapsed thread headed by its newest item.
struct Entry<'a> {
    /// The newest item.
    head: &'a FeedItem,
    /// The thread's older items, newest first.
    members: Vec<&'a FeedItem>,
}

impl<'a> Entry<'a> {
    fn single(item: &'a FeedItem) -> Self {
        Self { head: item, members: Vec::new() }
    }

    fn to_value(&self, context: &ViewContext<'_>) -> Value {
        let head = self.head;
        // Unique across groups: a thread can head an entry in Today and
        // another in Earlier, and open requests of one thread stay apart.
        let id = match &head.thread {
            Some(thread) => format!("thread:{thread}:{}", head.id),
            None => head.id.clone(),
        };
        let members: Vec<Value> = self.members.iter().map(|item| context.item(item)).collect();
        let unread = std::iter::once(head)
            .chain(self.members.iter().copied())
            .filter(|item| item.is_unread())
            .count();
        object([
            ("id", Value::String(id)),
            ("item", context.item(head)),
            ("members", Value::Array(members)),
            ("unread", Value::Number(Number::from(unread))),
        ])
    }
}

/// Appends `item` into a newest-first collapsed thread list, folding members
/// that share `item.thread` under the newest head.
fn push_threaded<'a>(
    entries: &mut Vec<Entry<'a>>,
    index: &mut HashMap<&'a str, usize>,
    item: &'a FeedItem,
) {
    match &item.thread {
        Some(thread) => match index.get(thread.as_str()) {
            Some(&at) => {
                if let Some(entry) = entries.get_mut(at) {
                    entry.members.push(item);
                }
            }
            None => {
                index.insert(thread.as_str(), entries.len());
                entries.push(Entry::single(item));
            }
        },
        None => entries.push(Entry::single(item)),
    }
}

/// A group whose entries are all built: its id, entries and their count.
fn whole<'a>(id: &'a str, entries: Vec<Entry<'a>>) -> (&'a str, Vec<Entry<'a>>, usize) {
    let len = entries.len();
    (id, entries, len)
}

/// A JSON object of values already built, moved in. `json!` would copy each
/// one: it serializes an embedded `Value` into a new tree.
fn object<const N: usize>(members: [(&str, Value); N]) -> Value {
    Value::Object(members.into_iter().map(|(key, value)| (key.to_owned(), value)).collect())
}
