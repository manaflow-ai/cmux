//! `DesignSettings`' live logic (DesignSettings.swift) that `defaults`, `keys` and `script` leave
//! out: the density family and the densities a user can pick, the effective values the app reads
//! (`effective*`, `showsHover*`, `themedPrompts`, `interfaceScaleEnabled`, `pageMetrics`), the
//! border switch (Borders.swift) and what each property's `didSet` does when it changes.
//!
//! The observed object, its notifications and the stores they reach stay Swift (view shell); this
//! module says which of them a change fires, so the Swift `didSet`s become one call each.

use crate::tokens::chrome::small_looks::{GooeyTabs, TitleAreaTone, effective_title_area_tone};
use crate::tokens::density::tokens::Family;
use crate::tokens::density::{DensityPreset, DensityTokens};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// `density`'s setter (DesignSettings.swift:86): Compact picks `.compact`, any other family the
/// built-in Comfortable.
pub fn preset_for_family(family: Family) -> DensityPreset {
    match family {
        Family::Compact => DensityPreset::Compact,
        Family::Comfortable => DensityPreset::Comfortable,
    }
}

/// `availableDensities` (DesignSettings.swift:79): the built-ins in `allCases` order, then the
/// custom ones in file order.
pub fn available_densities(custom: &[DensityTokens]) -> Vec<DensityTokens> {
    DensityPreset::ALL
        .iter()
        .map(|p| p.tokens().clone())
        .chain(custom.iter().cloned())
        .collect()
}

/// `density(id:)` (DesignSettings.swift:81): the first available density with `id`, so a custom
/// density reusing a built-in id never shadows the built-in.
pub fn density_by_id(id: &str, custom: &[DensityTokens]) -> Option<DensityTokens> {
    available_densities(custom).into_iter().find(|d| d.id == id)
}

/// `CalmMode` (CmuxNextDesignTokens/Motion/CalmMode.swift).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CalmMode {
    /// `off`.
    #[default]
    Off,
    /// `calm`.
    Calm,
    /// `still`.
    Still,
}

impl CalmMode {
    /// `reducesMotion` (CalmMode.swift:16).
    pub fn reduces_motion(self) -> bool {
        self != Self::Off
    }

    /// `stopsAnimations` (CalmMode.swift:18).
    pub fn stops_animations(self) -> bool {
        self == Self::Still
    }

    /// `showsHoverEffects` (CalmMode.swift:20).
    pub fn shows_hover_effects(self) -> bool {
        self == Self::Off
    }
}

/// `BorderMode` (Borders.swift:6).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BorderMode {
    /// `default`.
    #[default]
    Default,
    /// `none`.
    None,
}

/// `Borders` (Borders.swift:22): the one switch every border, hairline and separator reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Borders {
    /// `mode`: the Debug Settings override, else `appearance.borders` (`Borders.current`, :49).
    pub mode: BorderMode,
    /// `drawsLines` (:30).
    pub draws_lines: bool,
}

impl Borders {
    /// `Borders.current` (Borders.swift:49): `tunable.override ?? DesignSettings.borders`.
    pub fn current(setting: BorderMode, debug_override: Option<BorderMode>) -> Self {
        let mode = debug_override.unwrap_or(setting);
        Borders { mode, draws_lines: mode == BorderMode::Default }
    }

    /// `width(_:)` (:33): 0 under `none`.
    pub fn width(&self, width: f64) -> f64 {
        if self.draws_lines { width } else { 0.0 }
    }

    /// `color(_:)` (:38): the color's alpha, 0 (clear) under `none`, so the view keeps its space.
    pub fn alpha(&self, alpha: f64) -> f64 {
        if self.draws_lines { alpha } else { 0.0 }
    }
}

/// The live values the effective getters read. Unset fields are the Swift defaults.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveState {
    /// `titleAreaTone`.
    #[serde(default)]
    pub title_area_tone: TitleAreaTone,
    /// `gooeyTabs`.
    #[serde(default)]
    pub gooey_tabs: GooeyTabs,
    /// `focusIndicator` (raw value; `tabs` by default).
    #[serde(default)]
    pub focus_indicator: Option<String>,
    /// `FocusIndicatorTunables.indicator.override`.
    #[serde(default)]
    pub focus_indicator_override: Option<String>,
    /// `inactiveTabStyle` (raw value; `fade` by default).
    #[serde(default)]
    pub inactive_tab_style: Option<String>,
    /// `FocusIndicatorTunables.inactiveTabStyle.override`.
    #[serde(default)]
    pub inactive_tab_style_override: Option<String>,
    /// `terminalFontFamily` (cmux.json).
    #[serde(default)]
    pub terminal_font_family: Option<String>,
    /// `terminalConfigFontFamily` (the Ghostty config).
    #[serde(default)]
    pub terminal_config_font_family: Option<String>,
    /// `hoverCardsEnabled` (true by default).
    #[serde(default)]
    pub hover_cards_enabled: Option<bool>,
    /// `calmMode`.
    #[serde(default)]
    pub calm_mode: CalmMode,
    /// `experiments`.
    #[serde(default)]
    pub experiments: BTreeMap<String, bool>,
    /// `themedPromptsOverride` (a test's task-local answer).
    #[serde(default)]
    pub themed_prompts_override: Option<bool>,
    /// `ChromeTunables.interfaceSize.override`.
    #[serde(default)]
    pub interface_size_override: Option<bool>,
    /// `overrides` by `MetricKey` raw value.
    #[serde(default)]
    pub overrides: BTreeMap<String, f64>,
    /// `borders`.
    #[serde(default)]
    pub borders: BorderMode,
    /// `Borders.tunable.override`.
    #[serde(default)]
    pub borders_override: Option<BorderMode>,
}

