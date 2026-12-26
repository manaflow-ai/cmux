//! Plan section construction for [`crate::store`].

use std::sync::Arc;

use crate::order::{Entry, MacOrder};
use crate::plan::{
    FxHashMap, Interner, PlanRow, PlanSection, RowKey, RowKind, SectionKey, SectionKind,
};
use crate::store::{MacInfo, MacState, ViewOptions};
use crate::value::RowValue;

fn make_section(interner: &mut Interner, kind: SectionKind, rows: Vec<PlanRow>) -> PlanSection {
    let key = SectionKey(interner.key(kind.section_key_str()));
    PlanSection { key, id: Arc::from(kind.id()), kind, rows }
}

fn make_title(interner: &mut Interner, section: SectionKind) -> PlanRow {
    let (k, id) = interner.intern(section.title_key_str());
    PlanRow { key: RowKey(k), id, kind: RowKind::Title { section }, depth: 0 }
}

/// Builds the plan sections without cloning any `MacOrder` or formatting per-row key strings.
pub(crate) fn build_sections<'a>(
    macs: &[MacInfo],
    view: &ViewOptions,
    interner: &mut Interner,
    order_for: impl Fn(&str) -> Option<(&'a MacOrder, Option<&'a Arc<str>>)>,
    values: &FxHashMap<RowKey, RowValue>,
) -> Vec<PlanSection> {
    // (mac rank, place) -> row, for Needs You; (pin place, mac rank) for Pinned.
    let mut needs: Vec<((usize, usize), PlanRow)> = Vec::new();
    let mut pinned: Vec<((usize, usize), PlanRow)> = Vec::new();
    let est_ws: usize = macs
        .iter()
        .filter(|info| {
            info.state != MacState::Offline
                && view.scope.as_ref().is_none_or(|scope| *scope == info.mac)
        })
        .filter_map(|info| order_for(&info.mac).map(|(o, _)| o.rows.len()))
        .sum();
    let mut workspaces: Vec<PlanRow> = Vec::with_capacity(est_ws);

    for (rank, info) in macs.iter().enumerate() {
        if info.state == MacState::Offline
            || view.scope.as_ref().is_some_and(|scope| *scope != info.mac)
        {
            continue;
        }
        let Some((order, cached_mac)) = order_for(&info.mac) else { continue };
        let mac: Arc<str> = match cached_mac {
            Some(arc) => arc.clone(),
            None => Arc::from(info.mac.as_str()),
        };
        let live = info.state == MacState::Live;

        for (place, id) in order.pinned.iter().enumerate() {
            let (raw_key, interned_id) = interner.intern_parts('w', mac.as_ref(), id);
            let key = RowKey(raw_key);
            let row = PlanRow {
                key,
                id: interned_id,
                kind: RowKind::Workspace { mac: mac.clone(), workspace: id.clone() },
                depth: 0,
            };
            if live && values.get(&key).is_some_and(|v| v.needs_you) {
                // After the Mac's machine rows, as the app's sidebar index puts a pinned row.
                needs.push(((rank, order.rows.len() + place), row));
            } else {
                pinned.push(((place, rank), row));
            }
        }

        // Entry index -> the header's index in `workspaces` (shown headers only).
        // Lazily allocated only when this Mac has at least one group header.
        let mut header_at: Vec<u32> = Vec::new();
        for (index, entry) in order.rows.iter().enumerate() {
            match entry {
                Entry::Group { item, name, depth, folded, hidden, .. } => {
                    if *hidden {
                        continue;
                    }
                    if header_at.is_empty() {
                        header_at.resize(order.rows.len(), u32::MAX);
                    }
                    if let Some(slot) = header_at.get_mut(index) {
                        *slot = u32::try_from(workspaces.len()).unwrap_or(u32::MAX);
                    }
                    let (raw_key, interned_id) = interner.intern_parts('g', mac.as_ref(), item);
                    workspaces.push(PlanRow {
                        key: RowKey(raw_key),
                        id: interned_id,
                        kind: RowKind::GroupHeader {
                            mac: mac.clone(),
                            group: item.clone(),
                            name: name.clone(),
                            folded: *folded,
                            members: 0,
                        },
                        depth: *depth,
                    });
                }
                Entry::Workspace { id, depth, hidden, group } => {
                    let (raw_key, interned_id) = interner.intern_parts('w', mac.as_ref(), id);
                    let key = RowKey(raw_key);
                    if live && values.get(&key).is_some_and(|v| v.needs_you) {
                        needs.push((
                            (rank, index),
                            PlanRow {
                                key,
                                id: interned_id,
                                kind: RowKind::Workspace {
                                    mac: mac.clone(),
                                    workspace: id.clone(),
                                },
                                depth: 0,
                            },
                        ));
                        continue;
                    }
                    if let Some(&g_idx) = group.as_ref()
                        && let Some(&ws_idx) = header_at.get(g_idx)
                        && ws_idx != u32::MAX
                        && let Some(RowKind::GroupHeader { members, .. }) =
                            workspaces.get_mut(ws_idx as usize).map(|r| &mut r.kind)
                    {
                        *members += 1;
                    }
                    if !hidden {
                        workspaces.push(PlanRow {
                            key,
                            id: interned_id,
                            kind: RowKind::Workspace { mac: mac.clone(), workspace: id.clone() },
                            depth: *depth,
                        });
                    }
                }
            }
        }
    }

    if !needs.is_sorted_by_key(|(place, _)| *place) {
        needs.sort_by_key(|(place, _)| *place);
    }
    if !pinned.is_sorted_by_key(|(place, _)| *place) {
        pinned.sort_by_key(|(place, _)| *place);
    }
    let mut sections = Vec::with_capacity(3);
    let has_needs = !needs.is_empty();
    let has_pinned = !pinned.is_empty();
    if has_needs {
        let mut rows = Vec::with_capacity(needs.len() + 1);
        rows.push(make_title(interner, SectionKind::NeedsYou));
        rows.extend(needs.into_iter().map(|(_, row)| row));
        sections.push(make_section(interner, SectionKind::NeedsYou, rows));
    }
    if has_pinned {
        let mut rows = Vec::with_capacity(pinned.len() + 1);
        rows.push(make_title(interner, SectionKind::Pinned));
        rows.extend(pinned.into_iter().map(|(_, row)| row));
        sections.push(make_section(interner, SectionKind::Pinned, rows));
    }
    if !workspaces.is_empty() {
        let rows = if has_needs || has_pinned || view.other_sections_shown {
            let mut rows = Vec::with_capacity(workspaces.len() + 1);
            rows.push(make_title(interner, SectionKind::Workspaces));
            rows.extend(workspaces);
            rows
        } else {
            workspaces
        };
        sections.push(make_section(interner, SectionKind::Workspaces, rows));
    }
    sections
}
