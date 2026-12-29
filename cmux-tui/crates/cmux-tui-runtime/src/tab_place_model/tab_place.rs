//! Pure tab placement anchor/slot/settle model extracted from `mux::tab_strip`.

use crate::SurfaceId;

/// The tab or the strip end that a new tab is put next to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Anchor {
    After(SurfaceId),
    AfterCreation(String),
    Before(SurfaceId),
    Start,
}

/// A checked [`TabPlaceRequest`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TabPlace {
    pub anchor: Anchor,
    pub joins: bool,
}


/// One entry of a pane's strip as the place rules see it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Slot {
    /// The tab of the entry.
    pub tab: Option<SurfaceId>,
    /// A pinned tab: no placed tab goes before it.
    pub pinned: bool,
    /// The tab group run of the entry: entries with one number are one run.
    pub group: Option<usize>,
}

/// The side of a strip entry, or the strip end, that a new tab takes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Wanted {
    /// Right after the entry at this index.
    After(usize),
    /// Right before the entry at this index.
    Before(usize),
    Start,
    End,
}

/// The index of `slots` that a new tab takes, and the run that it joins.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Settled {
    pub index: usize,
    pub joined: Option<usize>,
}

/// Where a new tab lands in `slots`.
///
/// It never lands before a pinned tab. A tab that `joins` takes the slot
/// next to its anchor inside the anchor's run. A tab that does not join
/// never splits a run: a slot inside a run moves to the end of the run when
/// the tab is put after its anchor (as the old `after` field of a browser
/// tab did), and to the start of the run when it is put before its anchor.
pub fn settle(slots: &[Slot], wanted: Wanted, joins: bool) -> Settled {
    let floor = slots.iter().rposition(|slot| slot.pinned).map_or(0, |last| last.saturating_add(1));
    let (raw, anchor, before) = match wanted {
        Wanted::After(anchor) => (anchor.saturating_add(1), Some(anchor), false),
        Wanted::Before(anchor) => (anchor, Some(anchor), true),
        Wanted::Start => (0, None, false),
        Wanted::End => return Settled { index: slots.len(), joined: None },
    };
    let index = raw.clamp(floor, slots.len());
    let group = anchor.and_then(|anchor| slots.get(anchor)).and_then(|slot| slot.group);
    if let Some(group) = group.filter(|_| joins) {
        return Settled { index, joined: Some(group) };
    }
    let (left, right) = slots.split_at(index);
    let around = left
        .iter()
        .filter_map(|slot| slot.group)
        .find(|group| right.iter().any(|slot| slot.group == Some(*group)));
    let in_run = |slot: &Slot| slot.group == around;
    let index = match around {
        None => index,
        Some(_) if before => slots.iter().position(in_run).unwrap_or(index).max(floor),
        Some(_) => slots.iter().rposition(in_run).map_or(index, |last| last.saturating_add(1)),
    };
    Settled { index, joined: None }
}