/// What the app reads off `DesignSettings` besides the stored values.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Derived {
    /// `effectiveTitleAreaTone` (:498).
    pub effective_title_area_tone: TitleAreaTone,
    /// `effectiveFocusIndicator` (:509).
    pub effective_focus_indicator: String,
    /// `effectiveInactiveTabStyle` (:511).
    pub effective_inactive_tab_style: String,
    /// `effectiveTerminalFontFamily` (:396).
    pub effective_terminal_font_family: Option<String>,
    /// `showsHoverCards` (:317).
    pub shows_hover_cards: bool,
    /// `showsHoverFills` (:319).
    pub shows_hover_fills: bool,
    /// `themedPrompts` (:448).
    pub themed_prompts: bool,
    /// `interfaceScaleEnabled` (:98).
    pub interface_scale_enabled: bool,
    /// `pageMetrics` (:117): the composer padding and height overrides.
    pub page_metrics: [Option<f64>; 2],
    /// `Borders.current` (Borders.swift:49).
    pub borders: Borders,
}

/// `experiment(_:)` (DesignSettings.swift:443): only an explicit true is on.
pub fn experiment(experiments: &BTreeMap<String, bool>, name: &str) -> bool {
    experiments.get(name) == Some(&true)
}

/// Every effective value at `state`.
pub fn derive(state: &LiveState) -> Derived {
    Derived {
        effective_title_area_tone: effective_title_area_tone(
            state.title_area_tone,
            state.gooey_tabs,
        ),
        effective_focus_indicator: state
            .focus_indicator_override
            .clone()
            .or_else(|| state.focus_indicator.clone())
            .unwrap_or_else(|| "tabs".into()),
        effective_inactive_tab_style: state
            .inactive_tab_style_override
            .clone()
            .or_else(|| state.inactive_tab_style.clone())
            .unwrap_or_else(|| "fade".into()),
        effective_terminal_font_family: state
            .terminal_font_family
            .clone()
            .or_else(|| state.terminal_config_font_family.clone()),
        shows_hover_cards: state.hover_cards_enabled.unwrap_or(true)
            && state.calm_mode.shows_hover_effects(),
        shows_hover_fills: state.calm_mode.shows_hover_effects(),
        themed_prompts: state
            .themed_prompts_override
            .unwrap_or_else(|| experiment(&state.experiments, "themedPrompts")),
        interface_scale_enabled: state.interface_size_override.unwrap_or(false),
        page_metrics: [
            state.overrides.get("composerPadding").copied(),
            state.overrides.get("composerMinHeight").copied(),
        ],
        borders: Borders::current(state.borders, state.borders_override),
    }
}

/// One side effect a property's `didSet` runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Effect {
    /// `motionChanges.post(.speed)` (`Motion.speedDidChange`).
    MotionSpeed,
    /// `motionChanges.post(.reduceMotion)`.
    ReduceMotion,
    /// `DesignSettings.hoverCardsDidChange`.
    HoverCardsDidChange,
    /// `WindowMaterialView.inactiveDimDidChange`.
    InactiveDimDidChange,
    /// `BackdropImageStore.shared.desktop.tintEnabled = new`.
    DesktopTint,
    /// `BackdropImageStore.shared.light.enabled` and `desktop.lightingEnabled = new`.
    WallpaperLighting,
    /// `BackdropImageStore.shared.desktop.samplesForGroups = followsWallpaper`.
    SamplesForGroups,
    /// `PromptThemeFile.publish(..., enabled: themedPrompts)`.
    PublishPromptTheme,
    /// `ThemeScope.app.store.repaintAll()`.
    RepaintAll,
}

/// Swift's `!=` on the stored value: numbers by value (1 and 1.0 are one), the rest structurally.
fn differs(old: &Value, new: &Value) -> bool {
    match (old, new) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() != b.as_f64(),
        (Value::Object(a), Value::Object(b)) => {
            a.len() != b.len()
                || a.iter().any(|(k, v)| b.get(k).is_none_or(|w| differs(v, w)))
        }
        (Value::Array(a), Value::Array(b)) => {
            a.len() != b.len() || a.iter().zip(b).any(|(v, w)| differs(v, w))
        }
        _ => old != new,
    }
}

