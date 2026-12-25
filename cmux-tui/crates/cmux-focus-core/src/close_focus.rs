//! The focus successor rules for every close kind
//! (plans/cmux-next/close-focus.md; formal model closefocus.tla): one pure
//! function per kind. The focus reducer runs the pane rule ([`pane`]); the
//! app's tab selection, the daemon's active tab and the cmux-tui client run
//! [`tab`] (Chrome's rule), and window and sidebar selection run
//! [`workspace`]. Nothing else decides a successor. ([`live_openers`] keeps
//! the browser's opener tree, for where a link's new tab goes and for
//! [`tab`]'s opener steps.)
//!
//! Shared contract (the model checks in this crate's tests):
//! - C1 a focus that survives stays (closing an unfocused item, or a close
//!   by another client or the daemon of an item this client did not focus,
//!   never moves focus),
//! - C2 the successor is a surviving, shown item,
//! - C3 the successor is none only when no shown item survives,
//! - C4 deterministic: the result depends only on the arguments.
//!
//! The rules compare ids only by identity, so they take any `Eq + Hash`
//! id: the app's string ids, or the small integers its C ABI maps them to.

use crate::state::CloseFocusPolicy;
use std::collections::{HashMap, HashSet};
use std::hash::Hash;

/// The items of `old` after and before `closed` (nearest first), or none
/// when `closed` is not in `old`.
fn around<'a, T: PartialEq>(
    closed: &T,
    old: &'a [T],
) -> Option<(impl Iterator<Item = &'a T>, impl Iterator<Item = &'a T>)> {
    let index = old.iter().position(|id| id == closed)?;
    let (before, rest) = old.split_at_checked(index)?;
    Some((rest.iter().skip(1), before.iter().rev()))
}

/// The item in `old` order to focus after `closed` left: the next surviving
/// one after it, else the previous one (`prefer_next`), or the reverse.
/// None when `closed` was not in `old` or nothing survives.
pub fn neighbor<'a, T: PartialEq>(
    closed: &T,
    old: &'a [T],
    prefer_next: bool,
    survives: impl Fn(&T) -> bool,
) -> Option<&'a T> {
    let (mut after, mut before) = around(closed, old)?;
    if prefer_next {
        after.find(|id| survives(id)).or_else(|| before.find(|id| survives(id)))
    } else {
        before.find(|id| survives(id)).or_else(|| after.find(|id| survives(id)))
    }
}

fn neighbor_refs<'a, T: PartialEq>(
    closed: &T,
    old: &[&'a T],
    prefer_next: bool,
    survives: impl Fn(&T) -> bool,
) -> Option<&'a T> {
    let index = old.iter().position(|id| *id == closed)?;
    let (before, rest) = old.split_at_checked(index)?;
    let after = rest.get(1..).unwrap_or_default();
    if prefer_next {
        after
            .iter()
            .copied()
            .find(|id| survives(id))
            .or_else(|| before.iter().rev().copied().find(|id| survives(id)))
    } else {
        before
            .iter()
            .rev()
            .copied()
            .find(|id| survives(id))
            .or_else(|| after.iter().copied().find(|id| survives(id)))
    }
}

/// The newest pane of `history` in `panes`, else the first of `panes`.
fn entry<'a, T: PartialEq>(panes: &'a [T], history: &'a [T]) -> Option<&'a T> {
    history.iter().find(|id| panes.contains(id)).or_else(|| panes.first())
}

fn first_pane<'a, T: PartialEq>(columns: &'a [Vec<T>], history: &'a [T]) -> Option<&'a T> {
    history
        .iter()
        .find(|id| columns.iter().any(|col| col.contains(id)))
        .or_else(|| columns.iter().flatten().next())
}

/// The pane to focus after `focused` closed. `before` holds the columns of
/// the screen that showed it, in visual order, each its panes in layout
/// order. `after[i]` holds the panes of that same column (by column
/// identity) after the change, empty when the column is gone. `history` is
/// this window's focus history for the workspace, newest first. Returns
/// `focused` when it survives.
///
/// Equivalent to [`pane_or_sibling`] with no split sibling (`None`).
pub fn pane<T: Eq + Hash + Clone>(
    focused: Option<&T>,
    before: &[Vec<T>],
    after: &[Vec<T>],
    history: &[T],
    policy: CloseFocusPolicy,
) -> Option<T> {
    pane_or_sibling(focused, before, after, history, None, policy)
}

