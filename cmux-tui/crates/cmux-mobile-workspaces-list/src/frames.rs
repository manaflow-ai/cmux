//! The hand-off to the main thread: at most one frame per display frame, the
//! store's latest state against what the list shows now.
//!
//! - **Coalescing.** Deltas that land between two frames go out together:
//!   each one re-prepares the pending frame against what the list shows, so
//!   the main thread never sees a queue of old states, only the newest.
//! - **Retargeting.** A frame is always worked out from what the list shows
//!   (the target of the last frame it took), never from a frame still
//!   waiting. A change that arrives while rows are still sliding goes from
//!   where they are going to the newest place; nothing waits behind the
//!   first animation, and a row inserted and deleted between two frames
//!   never shows.
//! - **Two lanes.** `structure` is the animated batch (inserts, deletes,
//!   moves). `values` are the rows that stayed but changed in place: they
//!   redraw at once, unanimated. A row the batch inserts (itself, or with
//!   its section) is never in `values`: it draws fresh.
//! - **No holds.** Taking a frame is O(1) plus the changed rows: no sort,
//!   group or diff on the main thread; the batch was worked out when the
//!   change arrived, on the thread that delivered it.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::diff::{self, IndexPath, StructureChange};
use crate::plan::{FxHashMap, Plan, PlanRow, RowKey, RowKind};

/// A plan with its index, built once off the main thread.
#[derive(Debug, Default)]
pub struct Indexed {
    pub plan: Plan,
    pub index: HashMap<RowKey, IndexPath>,
}

impl Indexed {
    pub fn new(plan: Plan) -> Arc<Self> {
        let index = plan.index();
        Arc::new(Indexed { plan, index })
    }
}

/// A row that changed in place: redraw it, without animation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ValueChange {
    /// Where it is in the frame's target plan.
    pub at: IndexPath,
    pub key: RowKey,
    /// The row may draw taller or shorter: let the layout measure it again
    /// (the reader anchor keeps the row being read in place).
    pub height_changed: bool,
}

/// What the main thread applies on one display frame.
#[derive(Debug, Clone)]
pub struct Frame {
    /// The plan version the list showed before this frame.
    pub base: u64,
    /// What the list shows after it: the data source reads this plan.
    pub target: Arc<Indexed>,
    /// The animated batch; empty when nothing moved, arrived or left.
    pub structure: StructureChange,
    /// The rows to redraw in place, unanimated, at their target index paths.
    pub values: Vec<ValueChange>,
}

#[derive(Debug, Default, Clone, Copy)]
struct Touched {
    height_changed: bool,
}

#[derive(Debug)]
struct State {
    /// What the list shows: the target of the last frame taken.
    shown: Arc<Indexed>,
    /// The newest plan with its batch against `shown`, waiting for a frame.
    ready: Option<(Arc<Indexed>, StructureChange)>,
    /// Rows whose value changed since `shown`.
    values: FxHashMap<RowKey, Touched>,
}

/// The frame mailbox. Any thread prepares; the main thread takes.
#[derive(Debug)]
pub struct Frames {
    state: Mutex<State>,
}

impl Default for Frames {
    fn default() -> Self {
        Frames::new(Indexed::new(Plan::default()))
    }
}

