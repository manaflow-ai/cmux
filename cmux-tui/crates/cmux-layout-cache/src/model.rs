//! The cache's model: what a window looked like the last time it was laid out, in the units the app
//! drew it in (points, top-left origin inside a window, AppKit global points for window frames).
//! Every struct is `#[serde(default)]` and ignores unknown fields, so a newer app's extra field
//! reads in an older one and a missing one reads as its default; only `version` gates the format.
use serde::{Deserialize, Serialize};

/// The format version. A file with any other version is ignored, never migrated: a layout cache
/// is cheap to rebuild and a wrong one shifts the very thing it exists to keep still.
pub const FORMAT_VERSION: u32 = 1;
/// Rows kept per sidebar and per chat pane. The launch needs only the rows on screen and a little
/// past them; the cap keeps the file small and its read inside the launch's budget.
pub const MAX_ROWS: usize = 256;
/// Windows kept; more than any real session has open.
pub const MAX_WINDOWS: usize = 64;
/// Tabs kept per window's tab strip.
pub const MAX_TABS: usize = 256;
/// Split tree depth kept; a deeper tree is malformed.
pub const MAX_DEPTH: usize = 32;

/// A rectangle: origin `x`, `y`, size `width`, `height`.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self { x, y, width, height }
    }
    pub fn max_x(&self) -> f64 {
        self.x + self.width
    }
    pub fn max_y(&self) -> f64 {
        self.y + self.height
    }
    pub fn area(&self) -> f64 {
        self.width.max(0.0) * self.height.max(0.0)
    }
    pub fn is_finite(&self) -> bool {
        self.x.is_finite()
            && self.y.is_finite()
            && self.width.is_finite()
            && self.height.is_finite()
    }
    /// The smallest rectangle holding both.
    pub fn union(&self, o: &Rect) -> Rect {
        let (x, y) = (self.x.min(o.x), self.y.min(o.y));
        Rect::new(x, y, self.max_x().max(o.max_x()) - x, self.max_y().max(o.max_y()) - y)
    }
    pub fn intersection_area(&self, o: &Rect) -> f64 {
        let w = self.max_x().min(o.max_x()) - self.x.max(o.x);
        let h = self.max_y().min(o.max_y()) - self.y.max(o.y);
        if w > 0.0 && h > 0.0 { w * h } else { 0.0 }
    }
    /// Equal within `EPSILON` on every edge: the same place once float rounding is set aside.
    pub fn same_place(&self, o: &Rect) -> bool {
        (self.x - o.x).abs() < EPSILON
            && (self.y - o.y).abs() < EPSILON
            && (self.width - o.width).abs() < EPSILON
            && (self.height - o.height).abs() < EPSILON
    }
}