/// The pane to focus after `focused` closed, keeping local continuity inside
/// the closed pane's split and column before jumping across columns:
///
/// - `MostRecent`: same-column recent history -> surviving split `sibling` in
///   that column -> same-column neighbor (previous, else next) -> pane that
///   joined that column; once the column is empty, cross-column recent history
///   -> nearest surviving column left (else right), entered at its most recent
///   pane (else first).
/// - `PreviousNeighbor`: surviving split `sibling` in that column ->
///   same-column neighbor (previous, else next) -> pane that joined that
///   column (newest in history, else first); once the column is empty, nearest
///   surviving column left (else right), entered at its most recent pane (else
///   first).
///
/// Column membership uses column identity (`after[column]`), never mere
/// liveness: a pane or sibling that moved to another column in the same
/// snapshot does not count as staying in the closed pane's column.
pub fn pane_or_sibling<T: Eq + Hash + Clone>(
    focused: Option<&T>,
    before: &[Vec<T>],
    after: &[Vec<T>],
    history: &[T],
    sibling: Option<&T>,
    policy: CloseFocusPolicy,
) -> Option<T> {
    pane_or_sibling_ref(focused, before, after, history, sibling, policy).cloned()
}

pub(crate) fn pane_or_sibling_ref<'a, T: Eq + Hash>(
    focused: Option<&'a T>,
    before: &'a [Vec<T>],
    after: &'a [Vec<T>],
    history: &'a [T],
    sibling: Option<&'a T>,
    policy: CloseFocusPolicy,
) -> Option<&'a T> {
    let Some(focused) = focused else { return first_pane(after, history) };
    if after.iter().any(|col| col.contains(focused)) {
        return Some(focused);
    }
    let Some(column) = before.iter().position(|col| col.contains(focused)) else {
        return first_pane(after, history);
    };
    let (Some(old_column), Some(new_column)) = (before.get(column), after.get(column)) else {
        return first_pane(after, history);
    };
    if !new_column.is_empty() {
        let stayed_contains = |id: &T| new_column.contains(id);
        if policy == CloseFocusPolicy::MostRecent
            && let Some(recent) = history.iter().find(|id| *id != focused && stayed_contains(id))
        {
            return Some(recent);
        }
        if let Some(sibling) = sibling.filter(|id| *id != focused && stayed_contains(id)) {
            return Some(sibling);
        }
        if let Some(in_column) = neighbor(focused, old_column, false, stayed_contains) {
            return Some(in_column);
        }
        if let Some(added) =
            history.iter().find(|id| stayed_contains(id)).or_else(|| new_column.first())
        {
            return Some(added);
        }
    }
    if policy == CloseFocusPolicy::MostRecent
        && let Some(recent) =
            history.iter().find(|id| *id != focused && after.iter().any(|col| col.contains(id)))
    {
        return Some(recent);
    }
    // The column is empty or gone: the nearest non-empty column to the
    // left, else to the right.
    let alive = |col: &&Vec<T>| !col.is_empty();
    let (left, right) = after.split_at_checked(column).unwrap_or((after, &[]));
    let next = left.iter().rev().find(alive).or_else(|| {
        right.iter().skip(1).take(before.len().saturating_sub(column).saturating_sub(1)).find(alive)
    });
    let Some(next) = next else { return first_pane(after, history) };
    entry(next, history)
}

/// What Chrome's close rule reads besides the strip order: each link tab's
/// opener (child to opener; relations through tabs that are gone are
/// followed, as Chrome's `FixOpeners` keeps them) and each grouped tab's
/// group. Both empty: the rule is positional only (the daemon, the cmux-tui
/// client).
#[derive(Debug, Clone)]
pub struct TabRelations<T, G = u32> {
    /// Child to the tab that opened it.
    pub opener: HashMap<T, T>,
    /// A grouped tab to its group; an ungrouped tab is absent.
    pub group: HashMap<T, G>,
}

