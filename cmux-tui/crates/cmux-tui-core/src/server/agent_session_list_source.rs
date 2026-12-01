//! Stubbed `server/agent_session_list_source.rs` (acpmux list crates removed).

use std::collections::{HashSet, VecDeque};
use std::io;
use std::ops::ControlFlow;
use std::path::Path;
use std::time::{Duration, Instant};

use super::{AcpmuxLink, LinkError};

const KEYS_PER_PAGE: usize = 100;

/// The capability of a daemon that answers rows by key.
pub(crate) const INFO_ROWS: &str = "info-rows-v1";

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct RowKey {
    pub(crate) origin: String,
    pub(crate) chat_id: String,
}

impl RowKey {
    pub(crate) fn new(origin: impl Into<String>, chat_id: impl Into<String>) -> Self {
        Self { origin: origin.into(), chat_id: chat_id.into() }
    }
}

#[derive(Clone, Debug, Default)]
pub(crate) struct ExtraJson(pub(crate) String);

impl ExtraJson {
    pub(crate) fn get(&self) -> &str {
        &self.0
    }
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Summary {
    pub(crate) origin: String,
    pub(crate) chat_id: String,
    pub(crate) parent: Option<RowKey>,
    pub(crate) harness: String,
    pub(crate) state: String,
    pub(crate) cwd: String,
    pub(crate) folder: Option<String>,
    pub(crate) archived: bool,
    pub(crate) extra: ExtraJson,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ListView {
    Live,
    All,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct ListFilter {
    pub(crate) origin: Option<String>,
    pub(crate) cwd: Option<String>,
}

/// What [`open`] found on the socket.
pub(crate) enum Opened {
    #[allow(dead_code)]
    List(Source),
    V1,
}

/// A v2 list connection placeholder.
pub(crate) struct Source;

/// Opens a list connection; returns `Opened::V1` since the legacy acpmux v2 list client was removed.
pub(crate) fn open(_socket: &Path, _within: Duration) -> io::Result<Opened> {
    Ok(Opened::V1)
}

impl Source {
    pub(crate) fn walk(
        &mut self,
        _view: ListView,
        _filter: Option<ListFilter>,
        _each: impl FnMut(Vec<Summary>) -> ControlFlow<()>,
    ) -> io::Result<()> {
        Ok(())
    }
}

pub(crate) fn extras(summary: &Summary) -> serde_json::Map<String, serde_json::Value> {
    serde_json::from_str(summary.extra.get()).unwrap_or_default()
}

pub(crate) fn bounded_away(summary: &Summary) -> bool {
    summary.extra.get().trim() == "{}"
}

pub(crate) fn v1_status(
    summary: &Summary,
    extra: &serde_json::Map<String, serde_json::Value>,
) -> String {
    extra
        .get("status")
        .and_then(serde_json::Value::as_str)
        .map_or_else(|| summary.state.clone(), str::to_owned)
}

pub(crate) struct FamilyPage {
    pub(crate) rows: Vec<Summary>,
    pub(crate) cold_unread: bool,
    pub(crate) deeper: Vec<RowKey>,
}

pub(crate) trait Family {
    fn family(
        &mut self,
        root: &RowKey,
        cold: bool,
        each: &mut dyn FnMut(FamilyPage) -> ControlFlow<()>,
    ) -> io::Result<()>;
}

impl Family for Source {
    fn family(
        &mut self,
        _root: &RowKey,
        _cold: bool,
        _each: &mut dyn FnMut(FamilyPage) -> ControlFlow<()>,
    ) -> io::Result<()> {
        Ok(())
    }
}

pub(crate) fn kin(
    list: &mut impl Family,
    root: &str,
    max: usize,
    with_cold: bool,
) -> io::Result<Vec<Summary>> {
    let root = RowKey::new("local", root);
    let mut seen = HashSet::from([root.clone()]);
    let mut left_out = HashSet::new();
    let mut asked = HashSet::new();
    let mut asks = VecDeque::from([root]);
    let mut found = Vec::new();
    while let Some(key) = asks.pop_front() {
        if found.len() >= max {
            break;
        }
        if !asked.insert(key.clone()) {
            continue;
        }
        let mut cold_unread = false;
        for cold in [false, true] {
            if cold && !(with_cold && cold_unread) {
                break;
            }
            list.family(&key, cold, &mut |page| {
                cold_unread |= page.cold_unread;
                asks.extend(page.deeper);
                for row in page.rows {
                    let row_key = RowKey::new(row.origin.as_str(), row.chat_id.as_str());
                    if row.origin != "local"
                        || row.parent.as_ref().is_some_and(|parent| left_out.contains(parent))
                    {
                        left_out.insert(row_key);
                        continue;
                    }
                    if !seen.insert(row_key.clone()) {
                        continue;
                    }
                    if cold {
                        asks.push_back(row_key);
                    }
                    found.push(row);
                    if found.len() >= max {
                        return ControlFlow::Break(());
                    }
                }
                ControlFlow::Continue(())
            })?;
            if found.len() >= max {
                break;
            }
        }
    }
    Ok(found)
}

pub(crate) fn rows_by_id(
    link: &AcpmuxLink,
    ids: Vec<String>,
    within: Duration,
) -> Result<Vec<serde_json::Value>, LinkError> {
    let deadline = Instant::now() + within;
    let mut queue: VecDeque<String> = ids.into();
    let mut rows = Vec::new();
    while !queue.is_empty() {
        let ask: Vec<String> = queue.drain(..queue.len().min(KEYS_PER_PAGE)).collect();
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(LinkError::Timeout);
        }
        let mut reply =
            link.call("_acpmux/info", serde_json::json!({"sessionIds": ask, "row": true}), left)?;
        let Some(serde_json::Value::Array(got)) =
            reply.get_mut("rows").map(serde_json::Value::take)
        else {
            return Err(LinkError::BadList("rows by id held no rows".into()));
        };
        let rest: Vec<String> = reply
            .get("rest")
            .and_then(serde_json::Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(serde_json::Value::as_str)
            .map(str::to_owned)
            .collect();
        if got.is_empty() && !rest.is_empty() {
            return Err(LinkError::BadList("rows by id answered none of its ids".into()));
        }
        rows.extend(got);
        for id in rest.into_iter().rev() {
            queue.push_front(id);
        }
    }
    super::sort_newest_first(&mut rows);
    Ok(rows)
}