impl Frames {
    pub fn new(shown: Arc<Indexed>) -> Self {
        Frames { state: Mutex::new(State { shown, ready: None, values: FxHashMap::default() }) }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // A panic while the lock was held leaves plain data: keep going with it.
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// What the list shows now.
    pub fn shown(&self) -> Arc<Indexed> {
        self.lock().shown.clone()
    }

    /// Whether a frame is waiting.
    pub fn pending(&self) -> bool {
        let state = self.lock();
        state.ready.is_some() || !state.values.is_empty()
    }

    /// Rows whose values changed (called as each change lands, any thread).
    pub fn touch(&self, rows: impl IntoIterator<Item = (RowKey, bool)>) {
        let mut state = self.lock();
        for (key, height_changed) in rows {
            state.values.entry(key).or_default().height_changed |= height_changed;
        }
    }

    /// Make `latest` the next frame's target: its batch against what the
    /// list shows, worked out here (off the main thread) without holding the
    /// lock the main thread takes frames under.
    pub fn prepare(&self, latest: Arc<Indexed>) {
        self.prepare_with(latest, Vec::new());
    }

    /// [`Self::prepare`] with the rows whose values changed with it, so
    /// both land on the same frame.
    pub fn prepare_with(&self, latest: Arc<Indexed>, touched: Vec<(RowKey, bool)>) {
        loop {
            let shown = self.lock().shown.clone();
            let change = diff::structure(&shown.plan, &latest.plan);
            let rows_changed = changed_rows(&shown, &latest);
            let mut state = self.lock();
            if !Arc::ptr_eq(&state.shown, &shown) {
                // The main thread took a frame meanwhile: work it out again against that.
                continue;
            }
            // A newer prepare may have won the race: keep the newer plan.
            if state
                .ready
                .as_ref()
                .is_some_and(|(ready, _)| ready.plan.version > latest.plan.version)
            {
                for (key, height_changed) in touched {
                    state.values.entry(key).or_default().height_changed |= height_changed;
                }
                return;
            }
            for key in rows_changed {
                state.values.entry(key).or_default();
            }
            for (key, height_changed) in touched {
                state.values.entry(key).or_default().height_changed |= height_changed;
            }
            state.ready = Some((latest, change));
            return;
        }
    }

    /// Which of `keys` the plan on screen or the waiting one lists.
    pub fn holding(
        &self,
        keys: impl IntoIterator<Item = RowKey>,
    ) -> std::collections::HashSet<RowKey> {
        let state = self.lock();
        keys.into_iter()
            .filter(|key| {
                state.shown.index.contains_key(key)
                    || state.ready.as_ref().is_some_and(|(ready, _)| ready.index.contains_key(key))
            })
            .collect()
    }

    /// The next frame, or `None` when nothing changed. Main thread: O(1)
    /// plus the rows that changed in place.
    pub fn take(&self) -> Option<Frame> {
        let mut state = self.lock();
        if state.ready.is_none() && state.values.is_empty() {
            return None;
        }
        let base = state.shown.plan.version;
        let (target, structure) = match state.ready.take() {
            Some((target, structure)) => (target, structure),
            None => (state.shown.clone(), StructureChange::default()),
        };
        let touched = std::mem::take(&mut state.values);
        let mut values: Vec<ValueChange> = Vec::with_capacity(touched.len());
        for (key, touched) in touched {
            // Drawn fresh when it arrives, and gone when it leaves: only rows on both sides redraw.
            if !state.shown.index.contains_key(&key) {
                continue;
            }
            let Some(&at) = target.index.get(&key) else { continue };
            // A row the batch inserts (out of a deleted section, or into an
            // inserted one with its section) gets a fresh cell already.
            if structure.inserted_sections.contains(&at.section)
                || structure.inserted_items.binary_search(&at).is_ok()
            {
                continue;
            }
            values.push(ValueChange { at, key, height_changed: touched.height_changed });
        }
        values.sort_unstable_by_key(|v| v.at);
        state.shown = target.clone();
        Some(Frame { base, target, structure, values })
    }

    /// Show `plan` with no animation (first paint, or after the list was
    /// rebuilt); drops any waiting frame.
    pub fn reset(&self, plan: Arc<Indexed>) {
        let mut state = self.lock();
        state.shown = plan;
        state.ready = None;
        state.values.clear();
    }
}

#[inline]
fn same_arc_str(a: &Arc<str>, b: &Arc<str>) -> bool {
    Arc::ptr_eq(a, b) || a == b
}

#[inline]
fn same_plan_row(a: &PlanRow, b: &PlanRow) -> bool {
    if a.key != b.key || a.depth != b.depth || !same_arc_str(&a.id, &b.id) {
        return false;
    }
    match (&a.kind, &b.kind) {
        (RowKind::Title { section: x }, RowKind::Title { section: y }) => x == y,
        (
            RowKind::Workspace { mac: ma, workspace: wa },
            RowKind::Workspace { mac: mb, workspace: wb },
        ) => same_arc_str(ma, mb) && same_arc_str(wa, wb),
        (
            RowKind::GroupHeader { mac: ma, group: ga, name: na, folded: fa, members: ca },
            RowKind::GroupHeader { mac: mb, group: gb, name: nb, folded: fb, members: cb },
        ) => {
            fa == fb
                && ca == cb
                && same_arc_str(ma, mb)
                && same_arc_str(ga, gb)
                && same_arc_str(na, nb)
        }
        _ => false,
    }
}

/// Rows on both sides whose plan entry changed (a group header's fold or
/// count, a row's depth): they redraw in place.
fn changed_rows(shown: &Indexed, latest: &Indexed) -> Vec<RowKey> {
    let mut out = Vec::new();
    let unique_shown = shown.index.len() == shown.plan.row_count();
    for (s, section) in latest.plan.sections.iter().enumerate() {
        let shown_rows = if unique_shown {
            shown.plan.sections.get(s).map(|sec| sec.rows.as_slice())
        } else {
            None
        };
        for (i, row) in section.rows.iter().enumerate() {
            if let Some(old) = shown_rows.and_then(|rows| rows.get(i))
                && old.key == row.key
            {
                if !same_plan_row(old, row) {
                    out.push(row.key);
                }
                continue;
            }
            if let Some(&at) = shown.index.get(&row.key)
                && shown.plan.row(at).is_some_and(|old| !same_plan_row(old, row))
            {
                out.push(row.key);
            }
        }
    }
    out
}