impl<T, G> Default for TabRelations<T, G> {
    fn default() -> Self {
        Self { opener: HashMap::new(), group: HashMap::new() }
    }
}

/// The tab a pane selects after `selected` closed, as Chrome's
/// `TabStripModel::DetermineNewSelectedIndex` picks it
/// (chrome/browser/ui/tabs/tab_strip_model.cc; close-focus.md, Tab). Only a
/// surviving, shown tab (not a member of a collapsed group) qualifies, in
/// this order:
///
/// 1. a tab `selected` opened, the nearest after it, else before it
///    (`GetIndexOfNextWebContentsOpenedBy`);
/// 2. a tab opened by `selected`'s opener (a sibling), nearest after, else
///    before (`GetIndexOfNextWebContentsOpenedByOpenerOf`);
/// 3. `selected`'s opener;
/// 4. in `selected`'s group, the surviving tab right after it, else right
///    before it (shown or not: the group was not collapsed);
/// 5. the nearest shown tab after it, else before it
///    (`GetNextExpandedActiveTab`);
/// 6. none shown: the surviving tab after it, else before it (its group then
///    expands).
///
/// So with no relations, closing the selected tab selects the tab to its
/// right, else the one to its left. One rule for every tab kind and every
/// way a tab closes (Cmd-W, the close button, a middle click, the menus, the
/// CLI, a terminal that exits, a batch close). `old` is the strip order
/// before the close (pinned tabs first), `surviving` the tabs left, `shown`
/// the surviving tabs that are not hidden. A surviving selection stays
/// (closing a tab that is not selected never moves the selection); no
/// selection takes the first shown survivor.
pub fn tab<T: Eq + Hash + Clone, G: Eq>(
    selected: Option<&T>,
    old: &[T],
    surviving: &[T],
    shown: &HashSet<T>,
    relations: &TabRelations<T, G>,
) -> Option<T> {
    tab_with_opener(
        selected,
        old,
        surviving,
        shown,
        !relations.opener.is_empty(),
        |id| relations.opener.get(id),
        &relations.group,
    )
}

pub(crate) fn tab_with_opener<'a, T: Eq + Hash + Clone + 'a, G: Eq>(
    selected: Option<&T>,
    old: &[T],
    surviving: &[T],
    shown: &HashSet<T>,
    has_openers: bool,
    opener_of: impl Fn(&T) -> Option<&'a T>,
    group: &HashMap<T, G>,
) -> Option<T> {
    let Some(selected) = selected else {
        return surviving
            .iter()
            .find(|id| shown.contains(*id))
            .or_else(|| surviving.first())
            .cloned();
    };
    if surviving.contains(selected) {
        return Some(selected.clone());
    }
    let live: HashSet<&T> = surviving.iter().collect();
    let eligible = |id: &T| live.contains(id) && shown.contains(id);
    if let Some(family) =
        chrome_relations_with(selected, old, &live, has_openers, &opener_of, group, eligible)
    {
        return Some(family);
    }
    neighbor(selected, old, true, eligible)
        .or_else(|| surviving.iter().find(|id| shown.contains(*id)))
        .or_else(|| neighbor(selected, old, true, |id| live.contains(id)))
        .or_else(|| surviving.first())
        .cloned()
}

