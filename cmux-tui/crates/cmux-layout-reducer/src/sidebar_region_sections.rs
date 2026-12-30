//! Which layout sections the pinned bands draw, and the in-place reorder of a
//! band's items and sections, moved from the app's `SidebarRegionLayout.swift`
//! (`SidebarLayoutDocument.bands(room:)`, `appSections(in:room:)`,
//! `[LayoutSection].presenting(hidingItems:apps:)`) and
//! `SidebarRegionReorder.swift` (`move(_:at:display:sections:)`,
//! `frame(of:in:)`), with the same inputs and outputs.
//!
//! Pure: the app sends the sections (the layout document's wire shape,
//! [`Section`]) and, for a drag, the band's [`RegionLayout`] as the
//! `sidebar_region_layout` op answered it. The app asks over
//! `cmux_layout_reducer_json` op `sidebar_region_sections` ([`respond`]).

use crate::sidebar_drag_geometry::Rect;
use crate::sidebar_layout::{Content, Region, Section};
use crate::sidebar_region_layout::{RegionLayout, contains, union};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

/// An item ref kind that opens an app (`LayoutItemRef.appKind`): its value is the app's id.
pub const APP_KIND: &str = "app";

/// The regions in drawing order (`SidebarRegion.allCases`); a newer region draws in no band.
const REGIONS: [Region; 3] = [Region::Top, Region::Middle, Region::Bottom];

/// Whether `section` shows while `room` is shown (`LayoutSection.isVisible(inRoom:)`).
pub fn is_visible(section: &Section, room: Option<&str>) -> bool {
    section.room.as_deref().is_none_or(|own| Some(own) == room)
}

/// `region`'s sections shown in `room`, in document order (`sections(in:room:)`).
pub fn sections_in<'a>(
    sections: &'a [Section],
    region: &'a Region,
    room: Option<&'a str>,
) -> impl Iterator<Item = &'a Section> + 'a {
    sections.iter().filter(move |section| &section.region == region && is_visible(section, room))
}

/// The item sections drawn above and below the workspace list in `room`, in
/// region order (top, middle, bottom) split at the workspaces section; with
/// no workspaces section every one is above.
pub fn bands(sections: &[Section], room: Option<&str>) -> (Vec<Section>, Vec<Section>) {
    let ordered: Vec<Section> =
        REGIONS.iter().flat_map(|region| sections_in(sections, region, room)).cloned().collect();
    match ordered.iter().position(|section| section.content == Content::Workspaces) {
        None => (ordered, Vec::new()),
        Some(split) => {
            let mut above = ordered;
            let below = above.split_off(split.saturating_add(1));
            above.pop();
            (above, below)
        }
    }
}

/// App-contributed sections of one region in `room` (`appSections(in:room:)`).
pub fn app_sections(sections: &[Section], region: &Region, room: Option<&str>) -> Vec<Section> {
    sections_in(sections, region, room)
        .filter(|section| section.content == Content::App)
        .cloned()
        .collect()
}

/// What draws: no section of a suppressed app and no item of one, and no item
/// in `hidden`. Every other section keeps its place (`presenting(hidingItems:apps:)`).
pub fn presenting(sections: &[Section], hidden: &[String], apps: &[String]) -> Vec<Section> {
    if hidden.is_empty() && apps.is_empty() {
        return sections.to_vec();
    }
    let hidden: HashSet<&str> = hidden.iter().map(String::as_str).collect();
    let apps: HashSet<&str> = apps.iter().map(String::as_str).collect();
    sections
        .iter()
        .filter(|section| section.owning_app_id().is_none_or(|app| !apps.contains(app)))
        .map(|section| {
            let mut section = section.clone();
            section.items.retain(|item| {
                let app_hidden =
                    item.reference.kind == APP_KIND && apps.contains(item.reference.value.as_str());
                !hidden.contains(item.id.as_str()) && !app_hidden
            });
            section
        })
        .collect()
}

/// The union of a section's rows (header, items, app content), or none when it drew none (`frame(of:in:)`).
pub fn section_frame(section: &str, layout: &RegionLayout) -> Option<Rect> {
    layout
        .rows
        .iter()
        .filter(|row| row.kind.section() == section)
        .fold(None, |frame, row| Some(frame.map_or(row.frame, |frame| union(frame, &row.frame))))
}

/// What a region drag moves (`SidebarRegionDragSubject`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Subject {
    Item(String),
    Section(String),
}

