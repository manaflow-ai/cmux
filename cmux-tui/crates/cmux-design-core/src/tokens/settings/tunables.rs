//! The chrome's Debug Settings tunables: `MetricTunables` (Tunables/MetricTunables.swift),
//! `ChromeTunables.fixed` (Tunables/ChromeTunables.swift), `IconFamily.tunable`
//! (Tunables/IconFamily.swift), `Borders.tunable` (Borders.swift), `UpdatedCardPreviewMode.tunable`,
//! `UpdatedNotesLook.tunable` and `TerminalDragTunables` (empty since cmux-ad m26), with
//! `Metrics.pick` and `DensityTokens.resolveGlyph`, the rule a metric's derived default follows.

use crate::tokens::density::DensityTokens;
use crate::tokens::density::tokens::{Family, half, reference_tokens, smax};
use crate::tokens::tunables::descriptor::{
    DefaultSource, TunableChoiceOption, TunableDescriptor, TunableKind, TunableSection,
    TunableUnit, TunableValue, format_number,
};
use cmux_motion::TabStripGeometry;
use serde::Deserialize;
use std::collections::BTreeMap;

/// `TunableSection`s these tunables sit in (TunableSection.swift).
pub fn section(id: &str) -> TunableSection {
    match id {
        "tabs" => TunableSection::new("tabs", "Tabs", "rectangle.topthird.inset.filled", 2),
        "panes" => TunableSection::new("panes", "Panes and Columns", "rectangle.split.3x1", 3),
        "sidebar" => TunableSection::new("sidebar", "Sidebar and Window", "sidebar.left", 4),
        "palette" => TunableSection::new("palette", "Palette and Panels", "command", 5),
        "glass" => TunableSection::new("glass", "Glass and Overlays", "drop", 10),
        "focus" => TunableSection::new("focus", "Focus and Scroll", "scope", 11),
        "terminalDrag" => {
            TunableSection::new("terminalDrag", "Terminal Drag", "rectangle.split.2x1", 51)
        }
        _ => TunableSection::new("shape", "Shape and Icons", "app.dashed", 6),
    }
}

/// `DensityTokens.iconScale`.
pub const ICON_SCALE: [f64; 5] = [12.0, 14.0, 16.0, 20.0, 24.0];

/// `DensityTokens.resolveGlyph(compact:comfortable:token:)`: the exact token, else the reference
/// glyph times a uniform scale, else the level's size snapped to the nearest icon size (a tie takes
/// the smaller at compact, the larger at comfortable).
pub fn resolve_glyph(
    tokens: &DensityTokens,
    compact: f64,
    comfortable: f64,
    token: Option<&str>,
) -> f64 {
    if let Some(t) = token
        && tokens.token(t).is_some()
    {
        return tokens.resolve(compact, comfortable, Some(t));
    }
    if let Some(u) = tokens.uniform_scale() {
        return half(resolve_glyph(reference_tokens(), compact, comfortable, None) * u);
    }
    let value = (compact + (comfortable - compact) * tokens.level).round();
    let compact_family = tokens.family() == Family::Compact;
    // `Sequence.min(by:)`: keeps the first element nothing later orders before.
    let mut best = ICON_SCALE[0];
    for &candidate in &ICON_SCALE[1..] {
        let (dc, db) = ((candidate - value).abs(), (best - value).abs());
        let before = if dc == db {
            if compact_family { candidate < best } else { candidate > best }
        } else {
            dc < db
        };
        if before {
            best = candidate;
        }
    }
    best
}

/// `Metrics.pick(_:_:_:token:glyph:)`: the `appearance.metrics` override, else the density's value.
pub fn pick(
    tokens: &DensityTokens,
    overrides: &BTreeMap<String, f64>,
    compact: f64,
    comfortable: f64,
    key: Option<&str>,
    token: Option<&str>,
    glyph: bool,
) -> f64 {
    if let Some(v) = key.and_then(|k| overrides.get(k)) {
        return *v;
    }
    if glyph {
        return resolve_glyph(tokens, compact, comfortable, token);
    }
    tokens.resolve(compact, comfortable, token)
}

/// One `MetricTunable.make(...)`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MetricTunable {
    /// `name`.
    pub name: &'static str,
    /// Section id.
    pub section: &'static str,
    /// Label.
    pub label: &'static str,
    /// Help, before the default note.
    pub help: &'static str,
    /// `compact`.
    pub compact: f64,
    /// `comfortable`.
    pub comfortable: f64,
    /// `tight`: the compact value under Compact tabs.
    pub tight: Option<f64>,
    /// `key`: the `MetricKey` that overrides it.
    pub key: Option<&'static str>,
    /// `range`, when not the derived one.
    pub range: Option<(f64, f64)>,
    /// `glyph`.
    pub glyph: bool,
}