pub(crate) fn tab_in_refs<'a, T: Eq + Hash + Clone + 'a, G: Eq>(
    closed: &T,
    old: &[&T],
    live: &HashSet<&T>,
    has_openers: bool,
    opener_of: &impl Fn(&T) -> Option<&'a T>,
    group: &HashMap<T, G>,
) -> Option<T> {
    let eligible = |id: &T| live.contains(id);
    if let Some(index) = old.iter().position(|id| *id == closed)
        && let Some((before, rest)) = old.split_at_checked(index)
    {
        let after = rest.get(1..).unwrap_or_default();
        if has_openers {
            let is_present = |id: &T| (id == closed || live.contains(id)) && old.contains(&id);
            let opened_by = |parent: &T| -> Option<T> {
                let child = |id: &&T| {
                    eligible(id) && resolve_live_opener(*id, opener_of, &is_present) == Some(parent)
                };
                after
                    .iter()
                    .copied()
                    .find(child)
                    .or_else(|| before.iter().rev().copied().find(child))
                    .cloned()
            };
            if let Some(child) = opened_by(closed) {
                return Some(child);
            }
            if let Some(parent) = resolve_live_opener(closed, opener_of, &is_present) {
                if let Some(sibling) = opened_by(parent) {
                    return Some(sibling);
                }
                if eligible(parent) {
                    return Some(parent.clone());
                }
            }
        }
        if let Some(g) = group.get(closed) {
            let in_group = |id: &T| group.get(id) == Some(g);
            if let Some(pick) = after
                .iter()
                .copied()
                .find(|id| live.contains(id))
                .filter(|id| in_group(id))
                .or_else(|| {
                    before
                        .iter()
                        .rev()
                        .copied()
                        .find(|id| live.contains(id))
                        .filter(|id| in_group(id))
                })
            {
                return Some(pick.clone());
            }
        }
    }
    neighbor_refs(closed, old, true, eligible)
        .or_else(|| old.iter().copied().find(|id| live.contains(id)))
        .cloned()
}

fn resolve_live_opener<'a, T: Eq + Hash + 'a>(
    tab: &T,
    opener_of: &impl Fn(&T) -> Option<&'a T>,
    is_present: &impl Fn(&T) -> bool,
) -> Option<&'a T> {
    let first = opener_of(tab)?;
    if is_present(first) {
        return (first != tab).then_some(first);
    }
    let mut seen: HashSet<&T> = HashSet::with_capacity(4);
    seen.insert(tab);
    let mut parent = Some(first);
    while let Some(current) = parent
        && !is_present(current)
        && seen.insert(current)
    {
        parent = opener_of(current);
    }
    parent.filter(|p| is_present(p) && *p != tab)
}

/// Steps 1 to 4 of [`tab`]: a child of `closed`, a sibling, its opener,
/// then its group's neighbor. None when no step picks (or `closed` is not in
/// `old`).
fn chrome_relations_with<'a, T: Eq + Hash + Clone + 'a, G: Eq>(
    closed: &T,
    old: &[T],
    live: &HashSet<&T>,
    has_openers: bool,
    opener_of: &impl Fn(&T) -> Option<&'a T>,
    group: &HashMap<T, G>,
    eligible: impl Fn(&T) -> bool,
) -> Option<T> {
    let index = old.iter().position(|id| id == closed)?;
    let (before, rest) = old.split_at_checked(index)?;
    let after = rest.get(1..).unwrap_or_default();
    if has_openers {
        // The relations among the tabs left and the closed one, through tabs
        // that left with it (`FixOpeners`).
        let present: HashSet<&T> =
            old.iter().filter(|id| *id == closed || live.contains(id)).collect();
        let is_present = |id: &T| present.contains(id);
        // `GetIndexOfNextWebContentsOpenedBy`: the nearest after, else before.
        let opened_by = |parent: &T| -> Option<T> {
            let child = |id: &&T| {
                eligible(id) && resolve_live_opener(*id, opener_of, &is_present) == Some(parent)
            };
            after.iter().find(child).or_else(|| before.iter().rev().find(child)).cloned()
        };
        if let Some(child) = opened_by(closed) {
            return Some(child);
        }
        if let Some(parent) = resolve_live_opener(closed, opener_of, &is_present) {
            if let Some(sibling) = opened_by(parent) {
                return Some(sibling);
            }
            if eligible(parent) {
                return Some(parent.clone());
            }
        }
    }
    // In its group: the surviving tab right after it, else right before it.
    let group_id = group.get(closed)?;
    let in_group = |id: &T| group.get(id) == Some(group_id);
    after
        .iter()
        .find(|id| live.contains(id))
        .filter(|id| in_group(id))
        .or_else(|| before.iter().rev().find(|id| live.contains(id)).filter(|id| in_group(id)))
        .cloned()
}

