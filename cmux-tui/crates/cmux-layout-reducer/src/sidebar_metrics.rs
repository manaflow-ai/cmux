//! Sidebar geometry (`sidebar_metrics`): the grid lines of a row (`SidebarColumns`), the thin
//! sidebar's tick layout (`SidebarRailLayout`, `SidebarRailMark`) and a workspace row's height
//! (`SidebarLayoutMetrics.height(for:)`, `statusHeight`), moved out of Swift
//! (`Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Logic/`) so the app only draws.
//!
//! Every number matches the Swift one for one: the same `LayoutGrid` tokens, the same rounding
//! (`.rounded(.down)` is `floor`, `.rounded(.up)` is `ceil`), the same first-wins ties.
//!
//! The other files of this surface, `SidebarTunables` and `SidebarRowTuning`, are Debug Settings
//! registries (keys, titles, ranges, closures over AppKit design tokens) with no rule of their own
//! to move.

use serde::{Deserialize, Serialize};

/// `LayoutGrid`'s tokens this module reads (`CmuxNextDesignTokens/LayoutGrid.swift`).
pub mod grid {
    pub const BASE: f64 = 4.0;
    pub const ICON_BOX: f64 = 16.0;
    pub const ICON_BOX_COMFORTABLE: f64 = 20.0;
    pub const GAP: f64 = 8.0;
    pub const SIDEBAR_HIGHLIGHT_INSET: f64 = 8.0;
    pub const SIDEBAR_LEAD: f64 = 16.0;
    pub const SIDEBAR_DEPTH_INDENT: f64 = 16.0;
    pub const SIDEBAR_TRAIL_CENTER: f64 = 24.0;
    pub const SIDEBAR_SECOND_MARK_PITCH: f64 = 20.0;
}

/// `CGRect`, flipped (y grows down) as the sidebar draws.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Rect {
        Rect { x, y, width, height }
    }
    pub fn mid_y(&self) -> f64 {
        self.y + self.height / 2.0
    }
    pub fn max_x(&self) -> f64 {
        self.x + self.width
    }
    pub fn max_y(&self) -> f64 {
        self.y + self.height
    }
}

// MARK: - Columns

fn d_leading_inset() -> f64 {
    grid::SIDEBAR_HIGHLIGHT_INSET
}
fn d_trailing_center_inset() -> f64 {
    grid::SIDEBAR_TRAIL_CENTER - grid::SIDEBAR_HIGHLIGHT_INSET
}
fn d_gap() -> f64 {
    grid::GAP
}
fn d_trailing_pitch() -> f64 {
    grid::SIDEBAR_SECOND_MARK_PITCH
}

/// `SidebarColumns`: a row's grid lines in its highlight's coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Columns {
    pub row_width: f64,
    pub comfortable: bool,
    #[serde(default)]
    pub depth: i64,
    #[serde(default)]
    pub leading_offset: f64,
    #[serde(default = "d_leading_inset")]
    pub leading_inset: f64,
    /// The first trailing center's distance in from the row's end.
    #[serde(default = "d_trailing_center_inset")]
    pub trailing_center_inset: f64,
    /// The least icon column width.
    #[serde(default)]
    pub min_icon_box: f64,
    /// The least distance from the row's end to the first trailing center (#27954).
    #[serde(default)]
    pub min_trailing_center_inset: f64,
    /// `sidebarRows.iconColumn`, over the rule.
    #[serde(default)]
    pub icon_box_override: Option<f64>,
    /// `sidebarRows.glyphGap`.
    #[serde(default = "d_gap")]
    pub gap: f64,
    /// The control side plus its gap.
    #[serde(default = "d_trailing_pitch")]
    pub trailing_pitch: f64,
}

impl Columns {
    /// `SidebarColumns(rowWidth:comfortable:)` with every other field at its default.
    pub fn new(row_width: f64, comfortable: bool) -> Columns {
        Columns {
            row_width,
            comfortable,
            depth: 0,
            leading_offset: 0.0,
            leading_inset: d_leading_inset(),
            trailing_center_inset: d_trailing_center_inset(),
            min_icon_box: 0.0,
            min_trailing_center_inset: 0.0,
            icon_box_override: None,
            gap: d_gap(),
            trailing_pitch: d_trailing_pitch(),
        }
    }

    /// `SidebarColumns.iconBox(comfortable:minIconBox:override:)`.
    pub fn icon_box_for(comfortable: bool, min_icon_box: f64, over: Option<f64>) -> f64 {
        over.unwrap_or_else(|| {
            let base = if comfortable { grid::ICON_BOX_COMFORTABLE } else { grid::ICON_BOX };
            base.max(min_icon_box)
        })
    }