#[allow(clippy::too_many_arguments)]
const fn m(
    name: &'static str,
    section: &'static str,
    label: &'static str,
    help: &'static str,
    compact: f64,
    comfortable: f64,
    tight: Option<f64>,
    key: Option<&'static str>,
    range: Option<(f64, f64)>,
    glyph: bool,
) -> MetricTunable {
    MetricTunable { name, section, label, help, compact, comfortable, tight, key, range, glyph }
}

/// `MetricTunables.metrics`, in Debug Settings order.
pub const METRICS: [MetricTunable; 27] = [
    m(
        "sidebarWidth",
        "sidebar",
        "Sidebar width",
        "Default sidebar width when visible.",
        208.0,
        240.0,
        None,
        Some("sidebarWidth"),
        Some((120.0, 480.0)),
        false,
    ),
    m(
        "titlebarHeight",
        "sidebar",
        "Titlebar height",
        "Height of the unified titlebar area.",
        32.0,
        40.0,
        None,
        Some("titlebarHeight"),
        None,
        false,
    ),
    m(
        "sidebarRowHeight",
        "sidebar",
        "Sidebar row height",
        "A workspace row with one line.",
        24.0,
        32.0,
        None,
        Some("sidebarRowHeight"),
        None,
        false,
    ),
    m(
        "sidebarRowHeightWithSubtitle",
        "sidebar",
        "Sidebar row height (subtitle)",
        "A workspace row with a cwd, branch or agent line.",
        36.0,
        46.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "sidebarHeaderHeight",
        "sidebar",
        "Sidebar header height",
        "Group and machine headers.",
        22.0,
        26.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "roomDotDiameter",
        "sidebar",
        "Room dot size",
        "Drawn size of a room dot at the sidebar bottom.",
        8.0,
        9.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "roomDotSlot",
        "sidebar",
        "Room dot hit width",
        "Hit target width of each room dot.",
        24.0,
        32.0,
        None,
        Some("spaceButtonSpacing"),
        None,
        false,
    ),
    m(
        "tabStripHeight",
        "tabs",
        "Tab strip height",
        "Height of a pane's tab strip.",
        28.0,
        36.0,
        Some(26.0),
        Some("tabStripHeight"),
        None,
        false,
    ),
    m(
        "tabHeight",
        "tabs",
        "Tab height",
        "Height of a tab inside the strip.",
        24.0,
        30.0,
        Some(22.0),
        None,
        None,
        false,
    ),
    m(
        "controlHeight",
        "shape",
        "Control height",
        "Height of fields and small controls, and the tab strip's + button.",
        24.0,
        30.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "tabMaxWidth",
        "tabs",
        "Tab max width",
        "Widest an unpinned tab gets.",
        200.0,
        240.0,
        None,
        Some("tabMaxWidth"),
        None,
        false,
    ),
    m(
        "tabMinActiveWidth",
        "tabs",
        "Tab min width (active)",
        "Narrowest the selected tab gets when the strip is crowded.",
        TabStripGeometry::COMPACT.min_active_width,
        TabStripGeometry::COMFORTABLE.min_active_width,
        None,
        Some("tabMinActiveWidth"),
        Some((32.0, 320.0)),
        false,
    ),
    m(
        "tabMinInactiveWidth",
        "tabs",
        "Tab min width (inactive)",
        "Narrowest the other tabs get before the strip scrolls: room for the favicon, a few title characters and the close button.",
        80.0,
        82.0,
        Some(78.0),
        Some("tabMinInactiveWidth"),
        Some((16.0, 320.0)),
        false,
    ),
    m(
        "tabPinnedWidth",
        "tabs",
        "Pinned tab width",
        "Width of a pinned tab.",
        TabStripGeometry::COMPACT.pinned_width,
        TabStripGeometry::COMFORTABLE.pinned_width,
        None,
        Some("tabPinnedWidth"),
        Some((24.0, 120.0)),
        false,
    ),
    m(
        "tabMinWidth",
        "tabs",
        "Tab min width",
        "Icon-only width (pinned and fully shrunk tabs).",
        32.0,
        40.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "paletteRowHeight",
        "palette",
        "Palette row height",
        "One palette result row.",
        28.0,
        40.0,
        None,
        Some("paletteRowHeight"),
        None,
        false,
    ),
    m(
        "paletteSearchHeight",
        "palette",
        "Palette search height",
        "The palette search field.",
        44.0,
        52.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "paletteWidth",
        "palette",
        "Palette width",
        "Width of the command palette.",
        640.0,
        720.0,
        None,
        None,
        Some((360.0, 1200.0)),
        false,
    ),
    m(
        "panelInset",
        "palette",
        "Panel inset",
        "Inset between the window edge and floating glass panels.",
        6.0,
        8.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "columnGap",
        "panes",
        "Column gap",
        "Gap between strip columns.",
        6.0,
        8.0,
        None,
        Some("columnGap"),
        None,
        false,
    ),
    m(
        "dividerThickness",
        "panes",
        "Divider thickness",
        "Visible line between split panes.",
        1.0,
        1.0,
        None,
        Some("dividerThickness"),
        Some((0.0, 6.0)),
        false,
    ),
    m(
        "dividerHitWidth",
        "panes",
        "Divider drag width",
        "Draggable width centered on a split divider.",
        7.0,
        7.0,
        None,
        Some("dividerHitWidth"),
        Some((1.0, 24.0)),
        false,
    ),
    m(
        "densityPaneCornerRadius",
        "panes",
        "Corner radius",
        "The one outer radius of panes, the main pane, the omnibar and tabs (tabs: less the corner padding) when layout.paneCornerRadius is unset. The omnibar's 8 pt by default (Lawrence 2026-11-05).",
        8.0,
        8.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "iconSize",
        "shape",
        "Icon size",
        "Tab, row and toolbar icons.",
        14.0,
        16.0,
        None,
        None,
        None,
        true,
    ),
    m(
        "smallIconSize",
        "shape",
        "Small icon size",
        "Secondary glyphs and trailing buttons.",
        12.0,
        14.0,
        None,
        None,
        None,
        true,
    ),
    m(
        "scrollEdgeFade",
        "focus",
        "Scroll edge fade",
        "Height of the fade at a list's top where it hides content.",
        20.0,
        24.0,
        None,
        None,
        None,
        false,
    ),
    m(
        "scrollEdgeFadeBottom",
        "focus",
        "Scroll edge fade, bottom",
        "Height of the fade at a list's bottom where it hides content.",
        38.0,
        44.0,
        None,
        None,
        None,
        false,
    ),
];

