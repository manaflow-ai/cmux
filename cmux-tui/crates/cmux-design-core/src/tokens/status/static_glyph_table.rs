//! The static status glyphs (`StaticStatusGlyph.generated.swift` draws the same ops as CGPaths,
//! `webviews/src/ui/statusGlyphs.generated.ts` as SVG): one shape per state, told apart by shape
//! alone at 10 pt, never animated, tinted by a theme role. The art, tints and sets are read from
//! the one source, schemas/status-glyphs/static-status.json, at compile time, the way
//! scripts/cmux-next/gen-status-glyphs.py reads it for the Swift and TypeScript copies.

use super::plan::Tint;
use super::static_glyph::Op;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::OnceLock;

/// schemas/status-glyphs/static-status.json.
pub static SOURCE: cmux_embed::PackedStr = cmux_embed::packed_str!(include_str!(
    "../../../../../../schemas/status-glyphs/static-status.json"
));

/// The static status glyphs (Leo 2026-10-14, the Static status mode).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StaticStatusGlyph {
    /// Nothing running: a hollow ring.
    Idle,
    /// An agent works: the ring with its right half filled.
    Working,
    /// Waiting on you (a question, or no reason): the attention dot, no talk bubble.
    Waiting,
    /// Needs permission or a sign-in: a shield.
    Permission,
    /// Finished: a disc with a check cut out.
    Done,
    /// Failed: a diamond with ! cut out.
    Error,
    /// Waiting for a permission (Codex-like): a shield outline.
    ShieldLine,
    /// Failed (Codex-like): an i in a ring.
    Info,
    /// Done, unread (Codex-like): a blue dot, 6 pt (Leo 2026-10-14: 4 pt was too tiny).
    Dot,
    /// Nothing running (Dots): a hollow dot.
    DotsIdle,
    /// An agent works (Dots): the hollow dot, its lower half filled.
    DotsWorking,
    /// Waiting on you, a question or blocked with no reason (Dots): a dot in a ring.
    DotsWaiting,
    /// Needs permission or a sign-in (Dots): a dot with a bar cut out.
    DotsPermission,
    /// Finished (Dots): a dot with a check cut out.
    DotsDone,
    /// Failed (Dots): a dot with an x cut out.
    DotsError,
    /// Nothing running (Pictograms): a crescent moon.
    PictogramsIdle,
    /// An agent works (Pictograms): an hourglass, its sand run down.
    PictogramsWorking,
    /// Waiting on you, a question or blocked with no reason (Pictograms): a speech bubble with three dots.
    PictogramsWaiting,
    /// Needs permission or a sign-in (Pictograms): a padlock.
    PictogramsPermission,
    /// Finished (Pictograms): a check.
    PictogramsDone,
    /// Failed (Pictograms): a warning triangle with ! cut out.
    PictogramsError,
}

impl StaticStatusGlyph {
    pub const ALL: [StaticStatusGlyph; 21] = [
        StaticStatusGlyph::Idle,
        StaticStatusGlyph::Working,
        StaticStatusGlyph::Waiting,
        StaticStatusGlyph::Permission,
        StaticStatusGlyph::Done,
        StaticStatusGlyph::Error,
        StaticStatusGlyph::ShieldLine,
        StaticStatusGlyph::Info,
        StaticStatusGlyph::Dot,
        StaticStatusGlyph::DotsIdle,
        StaticStatusGlyph::DotsWorking,
        StaticStatusGlyph::DotsWaiting,
        StaticStatusGlyph::DotsPermission,
        StaticStatusGlyph::DotsDone,
        StaticStatusGlyph::DotsError,
        StaticStatusGlyph::PictogramsIdle,
        StaticStatusGlyph::PictogramsWorking,
        StaticStatusGlyph::PictogramsWaiting,
        StaticStatusGlyph::PictogramsPermission,
        StaticStatusGlyph::PictogramsDone,
        StaticStatusGlyph::PictogramsError,
    ];

    /// `rawValue`.
    pub fn raw(self) -> &'static str {
        match self {
            StaticStatusGlyph::Idle => "idle",
            StaticStatusGlyph::Working => "working",
            StaticStatusGlyph::Waiting => "waiting",
            StaticStatusGlyph::Permission => "permission",
            StaticStatusGlyph::Done => "done",
            StaticStatusGlyph::Error => "error",
            StaticStatusGlyph::ShieldLine => "shieldLine",
            StaticStatusGlyph::Info => "info",
            StaticStatusGlyph::Dot => "dot",
            StaticStatusGlyph::DotsIdle => "dotsIdle",
            StaticStatusGlyph::DotsWorking => "dotsWorking",
            StaticStatusGlyph::DotsWaiting => "dotsWaiting",
            StaticStatusGlyph::DotsPermission => "dotsPermission",
            StaticStatusGlyph::DotsDone => "dotsDone",
            StaticStatusGlyph::DotsError => "dotsError",
            StaticStatusGlyph::PictogramsIdle => "pictogramsIdle",
            StaticStatusGlyph::PictogramsWorking => "pictogramsWorking",
            StaticStatusGlyph::PictogramsWaiting => "pictogramsWaiting",
            StaticStatusGlyph::PictogramsPermission => "pictogramsPermission",
            StaticStatusGlyph::PictogramsDone => "pictogramsDone",
            StaticStatusGlyph::PictogramsError => "pictogramsError",
        }
    }

    /// The theme role the glyph is tinted with (`tint`).
    pub fn tint(self) -> Tint {
        self.entry().tint
    }

    /// The set that draws it (`set` in the JSON; `static` unless named).
    pub fn set(self) -> &'static str {
        &self.entry().set
    }

    /// The ops on the master 20-unit grid and on the 10-unit 1x grid (y-down, filled even-odd).
    pub fn art(self) -> (&'static [Op], &'static [Op]) {
        let entry = self.entry();
        (&entry.master, &entry.x1)
    }

    fn entry(self) -> &'static Entry {
        table().get(self as usize).unwrap_or(&EMPTY)
    }
}