/// The rule of 2026-11-08 ("always the tab before it"): the shown tab before
/// `selected`, else the shown tab after it. Kept only for the pinned app
/// FFI's `cmux_close_focus_tab`, so a re-pin does not change the app's
/// selection before the app moves to `cmux_close_focus_tab_chrome`; goes
/// with that symbol at the next ABI change.
pub fn tab_before<T: Eq + Hash + Clone>(
    selected: Option<&T>,
    old: &[T],
    surviving: &[T],
    shown: &HashSet<T>,
) -> Option<T> {
    let Some(selected) = selected else {
        return surviving
            .iter()
            .find(|id| shown.contains(*id))
            .or_else(|| surviving.first())
            .cloned();
    };
    if surviving.contains(selected) {
        return Some(selected.clone());
    }
    let live: HashSet<&T> = surviving.iter().collect();
    let visible = |id: &T| live.contains(id) && shown.contains(id);
    neighbor(selected, old, false, visible)
        .or_else(|| surviving.iter().find(|id| shown.contains(*id)))
        .or_else(|| neighbor(selected, old, false, |id| live.contains(id)))
        .or_else(|| surviving.first())
        .cloned()
}

/// The opener relations among `order`, from `opener` (child to opener,
/// possibly naming tabs that are gone), for a link tab's slot. A tab whose opener is not in
/// `order` takes that opener's own opener, as Chrome's `FixOpeners` does
/// when a tab leaves the strip; a relation back to the tab itself is
/// dropped. Only tabs in `order` are keys.
pub fn live_openers<T: Eq + Hash + Clone>(opener: &HashMap<T, T>, order: &[T]) -> HashMap<T, T> {
    if opener.is_empty() || order.is_empty() {
        return HashMap::new();
    }
    let mut present: HashSet<&T> = HashSet::with_capacity(order.len());
    present.extend(order.iter());
    let mut result = HashMap::new();
    let mut seen: HashSet<&T> = HashSet::new();
    for tab in order {
        let Some(first) = opener.get(tab) else { continue };
        if present.contains(first) {
            if first != tab {
                result.insert(tab.clone(), first.clone());
            }
            continue;
        }
        seen.clear();
        seen.insert(tab);
        let mut parent = Some(first);
        while let Some(current) = parent
            && !present.contains(current)
            && seen.insert(current)
        {
            parent = opener.get(current);
        }
        if let Some(parent) = parent
            && present.contains(parent)
            && parent != tab
        {
            result.insert(tab.clone(), parent.clone());
        }
    }
    result
}

/// The workspace a window shows after `shown` left it: the next one below
/// in the sidebar's visual order, else the one above. `old` is the order
/// before (a window's members, in the order they joined it, or the sidebar
/// model's), `surviving` the workspaces the window still lists. `orders`,
/// the sidebar's row orders before the close, most preferred first (the
/// rows as drawn, then the model's rows), are tried in turn: the first that
/// lists `shown` and has a surviving neighbor among `old` picks it. So a
/// drawn row hands off to a drawn row (folder sorting and a filter apply; a
/// collapsed group's members only when no drawn row is left), and a list
/// row never to a workspace no row lists (a pinned tile) while a row is
/// left. `old` decides last.
pub fn workspace<T: Eq + Hash + Clone>(
    shown: Option<&T>,
    old: &[T],
    surviving: &[T],
    orders: &[Vec<T>],
) -> Option<T> {
    let Some(shown) = shown else { return surviving.first().cloned() };
    if surviving.contains(shown) {
        return Some(shown.clone());
    }
    let live: HashSet<&T> = surviving.iter().collect();
    let members: HashSet<&T> = old.iter().collect();
    let mut rows: Vec<&T> = Vec::new();
    for order in orders.iter().filter(|order| order.contains(shown)) {
        rows.clear();
        rows.extend(order.iter().filter(|id| *id == shown || members.contains(id)));
        if let Some(next) = neighbor_refs(shown, &rows, true, |id| live.contains(id)) {
            return Some(next.clone());
        }
    }
    neighbor(shown, old, true, |id| live.contains(id)).or_else(|| surviving.first()).cloned()
}