/// The live inputs a derived default reads.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Live {
    /// `appearance.metrics.*` overrides, by `MetricKey`.
    #[serde(default)]
    pub overrides: BTreeMap<String, f64>,
    /// `Metrics.compactTabs`.
    #[serde(default)]
    pub compact_tabs: bool,
    /// `Metrics.tabIconEvenLeadingInset` (the tab content insets' default).
    #[serde(default)]
    pub tab_icon_even_leading_inset: Option<f64>,
    /// `Metrics.codePanePadding` (the pane padding's default).
    #[serde(default)]
    pub code_pane_padding: Option<f64>,
}

impl MetricTunable {
    /// `compactValue`: `tight` under Compact tabs, else `compact`.
    pub fn compact_value(&self, compact_tabs: bool) -> f64 {
        self.tight.filter(|_| compact_tabs).unwrap_or(self.compact)
    }

    /// The derived default (`Metrics.pick` at the live density and overrides).
    pub fn default_value(&self, tokens: &DensityTokens, live: &Live) -> f64 {
        pick(
            tokens,
            &live.overrides,
            self.compact_value(live.compact_tabs),
            self.comfortable,
            self.key,
            Some(self.name),
            self.glyph,
        )
    }

    /// The range: `range`, else `0...max(ceil(comfortable * 2.5), 24)`.
    pub fn range(&self) -> (f64, f64) {
        self.range.unwrap_or((0.0, smax((self.comfortable * 2.5).ceil(), 24.0)))
    }

    /// The step: 0.5 under a comfortable 10, else 1.
    pub fn step(&self) -> f64 {
        if self.comfortable < 10.0 { 0.5 } else { 1.0 }
    }

    /// The help with its default note when the densities differ.
    pub fn help(&self) -> String {
        if self.compact == self.comfortable {
            return self.help.to_string();
        }
        format!(
            "{} Default {} compact, {} comfortable.",
            self.help,
            format_number(self.compact),
            format_number(self.comfortable)
        )
    }