/// Points below which two edges are the same edge (far under a device pixel).
pub const EPSILON: f64 = 1e-6;

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Display {
    /// CGDirectDisplayID.
    pub id: u32,
    pub frame: Rect,
    pub backing_scale: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Appearance {
    #[default]
    Light,
    Dark,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Theme {
    pub background_rgba: [u8; 4],
    pub bar_rgba: [u8; 4],
    #[serde(skip_serializing_if = "Option::is_none")]
    pub accent_rgba: Option<[u8; 4]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub font_family: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub font_size: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct RowHeight {
    pub id: String,
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Sidebar {
    pub width: f64,
    pub collapsed: bool,
    pub scroll_y: f64,
    /// Measured row heights, top first, capped at `MAX_ROWS`: the rows draw at their measured
    /// height on the first frame instead of an estimate that settles.
    pub row_heights: Vec<RowHeight>,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct TabSlot {
    pub id: String,
    pub x: f64,
    pub width: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum Axis {
    /// Children side by side, left to right (the split divides `x`).
    #[default]
    #[serde(rename = "h")]
    Horizontal,
    /// Children stacked, top to bottom (the split divides `y`).
    #[serde(rename = "v")]
    Vertical,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PaneKind {
    Terminal,
    Chat,
    Browser,
    Home,
    /// Also any kind a newer app names: read, kept, drawn as a plain pane.
    #[default]
    #[serde(other)]
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Scroll {
    pub offset_y: f64,
    pub content_height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct TerminalGrid {
    pub cols: u32,
    pub rows: u32,
    pub cell_w: f64,
    pub cell_h: f64,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct ChatRowHeight {
    pub id: String,
    pub h: f64,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct ChatAnchor {
    /// The row the view was anchored to and its offset from the viewport top: the transcript
    /// reopens on the same line, not at a recomputed bottom.
    pub anchor_row_id: String,
    pub anchor_offset: f64,
    /// Capped at `MAX_ROWS`.
    pub row_heights: Vec<ChatRowHeight>,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct LastContent {
    pub image_key: String,
    pub pixel_w: u32,
    pub pixel_h: u32,
    /// When the picture was taken; 0 means the cache's `written_at_ms`.
    #[serde(skip_serializing_if = "is_zero")]
    pub captured_at_ms: u64,
}

fn is_zero(v: &u64) -> bool {
    *v == 0
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Leaf {
    pub pane_id: String,
    pub kind: PaneKind,
    /// Content points, top-left origin, in the window's content view.
    pub frame: Rect,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scroll: Option<Scroll>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal: Option<TerminalGrid>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub chat: Option<ChatAnchor>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_content: Option<LastContent>,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Split {
    pub axis: Axis,
    /// One per child, summing to 1.
    pub fractions: Vec<f64>,
    pub children: Vec<PaneNode>,
}

/// A window's split tree.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum PaneNode {
    Split(Split),
    Leaf(Leaf),
}

impl Default for PaneNode {
    fn default() -> Self {
        PaneNode::Leaf(Leaf::default())
    }
}

impl PaneNode {
    /// Every leaf, in tree order.
    pub fn leaves(&self) -> Vec<&Leaf> {
        let mut out = Vec::new();
        fn walk<'a>(n: &'a PaneNode, out: &mut Vec<&'a Leaf>) {
            match n {
                PaneNode::Leaf(l) => out.push(l),
                PaneNode::Split(s) => s.children.iter().for_each(|c| walk(c, out)),
            }
        }
        walk(self, &mut out);
        out
    }
    pub fn leaves_mut(&mut self) -> Vec<&mut Leaf> {
        let mut out = Vec::new();
        fn walk<'a>(n: &'a mut PaneNode, out: &mut Vec<&'a mut Leaf>) {
            match n {
                PaneNode::Leaf(l) => out.push(l),
                PaneNode::Split(s) => s.children.iter_mut().for_each(|c| walk(c, out)),
            }
        }
        walk(self, &mut out);
        out
    }
    /// Visits every leaf in tree order without allocating a `Vec`.
    pub(crate) fn visit_leaves<'a>(&'a self, f: &mut impl FnMut(&'a Leaf)) {
        match self {
            PaneNode::Leaf(l) => f(l),
            PaneNode::Split(s) => {
                for c in &s.children {
                    c.visit_leaves(f);
                }
            }
        }
    }

    /// Returns true if any leaf satisfies `pred`, short-circuiting without allocating.
    pub(crate) fn any_leaf(&self, pred: &mut impl FnMut(&Leaf) -> bool) -> bool {
        match self {
            PaneNode::Leaf(l) => pred(l),
            PaneNode::Split(s) => s.children.iter().any(|c| c.any_leaf(pred)),
        }
    }

    /// The bounding box of every leaf's frame: the space the node occupies.
    pub fn bounds(&self) -> Option<Rect> {
        let mut acc: Option<Rect> = None;
        self.visit_leaves(&mut |l| {
            acc = Some(match acc {
                Some(r) => r.union(&l.frame),
                None => l.frame,
            });
        });
        acc
    }

    /// A tree the reconciler can trust: splits have as many finite positive fractions as
    /// children, at least one child, no deeper than `MAX_DEPTH`, frames finite, ids unique.
    pub fn is_well_formed(&self) -> bool {
        struct Seen<'a> {
            small: [&'a str; 8],
            small_len: usize,
            large: Option<std::collections::HashSet<&'a str>>,
        }
        impl<'a> Seen<'a> {
            fn insert(&mut self, id: &'a str) -> bool {
                if let Some(set) = &mut self.large {
                    return set.insert(id);
                }
                if self.small.get(..self.small_len).is_some_and(|s| s.contains(&id)) {
                    return false;
                }
                if let Some(slot) = self.small.get_mut(self.small_len) {
                    *slot = id;
                    self.small_len += 1;
                    true
                } else {
                    let mut set = std::collections::HashSet::with_capacity(16);
                    for s in self.small {
                        set.insert(s);
                    }
                    let ok = set.insert(id);
                    self.large = Some(set);
                    ok
                }
            }
        }
        fn ok<'a>(n: &'a PaneNode, depth: usize, seen: &mut Seen<'a>) -> bool {
            if depth > MAX_DEPTH {
                return false;
            }
            match n {
                PaneNode::Leaf(l) => l.frame.is_finite() && seen.insert(l.pane_id.as_str()),
                PaneNode::Split(s) => {
                    !s.children.is_empty()
                        && s.fractions.len() == s.children.len()
                        && s.fractions.iter().all(|f| f.is_finite() && *f > 0.0)
                        && s.children.iter().all(|c| ok(c, depth + 1, seen))
                }
            }
        }
        let mut seen = Seen { small: [""; 8], small_len: 0, large: None };
        ok(self, 0, &mut seen)
    }
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct WindowLayout {
    pub id: String,
    /// AppKit global points.
    pub frame: Rect,
    pub display_id: u32,
    pub backing_scale: f64,
    pub fullscreen: bool,
    /// Window opacity, 0 to 1.
    pub alpha: f64,
    pub appearance: Appearance,
    pub theme: Theme,
    pub sidebar: Sidebar,
    pub workspace_id: String,
    pub tab_id: String,
    pub tab_strip: Vec<TabSlot>,
    pub panes: PaneNode,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct LayoutCache {
    pub version: u32,
    /// The build that drew `last_content` pictures; geometry outlives it, pictures do not.
    pub build_key: String,
    pub written_at_ms: u64,
    pub displays: Vec<Display>,
    pub windows: Vec<WindowLayout>,
}

impl Default for LayoutCache {
    fn default() -> Self {
        Self {
            version: FORMAT_VERSION,
            build_key: String::new(),
            written_at_ms: 0,
            displays: Vec::new(),
            windows: Vec::new(),
        }
    }
}

/// Zero-clone serialization view of `LayoutCache` with caps applied (and optional `written_at_ms`
/// zeroing) that produces byte-for-byte identical JSON to `cache.clone().capped()`.
#[derive(Serialize)]
pub(crate) struct CappedCacheRef<'a> {
    version: u32,
    build_key: &'a str,
    written_at_ms: u64,
    displays: &'a [Display],
    windows: CappedWindows<'a>,
}

struct CappedWindows<'a>(&'a [WindowLayout]);

impl Serialize for CappedWindows<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_seq(
            self.0
                .iter()
                .filter(|w| w.frame.is_finite() && w.panes.is_well_formed())
                .take(MAX_WINDOWS)
                .map(CappedWindowRef::new),
        )
    }
}

#[derive(Serialize)]
struct CappedWindowRef<'a> {
    id: &'a str,
    frame: Rect,
    display_id: u32,
    backing_scale: f64,
    fullscreen: bool,
    alpha: f64,
    appearance: Appearance,
    theme: &'a Theme,
    sidebar: CappedSidebarRef<'a>,
    workspace_id: &'a str,
    tab_id: &'a str,
    tab_strip: &'a [TabSlot],
    panes: CappedPaneNodeRef<'a>,
}

impl<'a> CappedWindowRef<'a> {
    fn new(w: &'a WindowLayout) -> Self {
        let rows = w.sidebar.row_heights.len().min(MAX_ROWS);
        let tabs = w.tab_strip.len().min(MAX_TABS);
        Self {
            id: &w.id,
            frame: w.frame,
            display_id: w.display_id,
            backing_scale: w.backing_scale,
            fullscreen: w.fullscreen,
            alpha: w.alpha,
            appearance: w.appearance,
            theme: &w.theme,
            sidebar: CappedSidebarRef {
                width: w.sidebar.width,
                collapsed: w.sidebar.collapsed,
                scroll_y: w.sidebar.scroll_y,
                row_heights: w.sidebar.row_heights.get(..rows).unwrap_or_default(),
            },
            workspace_id: &w.workspace_id,
            tab_id: &w.tab_id,
            tab_strip: w.tab_strip.get(..tabs).unwrap_or_default(),
            panes: CappedPaneNodeRef::new(&w.panes),
        }
    }
}

#[derive(Serialize)]
struct CappedSidebarRef<'a> {
    width: f64,
    collapsed: bool,
    scroll_y: f64,
    row_heights: &'a [RowHeight],
}

#[derive(Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum CappedPaneNodeRef<'a> {
    Split(CappedSplitRef<'a>),
    Leaf(CappedLeafRef<'a>),
}

impl<'a> CappedPaneNodeRef<'a> {
    fn new(node: &'a PaneNode) -> Self {
        match node {
            PaneNode::Split(s) => Self::Split(CappedSplitRef {
                axis: s.axis,
                fractions: &s.fractions,
                children: CappedChildren(&s.children),
            }),
            PaneNode::Leaf(l) => Self::Leaf(CappedLeafRef {
                pane_id: &l.pane_id,
                kind: l.kind,
                frame: l.frame,
                scroll: l.scroll,
                terminal: l.terminal,
                chat: l.chat.as_ref().map(|c| {
                    let rows = c.row_heights.len().min(MAX_ROWS);
                    CappedChatAnchorRef {
                        anchor_row_id: &c.anchor_row_id,
                        anchor_offset: c.anchor_offset,
                        row_heights: c.row_heights.get(..rows).unwrap_or_default(),
                    }
                }),
                last_content: l.last_content.as_ref(),
            }),
        }
    }
}

#[derive(Serialize)]
struct CappedSplitRef<'a> {
    axis: Axis,
    fractions: &'a [f64],
    children: CappedChildren<'a>,
}

struct CappedChildren<'a>(&'a [PaneNode]);

impl Serialize for CappedChildren<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_seq(self.0.iter().map(CappedPaneNodeRef::new))
    }
}

#[derive(Serialize)]
struct CappedLeafRef<'a> {
    pane_id: &'a str,
    kind: PaneKind,
    frame: Rect,
    #[serde(skip_serializing_if = "Option::is_none")]
    scroll: Option<Scroll>,
    #[serde(skip_serializing_if = "Option::is_none")]
    terminal: Option<TerminalGrid>,
    #[serde(skip_serializing_if = "Option::is_none")]
    chat: Option<CappedChatAnchorRef<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_content: Option<&'a LastContent>,
}

#[derive(Serialize)]
struct CappedChatAnchorRef<'a> {
    anchor_row_id: &'a str,
    anchor_offset: f64,
    row_heights: &'a [ChatRowHeight],
}

#[derive(Serialize)]
struct UncappedZeroTimeRef<'a> {
    version: u32,
    build_key: &'a str,
    written_at_ms: u64,
    displays: &'a [Display],
    windows: &'a [WindowLayout],
}