fn field<'a>(value: &'a Value, key: &str) -> &'a Value {
    value.get(key).unwrap_or(&Value::Null)
}

/// A set compares by members: `disabledAnimationCategories` is a `Set`.
fn set_differs(old: &Value, new: &Value) -> bool {
    let members = |v: &Value| -> Vec<String> {
        let mut m: Vec<String> = v
            .as_array()
            .map(|a| a.iter().map(Value::to_string).collect())
            .unwrap_or_default();
        m.sort();
        m.dedup();
        m
    };
    members(old) != members(new)
}

/// What setting `key` from `old` to `new` fires, in the `didSet`'s order (DesignSettings.swift).
/// `state` carries the other property a rule reads (`terminalFontFamily` with
/// `terminalConfigFontFamily`). A key with no `didSet`, or an unchanged value, fires nothing.
pub fn change_effects(key: &str, old: &Value, new: &Value, state: &Value) -> Vec<Effect> {
    use Effect::*;
    let changed = differs(old, new);
    match key {
        // :144, :153
        "animationSpeed" | "animationsEnabled" if changed => vec![MotionSpeed],
        // :161 (a Set)
        "disabledAnimationCategories" if set_differs(old, new) => vec![MotionSpeed],
        // :174
        "inactiveWindowDim" if changed => vec![InactiveDimDidChange],
        // :192
        "wallpaperTint" if changed => vec![DesktopTint],
        // :201
        "wallpaperLighting" if changed => vec![WallpaperLighting],
        // :215, :387, :392, :466, :471, :481, :486, :495
        "agentSignature" | "terminalConfigFontFamilies" | "themeSlots" | "titleAreaContrast"
        | "titleAreaTone" | "cornerFlush" | "tabShape" | "gooeyTabs"
            if changed =>
        {
            vec![RepaintAll]
        }
        // :252-257: only the painted keys repaint.
        "overrides" => {
            let painted = ["toolbarButtonActiveFill", "headerDivider"];
            if painted.iter().any(|k| differs(field(old, k), field(new, k))) {
                vec![RepaintAll]
            } else {
                vec![]
            }
        }
        // :277-282: the Wallpaper and Pictorial palettes need the desktop picture.
        "sidebarSections" => {
            let follows = |v: &Value| {
                field(field(v, "groupPalette"), "followsWallpaper").as_bool().unwrap_or(false)
            };
            if follows(old) != follows(new) { vec![SamplesForGroups] } else { vec![] }
        }
        // :295
        "hoverCardsEnabled" if changed => vec![HoverCardsDidChange],
        // :307-314
        "calmMode" if changed => vec![MotionSpeed, ReduceMotion, HoverCardsDidChange, RepaintAll],
        // :377-384, :403: the effective face before against after.
        "terminalFontFamily" => {
            let config = field(state, "terminalConfigFontFamily");
            let before = if old.is_null() { config } else { old };
            let after = if new.is_null() { config } else { new };
            if before != after { vec![RepaintAll] } else { vec![] }
        }
        "terminalConfigFontFamily" => {
            let font = field(state, "terminalFontFamily");
            let before = if font.is_null() { old } else { font };
            let after = if font.is_null() { new } else { font };
            if before != after { vec![RepaintAll] } else { vec![] }
        }
        // :431-440
        "experiments" if changed => {
            let mut out = vec![];
            if field(old, "themedPrompts") != field(new, "themedPrompts") {
                out.push(PublishPromptTheme);
            }
            out.push(RepaintAll);
            out
        }
        _ => vec![],
    }
}

/// `MetricTunable.value` (MetricTunables.swift:23): the Debug Settings override, else
/// `Metrics.pick` at the live density and overrides, times the interface scale.
pub fn metric_value(
    metric: &super::tunables::MetricTunable,
    tokens: &DensityTokens,
    live: &super::tunables::Live,
    debug_override: Option<f64>,
    interface_scale: f64,
) -> f64 {
    crate::tokens::metrics::scale(
        debug_override.unwrap_or_else(|| metric.default_value(tokens, live)),
        interface_scale,
    )
}

/// `MetricTunable.explicitValue` (MetricTunables.swift:27-30): the Debug Settings override, else
/// the `appearance.metrics.*` override (`key`), else the density's own `tokens[name]`, scaled;
/// none when the metric follows the density's compact and comfortable pair.
pub fn metric_explicit_value(
    metric: &super::tunables::MetricTunable,
    tokens: &DensityTokens,
    live: &super::tunables::Live,
    debug_override: Option<f64>,
    interface_scale: f64,
) -> Option<f64> {
    debug_override
        .or_else(|| metric.key.and_then(|k| live.overrides.get(k).copied()))
        .or_else(|| tokens.token(metric.name))
        .map(|v| crate::tokens::metrics::scale(v, interface_scale))
}