    /// `descriptor`.
    pub fn descriptor(&self, tokens: &DensityTokens, live: &Live) -> TunableDescriptor {
        TunableDescriptor {
            key: format!("metrics.{}", self.name),
            section: section(self.section),
            label: self.label.into(),
            help: self.help(),
            kind: TunableKind::number(self.range(), self.step(), TunableUnit::Points),
            default_source: DefaultSource::Derived(TunableValue::Number(
                self.default_value(tokens, live),
            )),
            code_name: Some(format!("MetricTunables.{}", self.name)),
            read_cadence: Default::default(),
        }
    }
}

/// `CardMaterial.defaultMinimumOpacity`.
pub const CARD_DEFAULT_MINIMUM_OPACITY: f64 = 0.9;

/// One `ChromeTunables.points(...)` row: `(name, section, label, help, default, range, step)`.
pub type ChromePoint =
    (&'static str, &'static str, &'static str, &'static str, f64, (f64, f64), f64);

/// `ChromeTunables.points(...)`'s fixed numbers.
pub const CHROME_POINTS: [ChromePoint; 10] = [
    ("space1", "shape", "Space 1", "Smallest grid step.", 2.0, (0.0, 8.0), 0.5),
    ("space2", "shape", "Space 2", "Grid step 2.", 4.0, (0.0, 12.0), 0.5),
    ("space3", "shape", "Space 3", "Grid step 3.", 6.0, (0.0, 16.0), 0.5),
    ("space4", "shape", "Space 4", "Grid step 4.", 8.0, (0.0, 20.0), 0.5),
    ("space5", "shape", "Space 5", "Grid step 5.", 12.0, (0.0, 28.0), 0.5),
    ("space6", "shape", "Space 6", "Largest grid step.", 16.0, (0.0, 36.0), 0.5),
    (
        "trafficLightInset",
        "sidebar",
        "Traffic light inset",
        "Space at the titlebar's leading edge for the window buttons.",
        76.0,
        (40.0, 140.0),
        1.0,
    ),
    (
        "sidebarMinWidth",
        "sidebar",
        "Sidebar min width",
        "Narrowest sidebar resize.",
        160.0,
        (80.0, 400.0),
        1.0,
    ),
    (
        "sidebarMaxWidth",
        "sidebar",
        "Sidebar max width",
        "Widest sidebar resize.",
        360.0,
        (200.0, 800.0),
        1.0,
    ),
    (
        "tabBackgroundInset",
        "tabs",
        "Tab background inset",
        "Inset of a tab's rounded background inside its slot.",
        1.0,
        (0.0, 8.0),
        0.5,
    ),
];

fn descriptor(
    key: &str,
    section_id: &str,
    label: &str,
    help: &str,
    kind: TunableKind,
    default: DefaultSource,
    code: &str,
) -> TunableDescriptor {
    TunableDescriptor {
        key: key.into(),
        section: section(section_id),
        label: label.into(),
        help: help.into(),
        kind,
        default_source: default,
        code_name: Some(code.into()),
        read_cadence: Default::default(),
    }
}

fn toggle(key: &str, section_id: &str, label: &str, help: &str, code: &str) -> TunableDescriptor {
    descriptor(
        key,
        section_id,
        label,
        help,
        TunableKind::Bool,
        DefaultSource::Fixed(TunableValue::Bool(false)),
        code,
    )
}

fn derived_points(
    name: &str,
    section_id: &str,
    label: &str,
    help: &str,
    value: Option<f64>,
) -> TunableDescriptor {
    let default = DefaultSource::Derived(TunableValue::Number(value.unwrap_or(0.0)));
    let kind = TunableKind::number((0.0, 24.0), 0.5, TunableUnit::Points);
    descriptor(
        &format!("chrome.{name}"),
        section_id,
        label,
        help,
        kind,
        default,
        &format!("ChromeTunables.{name}"),
    )
}

#[allow(clippy::too_many_arguments)]
fn fraction(
    key: &str,
    section_id: &str,
    label: &str,
    help: &str,
    default: f64,
    range: (f64, f64),
    step: f64,
    unit: TunableUnit,
    code: &str,
) -> TunableDescriptor {
    let kind = TunableKind::number(range, step, unit);
    descriptor(
        key,
        section_id,
        label,
        help,
        kind,
        DefaultSource::Fixed(TunableValue::Number(default)),
        code,
    )
}