impl LayoutCache {
    /// Parses a cache; None for garbage, a wrong version, or no well-formed window left. Windows
    /// with a malformed split tree or a non-finite frame are dropped one by one (the others still
    /// launch placed), and every list is cut to its cap.
    pub fn from_json(json: &str) -> Option<Self> {
        // An object only: serde would read `[]` as a struct of defaults. Checking the leading
        // non-whitespace byte avoids allocating a full `serde_json::Value` DOM tree before decode.
        if !json.trim_start_matches([' ', '\t', '\n', '\r']).starts_with('{') {
            return None;
        }
        let cache: LayoutCache = serde_json::from_str(json).ok()?;
        if cache.version != FORMAT_VERSION {
            return None;
        }
        Some(cache.capped())
    }

    /// Borrowed view with caps applied for zero-clone serialization and streaming hashing.
    pub(crate) fn capped_ref(&self, clear_written_at: bool) -> CappedCacheRef<'_> {
        CappedCacheRef {
            version: self.version,
            build_key: &self.build_key,
            written_at_ms: if clear_written_at { 0 } else { self.written_at_ms },
            displays: &self.displays,
            windows: CappedWindows(&self.windows),
        }
    }

    /// The cache as the store keeps it: caps applied, malformed windows dropped.
    pub fn capped(mut self) -> Self {
        fn cap_leaves(node: &mut PaneNode) {
            match node {
                PaneNode::Leaf(l) => {
                    if let Some(c) = &mut l.chat {
                        c.row_heights.truncate(MAX_ROWS);
                    }
                }
                PaneNode::Split(s) => {
                    for c in &mut s.children {
                        cap_leaves(c);
                    }
                }
            }
        }
        self.windows.retain(|w| w.frame.is_finite() && w.panes.is_well_formed());
        self.windows.truncate(MAX_WINDOWS);
        for w in &mut self.windows {
            w.sidebar.row_heights.truncate(MAX_ROWS);
            w.tab_strip.truncate(MAX_TABS);
            cap_leaves(&mut w.panes);
        }
        self
    }

    /// The bytes that decide whether a write is needed: the JSON with `written_at_ms` cleared,
    /// so a change of clock alone never rewrites the file.
    pub fn content_bytes(&self) -> Vec<u8> {
        let view = UncappedZeroTimeRef {
            version: self.version,
            build_key: &self.build_key,
            written_at_ms: 0,
            displays: &self.displays,
            windows: &self.windows,
        };
        serde_json::to_vec(&view).unwrap_or_default()
    }
}

#[cfg(test)]
#[path = "model_tests.rs"]
mod tests;
