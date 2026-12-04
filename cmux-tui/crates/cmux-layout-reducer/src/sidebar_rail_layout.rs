//! The thin sidebar's ticks (`sidebar_rail_layout`; `sidebar.style` = rail,
//! plans/cmux-next/minimal-sidebar.md), moved out of Swift's `SidebarRailLayout`: one short tick
//! per mark, top to bottom in sidebar order, a larger gap between groups. When the marks do not
//! fit, every pitch shrinks in proportion (like a scrollbar's thumb), down to a 1 pt tick; the
//! rail never scrolls. The app keeps each mark's target and state and only draws.

use serde::{Deserialize, Serialize};

/// `SidebarRailLayout.Metrics`, in points: the shipped design (variant A, "Hairline ticks").
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Metrics {
    pub tick_height: f64,
    pub tick_width: f64,
    /// A selected tick spans the rail.
    pub selected_tick_width: f64,
    pub pitch: f64,
    pub group_gap: f64,
}

impl Default for Metrics {
    fn default() -> Self {
        Metrics {
            tick_height: 2.0,
            tick_width: 4.0,
            selected_tick_width: 6.0,
            pitch: 6.0,
            group_gap: 8.0,
        }
    }
}

/// The request: each group's marks as their selected flags, in sidebar order.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub groups: Vec<Vec<bool>>,
    /// The first tick's top.
    pub top: f64,
    /// The height the ticks may use from `top`.
    pub available: f64,
    #[serde(default)]
    pub metrics: Metrics,
}

/// One tick, for the mark at its place in the non-empty groups' order: its rect at x 0, flipped
/// (y grows down).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Tick {
    pub y: f64,
    pub width: f64,
    pub height: f64,
    /// The top of the tick's row.
    pub row_y: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Reply {
    pub ticks: Vec<Tick>,
    /// The share of the natural pitch the marks got (1 when they fit).
    pub scale: f64,
    /// The distance between two ticks of a group now.
    pub pitch: f64,
}

pub fn respond(r: &Request) -> Reply {
    let m = &r.metrics;
    let mut out = Reply { ticks: Vec::new(), scale: 1.0, pitch: 0.0 };
    let runs: Vec<&Vec<bool>> = r.groups.iter().filter(|g| !g.is_empty()).collect();
    let count: usize = runs.iter().map(|g| g.len()).sum();
    if count == 0 || r.available <= 0.0 {
        return out;
    }
    let natural = count as f64 * m.pitch + (runs.len() as f64 - 1.0) * m.group_gap;
    out.scale = 1f64.min(r.available / natural);
    out.pitch = m.pitch * out.scale;
    let gap = m.group_gap * out.scale;
    let height = 1f64.max(m.tick_height * out.scale);
    let mut y = r.top;
    for (index, run) in runs.iter().enumerate() {
        if index > 0 {
            y += gap;
        }
        for &selected in run.iter() {
            let width = if selected { m.selected_tick_width } else { m.tick_width };
            let top = (y + (out.pitch - height) / 2.0).floor();
            out.ticks.push(Tick { y: top, width, height, row_y: y });
            y += out.pitch;
        }
    }
    out
}

#[cfg(test)]
#[path = "sidebar_rail_layout_tests.rs"]
mod tests;