    pub fn icon_box(&self) -> f64 {
        Self::icon_box_for(self.comfortable, self.min_icon_box, self.icon_box_override)
    }

    pub fn lead(&self) -> f64 {
        grid::SIDEBAR_LEAD - self.leading_inset
            + self.depth.max(0) as f64 * grid::SIDEBAR_DEPTH_INDENT
            + self.leading_offset
    }

    pub fn text(&self) -> f64 {
        self.lead() + self.icon_box() + self.gap
    }

    /// Only a visible leading icon or pin reserves the icon column.
    pub fn text_with(&self, has_leading_mark: bool) -> f64 {
        if has_leading_mark { self.text() } else { self.lead() }
    }

    pub fn trailing_edge(&self) -> f64 {
        self.trailing_center(0) + grid::ICON_BOX / 2.0
    }

    pub fn icon_frame(&self, height: f64) -> Rect {
        let b = self.icon_box();
        Rect::new(self.lead(), height / 2.0 - b / 2.0, b, b)
    }

    pub fn disclosure_frame(&self, height: f64) -> Rect {
        Rect::new(
            self.lead() - grid::ICON_BOX,
            height / 2.0 - grid::ICON_BOX / 2.0,
            grid::ICON_BOX,
            grid::ICON_BOX,
        )
    }

    pub fn trailing_center(&self, index: i64) -> f64 {
        self.row_width
            - self.trailing_center_inset.max(self.min_trailing_center_inset)
            - index as f64 * self.trailing_pitch
    }

    pub fn trailing_frame(&self, index: i64, center_y: f64, side: f64) -> Rect {
        Rect::new(self.trailing_center(index) - side / 2.0, center_y - side / 2.0, side, side)
    }

    pub fn text_end(&self, trailing_marks: i64) -> f64 {
        if trailing_marks <= 0 {
            return self.trailing_edge();
        }
        self.trailing_center(trailing_marks - 1) - grid::ICON_BOX / 2.0 - grid::BASE
    }

    /// The next mark's slot from a right-to-left cursor.
    pub fn trailing_frame_before(&self, edge: f64, center_y: f64, width: f64, height: f64) -> Rect {
        let index = self.pitches(self.trailing_edge() - edge).max(0);
        let center = self.trailing_center(index);
        let x = if width > self.trailing_pitch {
            center + grid::ICON_BOX / 2.0 - width
        } else {
            center - width / 2.0
        };
        Rect::new(x, center_y - height / 2.0, width, height)
    }

    /// Reserve whole pitches for a wide badge.
    pub fn trailing_edge_before(&self, frame: &Rect) -> f64 {
        let gap = if frame.width <= self.trailing_pitch {
            grid::BASE.min((self.trailing_pitch - frame.width) / 2.0)
        } else {
            grid::BASE
        };
        let limit = frame.x - gap;
        let slots = self.pitches(self.trailing_edge() - limit).max(1);
        self.trailing_edge() - slots as f64 * self.trailing_pitch
    }

    /// Whole pitches that cover `distance`, rounding up; a thousandth of a pitch counts as none.
    fn pitches(&self, distance: f64) -> i64 {
        (distance / self.trailing_pitch - 0.001).ceil() as i64
    }

    pub fn text_origin_y(center_y: f64, baseline: f64, cap_height: f64) -> f64 {
        center_y - baseline + cap_height / 2.0
    }
}

// MARK: - Rail

/// `SidebarRailMark.State`: most urgent wins.
#[derive(
    Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum RailState {
    #[default]
    Idle,
    Working,
    Unread,
}

impl RailState {
    /// `SidebarRailMark(workspace:isSelected:)`: unread first, then a working agent or activity.
    pub fn of_workspace(unread: bool, agent_working: bool, busy: bool) -> RailState {
        if unread {
            RailState::Unread
        } else if agent_working || busy {
            RailState::Working
        } else {
            RailState::Idle
        }
    }
}

/// `SidebarRailMark`, its target as the workspace or group id.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RailMark {
    pub target: String,
    #[serde(default)]
    pub is_selected: bool,
    #[serde(default)]
    pub state: RailState,
}

fn d_rail_width() -> f64 {
    6.0
}
fn d_tick_height() -> f64 {
    2.0
}
fn d_tick_width() -> f64 {
    4.0
}
fn d_selected_tick_width() -> f64 {
    6.0
}
fn d_pitch() -> f64 {
    6.0
}
fn d_group_gap() -> f64 {
    8.0
}

