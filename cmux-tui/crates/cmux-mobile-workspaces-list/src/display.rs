//! The Workspaces list's display sequence: every section title, group header
//! and workspace row, in the order the list shows them, for one
//! presentation. This one function decides the order. The Mac's daemon
//! calls it to cut the snapshot it sends the phone (design:
//! `cmux-next-ios/docs/workspaces-snapshot-pages.md`); the phone's store
//! builds its plan from it ([`crate::store`]). The phone never sorts the
//! list itself.
//!
//! - [`Presentation::NeedsYou`]: the rows that need you first (in their Macs'
//!   order, Mac after Mac), then Pinned, then each Mac's sidebar. A row in
//!   Needs You is listed there only.
//! - [`Presentation::Sidebar`]: Pinned, then each Mac's sidebar, every row in
//!   its sidebar place whether it needs you or not.
//!
//! Each Mac's own order is [`crate::order::mac_order`], the Mac's sidebar
//! engine. The Macs come in the order of `macs` (the phone's Mac list; one
//! Mac on the daemon).

use serde::{Deserialize, Serialize};

use crate::order::{Entry, MacOrder};
use crate::plan::SectionKind;

/// Separates the parts of an entry id (never in a Mac id or a daemon key).
pub const SEP: char = '\u{1f}';

/// Which list the phone shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Presentation {
    /// Needs You first, then Pinned, then the sidebar.
    NeedsYou,
    /// Pinned, then the sidebar, with no Needs You section.
    Sidebar,
}

/// One entry of the display sequence.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "k", rename_all = "snake_case")]
pub enum DisplayEntry {
    /// A section's title row, first in its section.
    Title { section: SectionKind },
    /// A group's header. `members` counts the workspaces listed under it,
    /// folded or not (not the ones in Needs You or Pinned).
    Group {
        mac: String,
        group: String,
        name: String,
        depth: u8,
        folded: bool,
        /// Under a folded group: not drawn, still in the sequence.
        hidden: bool,
        members: u32,
    },
    /// A workspace of Mac `mac`, `workspace` its daemon key.
    Workspace {
        mac: String,
        workspace: String,
        depth: u8,
        /// Under a folded group: not drawn, still in the sequence.
        hidden: bool,
    },
}

impl DisplayEntry {
    /// The entry's stable text id, the same id the list plan keys a row by:
    /// `t␟<section>`, `g␟<mac>␟<group>`, `w␟<mac>␟<workspace>`. A
    /// workspace keeps its id wherever it is listed.
    pub fn id(&self) -> String {
        match self {
            DisplayEntry::Title { section } => title_id(*section),
            DisplayEntry::Group { mac, group, .. } => group_id(mac, group),
            DisplayEntry::Workspace { mac, workspace, .. } => workspace_id(mac, workspace),
        }
    }

    /// Drawn: not under a folded group.
    pub fn shown(&self) -> bool {
        match self {
            DisplayEntry::Title { .. } => true,
            DisplayEntry::Group { hidden, .. } | DisplayEntry::Workspace { hidden, .. } => !hidden,
        }
    }
}

pub fn title_id(section: SectionKind) -> String {
    format!("t{SEP}{}", section.id())
}

pub fn group_id(mac: &str, group: &str) -> String {
    format!("g{SEP}{mac}{SEP}{group}")
}

pub fn workspace_id(mac: &str, workspace: &str) -> String {
    format!("w{SEP}{mac}{SEP}{workspace}")
}

/// One Mac the sequence lists, with its order already worked out.
#[derive(Debug, Clone, Copy)]
pub struct MacSlot<'a> {
    pub mac: &'a str,
    pub order: &'a MacOrder,
    /// The Mac's rows are live (not a cached list): only a live row can be
    /// put in Needs You, since a cached "needs you" may be false.
    pub live: bool,
}

/// What the sequence shows besides the Macs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SequenceOptions {
    pub presentation: Presentation,
    /// Something else is drawn under the list (an offline Mac's fold): the
    /// Workspaces section keeps its title even with nothing above it.
    pub other_sections_shown: bool,
}