struct Entry {
    tint: Tint,
    set: String,
    master: Vec<Op>,
    x1: Vec<Op>,
}

/// What a glyph the JSON lacks draws: nothing. The JSON is checked in and the parity tests read
/// every glyph, so this is never reached by a built copy.
static EMPTY: Entry =
    Entry { tint: Tint::Loading, set: String::new(), master: Vec::new(), x1: Vec::new() };

#[derive(Deserialize)]
struct Source {
    glyphs: Vec<SourceGlyph>,
    tints: HashMap<String, SourceTint>,
}

#[derive(Deserialize)]
struct SourceGlyph {
    name: String,
    tint: String,
    #[serde(default)]
    set: Option<String>,
    master: Vec<Vec<Value>>,
    x1art: Vec<String>,
}

#[derive(Deserialize)]
struct SourceTint {
    swift: Tint,
}

/// The glyphs in `ALL` order; empty when the JSON does not read (the tests fail on that).
fn table() -> &'static [Entry] {
    static TABLE: OnceLock<Vec<Entry>> = OnceLock::new();
    TABLE.get_or_init(|| load().unwrap_or_default())
}

fn load() -> Option<Vec<Entry>> {
    let data: Source = serde_json::from_str(&SOURCE.inflate()).ok()?;
    StaticStatusGlyph::ALL
        .iter()
        .map(|glyph| {
            let g = data.glyphs.iter().find(|g| g.name == glyph.raw())?;
            let tint = data.tints.get(&g.tint)?.swift;
            let master = g.master.iter().map(|o| op(o)).collect::<Option<Vec<_>>>()?;
            let art: Vec<&str> = g.x1art.iter().map(String::as_str).collect();
            let set = g.set.clone().unwrap_or_else(|| "static".to_owned());
            Some(Entry { tint, set, master, x1: pixel_rects(&art) })
        })
        .collect()
}

/// The generator's `num` (gen-status-glyphs.py): a value as the copies print it, to 3 places.
fn num(value: &Value) -> Option<f64> {
    let value = value.as_f64()?;
    if value == value.trunc() { Some(value) } else { format!("{value:.3}").parse().ok() }
}

/// One source op (`["M", x, y]`, `["C", c1x, c1y, c2x, c2y, x, y]`, `["circle", cx, cy, r]`, ...).
fn op(parts: &[Value]) -> Option<Op> {
    let (kind, args) = parts.split_first()?;
    let a: Vec<f64> = args.iter().map(num).collect::<Option<_>>()?;
    Some(match (kind.as_str()?, a.as_slice()) {
        ("M", &[x, y]) => Op::Move(x, y),
        ("L", &[x, y]) => Op::Line(x, y),
        ("C", &[c1x, c1y, c2x, c2y, x, y]) => Op::Curve(c1x, c1y, c2x, c2y, x, y),
        ("Z", &[]) => Op::Close,
        ("circle", &[cx, cy, r]) => Op::Circle(cx, cy, r),
        ("arc", &[cx, cy, r, start, end]) => Op::Arc(cx, cy, r, start, end),
        _ => return None,
    })
}

/// The generator's `pixel_rects`: the ink of a pixel picture as rects, each row's runs, a run
/// stacked on the same run just above merged into it.
fn pixel_rects(art: &[&str]) -> Vec<Op> {
    struct Run {
        x: usize,
        y: usize,
        width: usize,
        height: usize,
    }
    let mut rects: Vec<Run> = Vec::new();
    for (y, row) in art.iter().enumerate() {
        let mut cells = row.bytes().enumerate().peekable();
        while let Some((start, cell)) = cells.next() {
            if cell != b'#' {
                continue;
            }
            let mut width = 1;
            while cells.next_if(|&(_, c)| c == b'#').is_some() {
                width += 1;
            }
            match rects.iter_mut().find(|r| r.x == start && r.width == width && r.y + r.height == y)
            {
                Some(above) => above.height += 1,
                None => rects.push(Run { x: start, y, width, height: 1 }),
            }
        }
    }
    rects
        .iter()
        .map(|r| Op::Rect(r.x as f64, r.y as f64, r.width as f64, r.height as f64))
        .collect()
}