/// `SidebarRailLayout.Metrics`: the shipped design (variant A, "Hairline ticks").
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RailMetrics {
    #[serde(default = "d_rail_width")]
    pub rail_width: f64,
    #[serde(default = "d_tick_height")]
    pub tick_height: f64,
    #[serde(default = "d_tick_width")]
    pub tick_width: f64,
    #[serde(default = "d_selected_tick_width")]
    pub selected_tick_width: f64,
    #[serde(default = "d_pitch")]
    pub pitch: f64,
    #[serde(default = "d_group_gap")]
    pub group_gap: f64,
}

impl Default for RailMetrics {
    fn default() -> Self {
        RailMetrics {
            rail_width: d_rail_width(),
            tick_height: d_tick_height(),
            tick_width: d_tick_width(),
            selected_tick_width: d_selected_tick_width(),
            pitch: d_pitch(),
            group_gap: d_group_gap(),
        }
    }
}

/// `SidebarRailLayout.Tick`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Tick {
    pub mark: RailMark,
    pub rect: Rect,
    /// The top of the tick's row.
    pub row_y: f64,
}

/// `SidebarRailLayout`: one tick per mark, a larger gap between groups, every pitch shrinking in
/// proportion when the marks do not fit; the rail never scrolls.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RailLayout {
    pub ticks: Vec<Tick>,
    pub scale: f64,
    pub pitch: f64,
}

impl RailLayout {
    pub fn new(groups: &[Vec<RailMark>], top: f64, available: f64, m: &RailMetrics) -> RailLayout {
        let mut out = RailLayout { ticks: Vec::new(), scale: 1.0, pitch: 0.0 };
        let runs: Vec<&Vec<RailMark>> = groups.iter().filter(|g| !g.is_empty()).collect();
        let count: usize = runs.iter().map(|r| r.len()).sum();
        if count == 0 || available <= 0.0 {
            return out;
        }
        let natural = count as f64 * m.pitch + (runs.len() as f64 - 1.0) * m.group_gap;
        out.scale = 1f64.min(available / natural);
        out.pitch = m.pitch * out.scale;
        let gap = m.group_gap * out.scale;
        let height = 1f64.max(m.tick_height * out.scale);
        let mut y = top;
        for (index, run) in runs.iter().enumerate() {
            if index > 0 {
                y += gap;
            }
            for mark in run.iter() {
                let width = if mark.is_selected { m.selected_tick_width } else { m.tick_width };
                out.ticks.push(Tick {
                    mark: mark.clone(),
                    rect: Rect::new(0.0, (y + (out.pitch - height) / 2.0).floor(), width, height),
                    row_y: y,
                });
                y += out.pitch;
            }
        }
        out
    }

    /// The row a tick stands for: the rail's full width, one pitch tall.
    pub fn row(&self, tick: &Tick, rail_width: f64) -> Rect {
        Rect::new(0.0, tick.row_y, rail_width, self.pitch)
    }

    /// The index of the tick nearest `y`, within half a pitch (at least 3 pt).
    pub fn tick_near(&self, y: f64) -> Option<usize> {
        let mut nearest: Option<usize> = None;
        for (i, t) in self.ticks.iter().enumerate() {
            match nearest {
                Some(n) if (self.ticks[n].rect.mid_y() - y).abs() <= (t.rect.mid_y() - y).abs() => {
                }
                _ => nearest = Some(i),
            }
        }
        let n = nearest?;
        let spread = match (self.ticks.first(), self.ticks.get(1)) {
            (Some(a), Some(b)) => (b.rect.mid_y() - a.rect.mid_y()).abs(),
            _ => 6.0,
        };
        let reach = 3f64.max(spread / 2.0 + 1.0);
        ((self.ticks[n].rect.mid_y() - y).abs() <= reach).then_some(n)
    }
}

// MARK: - Row height

fn d_status_line_height() -> f64 {
    14.0
}
fn d_progress_bar_height() -> f64 {
    8.0
}
fn d_status_bottom_padding() -> f64 {
    4.0
}

/// The parts of `SidebarLayoutMetrics` a row's height reads.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RowMetrics {
    pub row_height: f64,
    pub row_height_with_subtitle: f64,
    #[serde(default)]
    pub two_line_rows: bool,
    #[serde(default = "d_status_line_height")]
    pub status_line_height: f64,
    #[serde(default = "d_progress_bar_height")]
    pub progress_bar_height: f64,
    #[serde(default = "d_status_bottom_padding")]
    pub status_bottom_padding: f64,
}

/// What of a `WorkspaceRowContent` sizes its row.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RowLines {
    #[serde(default)]
    pub detail: bool,
    #[serde(default)]
    pub meta: bool,
    /// The status block's line count; `None` without one.
    #[serde(default)]
    pub status_lines: Option<u32>,
    #[serde(default)]
    pub progress: bool,
}

impl RowMetrics {
    pub fn row_step(&self) -> f64 {
        if self.two_line_rows { self.row_height_with_subtitle } else { self.row_height }
    }