/// `ChromeTunables.fixed`, in order. The derived defaults (`tabIconEvenLeadingInset`,
/// `codePanePadding`) come from `live`; unset, they read 0.
pub fn chrome_fixed(live: &Live) -> Vec<TunableDescriptor> {
    let mut out: Vec<TunableDescriptor> = CHROME_POINTS
        .iter()
        .map(|(name, sec, label, help, value, range, step)| {
            let kind = TunableKind::number(*range, *step, TunableUnit::Points);
            let default = DefaultSource::Fixed(TunableValue::Number(*value));
            descriptor(
                &format!("chrome.{name}"),
                sec,
                label,
                help,
                kind,
                default,
                &format!("ChromeTunables.{name}"),
            )
        })
        .collect();
    out.push(derived_points(
        "tabContentLeadingInset",
        "tabs",
        "Tab content inset",
        "Inset of a tab's icon from its pill's leading edge. Default: the icon's ink as far from the edge as from the pill's top and bottom (6 at compact density).",
        live.tab_icon_even_leading_inset,
    ));
    out.push(toggle(
        "chrome.tabs.compact",
        "tabs",
        "Compact tabs",
        "A tighter tab strip at compact density: the icon 4 pt from its title (off: 6), tabs never taller than the density's 20 pt rows.",
        "ChromeTunables.compactTabs",
    ));
    out.push(derived_points(
        "compactTabContentLeadingInset",
        "tabs",
        "Compact tab content inset",
        "Tab content inset under Compact tabs. Default: the icon's ink as far from the edge as from the pill's top and bottom.",
        live.tab_icon_even_leading_inset,
    ));
    out.push(descriptor(
        "chrome.tabs.nativeRowTools",
        "tabs",
        "Native chat tools in the tab row",
        "Render content-supplied chat tools as native Swift tab-row buttons in Flat mode without webview overlap. Off: the page owns its controls. Shell and Connected Tab Sheet always keep in-card React buttons.",
        TunableKind::Bool,
        DefaultSource::Fixed(TunableValue::Bool(true)),
        "ChromeTunables.nativeRowTools",
    ));
    out.push(toggle(
        "chrome.interfaceSize",
        "shape",
        "Interface size",
        "Scale chrome type, spacing and control heights together by appearance.interfaceScale (90, 100, 110 or 125%). Off: 100%.",
        "ChromeTunables.interfaceSize",
    ));
    out.push(derived_points(
        "panePadding",
        "panes",
        "Pane padding",
        "Inset around every pane's tab strip and content (0 is edge to edge). Default: layout.panePadding, else 2 compact, 4 comfortable.",
        live.code_pane_padding,
    ));
    out.push(fraction(
        "glass.opaqueOverlayLift",
        "glass",
        "Opaque overlay lift",
        "Popup surface (overlays, popovers, tooltips): how far its solid fill moves from the background toward the text color.",
        0.14,
        (0.0, 0.6),
        0.01,
        TunableUnit::Fraction,
        "ChromeTunables.opaqueOverlayLift",
    ));
    out.push(fraction(
        "glass.overlayTintStrength",
        "glass",
        "Overlay tint strength",
        "Multiplier on the theme glass tint's alpha for overlay surfaces (palette, hover cards, browser bars, drop overlay).",
        1.25,
        (0.0, 3.0),
        0.05,
        TunableUnit::Multiplier,
        "ChromeTunables.glassOverlayTintStrength",
    ));
    out.push(fraction(
        "glass.cardOpacity",
        "glass",
        "Card opacity",
        "Least opacity of the solid fill a card that opts into the card fill (no native overlay does; web pages read it as --cmux-card-tint) lays on its glass; text keeps 4.5:1 over any backdrop above it.",
        CARD_DEFAULT_MINIMUM_OPACITY,
        (0.5, 1.0),
        0.01,
        TunableUnit::Fraction,
        "ChromeTunables.cardOpacity",
    ));
    out.push(fraction(
        "scroll.fadeMaxFraction",
        "focus",
        "Scroll fade max share",
        "The edge fade never covers more than this share of the list height.",
        0.4,
        (0.0, 0.5),
        0.01,
        TunableUnit::Fraction,
        "ChromeTunables.scrollFadeMaxFraction",
    ));
    out
}

fn choice(
    key: &str,
    section_id: &str,
    label: &str,
    help: &str,
    cases: &[(&str, &str)],
    default: &str,
    code: &str,
) -> TunableDescriptor {
    let options = cases.iter().map(|(v, t)| TunableChoiceOption::new(*v, *t)).collect();
    descriptor(
        key,
        section_id,
        label,
        help,
        TunableKind::Choice(options),
        DefaultSource::Fixed(TunableValue::Choice(default.into())),
        code,
    )
}