/// `sections` with `subject` moved to the slot under `(x, y)` in `layout`
/// (the layout of `sections`), or none when nothing moves. The rule is "take
/// the place of what is under the pointer": over its own slot nothing changes.
pub fn move_subject(
    subject: &Subject,
    x: f64,
    y: f64,
    layout: &RegionLayout,
    sections: &[Section],
) -> Option<Vec<Section>> {
    match subject {
        Subject::Item(id) => move_item(id, x, y, layout, sections),
        Subject::Section(id) => {
            let (s, moving) = sections.iter().enumerate().find(|(_, section)| &section.id == id)?;
            let region = &moving.region;
            let t = sections.iter().enumerate().position(|(t, section)| {
                t != s
                    && &section.region == region
                    && section_frame(&section.id, layout).is_some_and(|f| contains(&f, x, y))
            })?;
            let mut out = sections.to_vec();
            let section = out.remove(s);
            out.insert(t, section);
            Some(out)
        }
    }
}

fn move_item(
    id: &str,
    x: f64,
    y: f64,
    layout: &RegionLayout,
    sections: &[Section],
) -> Option<Vec<Section>> {
    let (s, i) = crate::sidebar_layout::locate(id, sections)?;
    let dragged = sections.get(s)?.items.get(i)?.clone();
    // An items section takes it, unless it is another one that already shows the same reference.
    let accepts = |t: usize, candidate: &Section| {
        candidate.content == Content::Items
            && (t == s
                || !candidate.items.iter().any(|item| item.reference.same(&dragged.reference)))
    };
    let mut out = sections.to_vec();
    if let Some(row) = layout.row_at(x, y)
        && let Some(target) = row.kind.item()
    {
        let section = row.kind.section();
        if target == id {
            return None;
        }
        let (t, target_section) =
            sections.iter().enumerate().find(|(_, candidate)| candidate.id == section)?;
        if !accepts(t, target_section) {
            return None;
        }
        let ti = target_section.items.iter().position(|item| item.id == target)?;
        out.get_mut(s)?.items.remove(i);
        let items = &mut out.get_mut(t)?.items;
        let at = ti.min(items.len());
        items.insert(at, dragged);
        return Some(out);
    }
    // The empty part of another section: the item goes last there.
    let (t, target_section) = sections.iter().enumerate().find(|&(t, candidate)| {
        t != s && section_frame(&candidate.id, layout).is_some_and(|f| contains(&f, x, y))
    })?;
    if !accepts(t, target_section) {
        return None;
    }
    out.get_mut(s)?.items.remove(i);
    out.get_mut(t)?.items.push(dragged);
    Some(out)
}

/// Op `sidebar_region_sections`: `rule` names the question, the other fields are its arguments.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "rule", rename_all = "snake_case")]
pub enum Request {
    /// The bands above and below the list (`bands(room:)`).
    Bands {
        sections: Vec<Section>,
        #[serde(default)]
        room: Option<String>,
    },
    /// One region's app sections (`appSections(in:room:)`).
    AppSections {
        sections: Vec<Section>,
        region: Region,
        #[serde(default)]
        room: Option<String>,
    },
    /// The sections without hidden items and suppressed apps (`presenting(hidingItems:apps:)`).
    Presenting {
        sections: Vec<Section>,
        #[serde(default)]
        hidden: Vec<String>,
        #[serde(default)]
        apps: Vec<String>,
    },
    /// A drag's in-place reorder (`SidebarRegionReorder.move`).
    Move { subject: Subject, x: f64, y: f64, layout: RegionLayout, sections: Vec<Section> },
    /// The union of a section's rows (`SidebarRegionReorder.frame(of:in:)`).
    Frame { section: String, layout: RegionLayout },
}

/// Every reply's fields; each rule fills its own. `sections` is the answer of
/// `bands` (above), `app_sections`, `presenting` and `move` (none: nothing moves).
#[derive(Debug, Clone, PartialEq, Default, Serialize)]
pub struct Reply {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sections: Option<Vec<Section>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub below: Option<Vec<Section>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame: Option<Rect>,
}

pub fn respond(request: &Request) -> Reply {
    match request {
        Request::Bands { sections, room } => {
            let (above, below) = bands(sections, room.as_deref());
            Reply { sections: Some(above), below: Some(below), ..Reply::default() }
        }
        Request::AppSections { sections, region, room } => Reply {
            sections: Some(app_sections(sections, region, room.as_deref())),
            ..Reply::default()
        },
        Request::Presenting { sections, hidden, apps } => {
            Reply { sections: Some(presenting(sections, hidden, apps)), ..Reply::default() }
        }
        Request::Move { subject, x, y, layout, sections } => {
            Reply { sections: move_subject(subject, *x, *y, layout, sections), ..Reply::default() }
        }
        Request::Frame { section, layout } => {
            Reply { frame: section_frame(section, layout), ..Reply::default() }
        }
    }
}

#[cfg(test)]
#[path = "sidebar_region_sections_tests.rs"]
mod tests;