/// The display sequence over `macs`, in their order. `needs_you(mac, id)`:
/// that workspace's agent is waiting for the person now.
pub fn display_sequence(
    macs: &[MacSlot<'_>],
    options: SequenceOptions,
    needs_you: &mut dyn FnMut(&str, &str) -> bool,
) -> Vec<DisplayEntry> {
    let pulls_needs = options.presentation == Presentation::NeedsYou;
    // (mac rank, place) -> row, for Needs You; (pin place, mac rank) for Pinned.
    let mut needs: Vec<((usize, usize), DisplayEntry)> = Vec::new();
    let mut pinned: Vec<((usize, usize), DisplayEntry)> = Vec::new();
    let mut workspaces: Vec<DisplayEntry> = Vec::new();
    for (rank, slot) in macs.iter().enumerate() {
        let mac = slot.mac;
        let order = slot.order;
        let mut in_needs = |id: &str| pulls_needs && slot.live && needs_you(mac, id);
        let row = |id: &str, depth: u8, hidden: bool| DisplayEntry::Workspace {
            mac: mac.to_owned(),
            workspace: id.to_owned(),
            depth,
            hidden,
        };
        for (place, id) in order.pinned.iter().enumerate() {
            if in_needs(id) {
                // After the Mac's machine rows, where the Mac's sidebar index puts a pinned row.
                needs.push(((rank, order.rows.len() + place), row(id, 0, false)));
            } else {
                pinned.push(((place, rank), row(id, 0, false)));
            }
        }
        // Entry index -> the header's index in `workspaces`.
        let mut header_at: Vec<Option<usize>> = vec![None; order.rows.len()];
        let mut counts: Vec<u32> = vec![0; order.rows.len()];
        for (index, entry) in order.rows.iter().enumerate() {
            match entry {
                Entry::Group { item, name, depth, folded, hidden, .. } => {
                    header_at[index] = Some(workspaces.len());
                    workspaces.push(DisplayEntry::Group {
                        mac: mac.to_owned(),
                        group: item.to_string(),
                        name: name.to_string(),
                        depth: *depth,
                        folded: *folded,
                        hidden: *hidden,
                        members: 0,
                    });
                }
                Entry::Workspace { id, depth, hidden, group } => {
                    if in_needs(id) {
                        needs.push(((rank, index), row(id, 0, false)));
                        continue;
                    }
                    if let Some(group) = group
                        && let Some(count) = counts.get_mut(*group)
                    {
                        *count += 1;
                    }
                    workspaces.push(row(id, *depth, *hidden));
                }
            }
        }
        for (entry, count) in counts.into_iter().enumerate() {
            if count == 0 {
                continue;
            }
            if let Some(Some(at)) = header_at.get(entry)
                && let Some(DisplayEntry::Group { members, .. }) = workspaces.get_mut(*at)
            {
                *members = count;
            }
        }
    }
    // The places are distinct per Mac and the Macs come in rank order, so
    // these are the merge of each Mac's own order; no row is ordered by its value.
    needs.sort_by_key(|(place, _)| *place);
    pinned.sort_by_key(|(place, _)| *place);
    let has_needs = !needs.is_empty();
    let has_pinned = !pinned.is_empty();
    let mut out = Vec::with_capacity(needs.len() + pinned.len() + workspaces.len() + 3);
    if has_needs {
        out.push(DisplayEntry::Title { section: SectionKind::NeedsYou });
        out.extend(needs.into_iter().map(|(_, row)| row));
    }
    if has_pinned {
        out.push(DisplayEntry::Title { section: SectionKind::Pinned });
        out.extend(pinned.into_iter().map(|(_, row)| row));
    }
    if !workspaces.is_empty() {
        if has_needs || has_pinned || options.other_sections_shown {
            out.push(DisplayEntry::Title { section: SectionKind::Workspaces });
        }
        out.extend(workspaces);
    }
    out
}