/// `IconFamily.allCases` with `isShipped` and `tunableTitle`; Debug Settings offers the shipped ones.
pub const ICON_FAMILIES: [(&str, &str, bool); 3] = [
    ("pack", "cmux pack (before)", true),
    ("custom", "cmux custom", true),
    ("neko", "Neko", false),
];

/// `IconFamily.overlay`: none for the pack, else the raw value.
pub fn icon_family_overlay(family: &str) -> Option<&str> {
    if family == "pack" { None } else { Some(family) }
}

/// `IconFamily.tunable`.
pub fn icon_family() -> TunableDescriptor {
    let shipped: Vec<(&str, &str)> =
        ICON_FAMILIES.iter().filter(|f| f.2).map(|f| (f.0, f.1)).collect();
    choice(
        "icons.family",
        "shape",
        "Icons: Family",
        "The icon drawings: the shipped pack or cmux custom. Native icons change after a relaunch.",
        &shipped,
        "pack",
        "IconFamily.tunable",
    )
}

/// `BorderMode` cases.
pub const BORDER_MODES: [(&str, &str); 2] = [("default", "Default"), ("none", "None")];

/// `Borders.tunable`.
pub fn borders() -> TunableDescriptor {
    choice(
        "appearance.borders",
        "shape",
        "Borders",
        "None removes every border, hairline and separator (overrides appearance.borders in cmux.json).",
        &BORDER_MODES,
        "default",
        "Borders.tunable",
    )
}

/// `Borders.width(_:)`: 0 under `none`.
pub fn border_width(mode: &str, width: f64) -> f64 {
    if mode == "default" { width } else { 0.0 }
}

/// `UpdatedCardPreviewMode` cases: raw value, title, `opensBeside`.
pub const UPDATED_CARD_PREVIEW_MODES: [(&str, &str, bool); 5] = [
    ("beside", "Beside the sidebar (popover)", true),
    ("beside-titles", "Beside the sidebar, titles only", true),
    ("version", "Full version on the card, popover beside", true),
    ("quiet", "No list: See What's New", false),
    ("above", "List grows up over the sidebar (before)", false),
];

/// `UpdatedCardPreviewMode.tunable`.
pub fn updated_card_preview() -> TunableDescriptor {
    let cases: Vec<(&str, &str)> = UPDATED_CARD_PREVIEW_MODES.iter().map(|c| (c.0, c.1)).collect();
    choice(
        "sidebar.updatedCard.preview",
        "sidebar",
        "Updated card changes",
        "Where the \"cmux Updated!\" card shows the update's changes: in a popover beside the sidebar, with or without details, with the full version on the card, not at all, or in a list that grows up over the sidebar (the look before). Applies to the next card that shows.",
        &cases,
        "beside",
        "UpdatedCardPreviewMode.tunable",
    )
}

/// `UpdatedNotesLook` cases.
pub const UPDATED_NOTES_LOOKS: [(&str, &str); 6] = [
    ("release", "Release notes (current)"),
    ("sections", "Sections: under area headers"),
    ("digest", "Digest: one line per area"),
    ("chips", "Chips: filter by area"),
    ("headline", "Headline: top three, then See all"),
    ("ledger", "Ledger: one line per change"),
];

/// `UpdatedNotesLook.tunable`.
pub fn updated_notes_look() -> TunableDescriptor {
    choice(
        "sidebar.updatedCard.notesLook",
        "sidebar",
        "Updated card changes list",
        "How the \"cmux Updated!\" card's changes stand in the popover beside the sidebar: under New, Improved and Fixed (current), under area headers, one line per area, filtered by area chips, the top three at full size, or one line per change. Applies at once.",
        &UPDATED_NOTES_LOOKS,
        "release",
        "UpdatedNotesLook.tunable",
    )
}

/// `TerminalDragTunables.all`: none left.
pub fn terminal_drag() -> Vec<TunableDescriptor> {
    Vec::new()
}

/// Every tunable this module declares: the metrics, `ChromeTunables.fixed`, borders, the icon
/// family and the updated card's two looks.
pub fn all(tokens: &DensityTokens, live: &Live) -> Vec<TunableDescriptor> {
    let mut out: Vec<TunableDescriptor> =
        METRICS.iter().map(|t| t.descriptor(tokens, live)).collect();
    out.extend(chrome_fixed(live));
    out.push(borders());
    out.push(icon_family());
    out.push(updated_card_preview());
    out.push(updated_notes_look());
    out.extend(terminal_drag());
    out
}