    /// `statusHeight(_:)`: its text lines, the bar's slot with progress, a bottom padding; 0 without one.
    pub fn status_height(&self, c: &RowLines) -> f64 {
        let Some(lines) = c.status_lines else { return 0.0 };
        lines as f64 * self.status_line_height
            + if c.progress { self.progress_bar_height } else { 0.0 }
            + self.status_bottom_padding
    }

    /// `height(for:)`: one line, two or three, never shorter than `rowStep`, plus the status block.
    pub fn height(&self, c: &RowLines) -> f64 {
        let lines = u32::from(c.detail) + u32::from(c.meta);
        self.row_step()
            .max(self.row_height + lines as f64 * (self.row_height_with_subtitle - self.row_height))
            + self.status_height(c)
    }
}

// MARK: - Wire

/// One question about a row's columns.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "query", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum ColumnsQuery {
    /// Every line that takes no argument, plus the frames at `height`.
    Lines {
        height: f64,
        #[serde(default)]
        has_leading_mark: bool,
    },
    TrailingCenter {
        index: i64,
    },
    TrailingFrame {
        index: i64,
        center_y: f64,
        side: f64,
    },
    TextEnd {
        trailing_marks: i64,
    },
    TrailingFrameBefore {
        edge: f64,
        center_y: f64,
        width: f64,
        height: f64,
    },
    TrailingEdgeBefore {
        frame: Rect,
    },
}

/// A request of the `sidebar_metrics` op.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "rule", rename_all = "snake_case")]
pub enum Request {
    Columns {
        columns: Columns,
        #[serde(flatten)]
        query: ColumnsQuery,
    },
    Rail {
        groups: Vec<Vec<RailMark>>,
        top: f64,
        available: f64,
        #[serde(default)]
        metrics: RailMetrics,
        /// Find the tick nearest each of these y values.
        #[serde(default)]
        near: Vec<f64>,
    },
    RowHeight {
        metrics: RowMetrics,
        rows: Vec<RowLines>,
    },
}

/// `Columns`'s argument-free lines.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ColumnLines {
    pub icon_box: f64,
    pub lead: f64,
    pub text: f64,
    pub trailing_edge: f64,
    pub icon_frame: Rect,
    pub disclosure_frame: Rect,
}

/// A reply of the `sidebar_metrics` op.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Reply {
    Lines(ColumnLines),
    Value {
        value: f64,
    },
    Frame {
        frame: Rect,
    },
    Rail {
        #[serde(flatten)]
        layout: RailLayout,
        rows: Vec<Rect>,
        near: Vec<Option<usize>>,
    },
    #[serde(rename_all = "camelCase")]
    Heights {
        heights: Vec<f64>,
        status_heights: Vec<f64>,
    },
}

pub fn respond(request: &Request) -> Reply {
    match request {
        Request::Columns { columns: c, query } => match query {
            ColumnsQuery::Lines { height, has_leading_mark } => Reply::Lines(ColumnLines {
                icon_box: c.icon_box(),
                lead: c.lead(),
                text: c.text_with(*has_leading_mark),
                trailing_edge: c.trailing_edge(),
                icon_frame: c.icon_frame(*height),
                disclosure_frame: c.disclosure_frame(*height),
            }),
            ColumnsQuery::TrailingCenter { index } => {
                Reply::Value { value: c.trailing_center(*index) }
            }
            ColumnsQuery::TrailingFrame { index, center_y, side } => {
                Reply::Frame { frame: c.trailing_frame(*index, *center_y, *side) }
            }
            ColumnsQuery::TextEnd { trailing_marks } => {
                Reply::Value { value: c.text_end(*trailing_marks) }
            }
            ColumnsQuery::TrailingFrameBefore { edge, center_y, width, height } => {
                Reply::Frame { frame: c.trailing_frame_before(*edge, *center_y, *width, *height) }
            }
            ColumnsQuery::TrailingEdgeBefore { frame } => {
                Reply::Value { value: c.trailing_edge_before(frame) }
            }
        },
        Request::Rail { groups, top, available, metrics, near } => {
            let layout = RailLayout::new(groups, *top, *available, metrics);
            let rows = layout.ticks.iter().map(|t| layout.row(t, metrics.rail_width)).collect();
            let near = near.iter().map(|y| layout.tick_near(*y)).collect();
            Reply::Rail { layout, rows, near }
        }
        Request::RowHeight { metrics, rows } => Reply::Heights {
            heights: rows.iter().map(|r| metrics.height(r)).collect(),
            status_heights: rows.iter().map(|r| metrics.status_height(r)).collect(),
        },
    }
}

#[cfg(test)]
#[path = "sidebar_metrics_tests.rs"]
mod tests;
