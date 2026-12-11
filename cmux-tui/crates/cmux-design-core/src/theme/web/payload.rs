//! The payload `window.cmuxTheme.apply` takes (Windows/WebTheme.swift 243-259 and 296-313): the
//! variables, the color scheme, the terminal colors, and the page attributes, written as
//! `JSONSerialization` with `.sortedKeys` writes it.

use super::css::{self, hex};
use super::vars::{self, WebResolved, WebTokens};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// `WebTheme.Terminal` (WebTheme.swift 86-116): the terminal colors a page highlights code with.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Terminal {
    #[serde(rename = "type")]
    pub kind: String,
    pub background: String,
    pub foreground: String,
    pub palette: BTreeMap<String, String>,
    pub selection_background: String,
    pub font_family: Option<String>,
    pub fallback_families: Vec<String>,
}

impl Terminal {
    /// `Terminal.init` (WebTheme.swift 101-109): `dark` or `light`, the surface and text as hex,
    /// the first 16 ANSI colors keyed `"0"`...`"15"`.
    pub fn new(
        tokens: &WebTokens,
        font_family: Option<String>,
        fallback_families: Vec<String>,
    ) -> Self {
        Terminal {
            kind: if tokens.is_dark { "dark" } else { "light" }.to_string(),
            background: hex(tokens.surface_background),
            foreground: hex(tokens.text_primary),
            palette: tokens
                .ansi
                .iter()
                .take(16)
                .enumerate()
                .map(|(i, c)| (i.to_string(), hex(*c)))
                .collect(),
            selection_background: hex(tokens.text_selection),
            font_family,
            fallback_families,
        }
    }

    /// `Terminal.json` (WebTheme.swift 111-115).
    fn json(&self) -> Json {
        Json::Object(BTreeMap::from([
            ("type".into(), Json::from(&self.kind)),
            ("background".into(), Json::from(&self.background)),
            ("foreground".into(), Json::from(&self.foreground)),
            ("palette".into(), Json::strings(&self.palette)),
            ("selectionBackground".into(), Json::from(&self.selection_background)),
            ("fontFamily".into(), self.font_family.as_ref().map_or(Json::Null, Json::from)),
            (
                "fallbackFamilies".into(),
                Json::Array(self.fallback_families.iter().map(Json::from).collect()),
            ),
        ]))
    }
}

/// `ColorTransition.current` as the page reads it: `{duration, easing, space}`.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Transition {
    pub duration: String,
    pub easing: String,
    pub space: String,
}

/// The settings `WebTheme.init` reads besides the variables' (each names its Swift).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebSettings {
    /// `scrollers ?? SystemScrollers.pageValue`: `overlay` or `legacy`.
    pub scrollers: String,
    /// `ColorTransition.current`.
    #[serde(default)]
    pub transition: Transition,
    /// `DesignSettings.shared.effectiveTerminalFontFamily`.
    #[serde(default)]
    pub terminal_font_family: Option<String>,
    /// `DesignSettings.shared.terminalConfigFontFamilies`.
    #[serde(default)]
    pub terminal_fallback_families: Vec<String>,
    /// `Motion.indicators.animatesLoops`.
    #[serde(default = "yes")]
    pub indicators_animate_loops: bool,
    /// `DesignSettings.shared.statusIndicator.animation == .static`.
    #[serde(default)]
    pub status_indicator_static: bool,
    /// `StatusWorkingLook.tunable.value.rawValue`.
    pub working_look: String,
    /// `Motion.web.policy.categoryAnimates`.
    #[serde(default = "yes")]
    pub web_animates: bool,
    /// `Motion.web.policy.reduceMotion`.
    #[serde(default)]
    pub reduce_motion: bool,
    /// `DesignSettings.shared.liquidGlass`.
    #[serde(default)]
    pub liquid_glass: bool,
    /// `(glass ?? .current).rawValue`: `lens`, `plain`, `spectrum` or `engine`.
    #[serde(default = "lens")]
    pub glass_mode: String,
    /// `DesignSettings.shared.previousGlass`.
    #[serde(default)]
    pub previous_glass: bool,
    /// `ThemeDecorations.current.payload` (the `theme.decorations` op).
    #[serde(default)]
    pub decorations: BTreeMap<String, String>,
    /// `DesignSettings.shared.themeSlots`.
    #[serde(default)]
    pub slots: BTreeMap<String, String>,
    /// `DesignSettings.shared.fontSmoothing.rawValue`: `auto`, `antialiased` or `subpixel`.
    #[serde(default = "auto")]
    pub font_smoothing: String,
    /// `ProcessFontSmoothing.chrome.smoothsStems`.
    #[serde(default)]
    pub native_smooths_stems: bool,
    /// `BackdropImageStore.shared.light.pageStyle != nil`.
    #[serde(default)]
    pub wallpaper_light: bool,
    /// `DesignSettings.shared.experiments`.
    #[serde(default)]
    pub experiments: BTreeMap<String, bool>,
    /// `DesignSettings.shared.appFont`.
    #[serde(default)]
    pub app_font: Option<String>,
}

fn yes() -> bool {
    true
}

fn lens() -> String {
    "lens".to_string()
}

fn auto() -> String {
    "auto".to_string()
}

/// `WebTheme` (WebTheme.swift 18-84): what a page is told.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebTheme {
    pub variables: BTreeMap<String, String>,
    pub color_scheme: String,
    pub scrollers: String,
    pub terminal: Terminal,
    pub status_indicators: String,
    pub working_look: String,
    pub motion: String,
    pub glass: String,
    pub glass_levels: String,
    pub font_smoothing: String,
    pub decorations: BTreeMap<String, String>,
    pub slots: BTreeMap<String, String>,
    pub wallpaper_light: bool,
    pub experiments: BTreeMap<String, bool>,
    pub app_font: String,
    pub transition: Transition,
}

impl WebTheme {
    /// `WebTheme.init` (WebTheme.swift 143-260).
    pub fn new(tokens: &WebTokens, resolved: &WebResolved, settings: &WebSettings) -> Self {
        WebTheme {
            variables: vars::variables(tokens, resolved),
            color_scheme: if tokens.is_dark { "dark" } else { "light" }.to_string(),
            scrollers: settings.scrollers.clone(),
            terminal: Terminal::new(
                tokens,
                settings.terminal_font_family.clone(),
                settings.terminal_fallback_families.clone(),
            ),
            status_indicators: css::status_indicators(
                settings.indicators_animate_loops,
                settings.status_indicator_static,
            )
            .to_string(),
            working_look: settings.working_look.clone(),
            motion: css::motion_value(settings.web_animates, settings.reduce_motion).to_string(),
            glass: css::glass_value(settings.liquid_glass, &settings.glass_mode),
            glass_levels: css::glass_levels(settings.previous_glass).to_string(),
            font_smoothing: css::page_smoothing(
                &settings.font_smoothing,
                settings.native_smooths_stems,
            ),
            decorations: settings.decorations.clone(),
            slots: settings.slots.clone(),
            wallpaper_light: settings.wallpaper_light,
            experiments: settings.experiments.clone(),
            app_font: css::app_font_stack(settings.app_font.as_deref()),
            transition: settings.transition.clone(),
        }
    }

    /// `WebTheme.payloadJSON` (WebTheme.swift 298-310): `decorations`, `slots`, `wallpaperLight`
    /// and `experiments` only when set.
    pub fn payload_json(&self) -> String {
        let mut object = BTreeMap::from([
            ("variables".to_string(), Json::strings(&self.variables)),
            ("colorScheme".into(), Json::from(&self.color_scheme)),
            ("scrollers".into(), Json::from(&self.scrollers)),
            ("terminal".into(), self.terminal.json()),
            (
                "transition".into(),
                Json::strings(&BTreeMap::from([
                    ("duration".to_string(), self.transition.duration.clone()),
                    ("easing".to_string(), self.transition.easing.clone()),
                    ("space".to_string(), self.transition.space.clone()),
                ])),
            ),
            ("statusIndicators".into(), Json::from(&self.status_indicators)),
            ("workingLook".into(), Json::from(&self.working_look)),
            ("motion".into(), Json::from(&self.motion)),
            ("glass".into(), Json::from(&self.glass)),
            ("glassLevels".into(), Json::from(&self.glass_levels)),
            ("fontSmoothing".into(), Json::from(&self.font_smoothing)),
            ("appFont".into(), Json::from(&self.app_font)),
        ]);
        if !self.decorations.is_empty() {
            object.insert("decorations".into(), Json::strings(&self.decorations));
        }
        if !self.slots.is_empty() {
            object.insert("slots".into(), Json::strings(&self.slots));
        }
        if self.wallpaper_light {
            object.insert("wallpaperLight".into(), Json::Bool(true));
        }
        if !self.experiments.is_empty() {
            let experiments =
                self.experiments.iter().map(|(k, v)| (k.clone(), Json::Bool(*v))).collect();
            object.insert("experiments".into(), Json::Object(experiments));
        }
        let mut out = String::new();
        Json::Object(object).write(&mut out);
        out
    }

    /// `WebTheme.applyScript` (WebTheme.swift 313).
    pub fn apply_script(&self) -> String {
        super::scripts::apply_script(&self.payload_json())
    }
}

/// The JSON values the payload holds.
enum Json {
    Null,
    Bool(bool),
    String(String),
    Array(Vec<Json>),
    Object(BTreeMap<String, Json>),
}

impl From<&String> for Json {
    fn from(value: &String) -> Self {
        Json::String(value.clone())
    }
}

impl Json {
    fn strings(map: &BTreeMap<String, String>) -> Json {
        Json::Object(map.iter().map(|(k, v)| (k.clone(), Json::from(v))).collect())
    }

    /// Foundation's writer: compact, keys sorted (a `BTreeMap` orders them by code point, which is
    /// `.sortedKeys`' order for the names a payload holds), `/` escaped.
    fn write(&self, out: &mut String) {
        match self {
            Json::Null => out.push_str("null"),
            Json::Bool(value) => out.push_str(if *value { "true" } else { "false" }),
            Json::String(value) => write_string(value, out),
            Json::Array(items) => {
                out.push('[');
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    item.write(out);
                }
                out.push(']');
            }
            Json::Object(entries) => {
                out.push('{');
                for (i, (key, value)) in entries.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    write_string(key, out);
                    out.push(':');
                    value.write(out);
                }
                out.push('}');
            }
        }
    }
}

/// A JSON string as `JSONSerialization` writes it: `\"`, `\\`, `\/`, the short escapes for
/// backspace, form feed, newline, return and tab, `\u00xx` for the other control characters,
/// everything else as it is.
pub fn write_string(value: &str, out: &mut String) {
    out.push('"');
    for c in value.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '/' => out.push_str("\\/"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0C}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

/// The inputs of `WebTheme.pushInputs` (WebTheme.swift 591-595), each as Swift holds it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PushInputs {
    /// `Borders.current.mode.rawValue`.
    pub borders: String,
    /// `design.fontSmoothing.rawValue`.
    pub font_smoothing: String,
    #[serde(default)]
    pub app_font: Option<String>,
    pub liquid_glass: bool,
    pub previous_glass: bool,
    /// `"\(design.menuLook)"`: the look's Swift description, as the app prints it.
    pub menu_look: String,
    pub divider_strength: f64,
    /// `design.effectiveTitleAreaTone.rawValue`.
    pub title_area_tone: String,
    pub title_area_contrast: f64,
    /// `Metrics.mainPaneChromeShade(isDark: false)` and `(isDark: true)`.
    pub light_chrome_shade: f64,
    pub dark_chrome_shade: f64,
}

/// `WebTheme.pushInputs`: the page inputs no theme change pushes, as strings the app compares.
pub fn push_inputs(inputs: &PushInputs) -> Vec<String> {
    vec![
        inputs.borders.clone(),
        inputs.font_smoothing.clone(),
        inputs.app_font.clone().unwrap_or_default(),
        inputs.liquid_glass.to_string(),
        inputs.previous_glass.to_string(),
        inputs.menu_look.clone(),
        css::swift_double(inputs.divider_strength),
        inputs.title_area_tone.clone(),
        css::swift_double(inputs.title_area_contrast),
        css::swift_double(inputs.light_chrome_shade),
        css::swift_double(inputs.dark_chrome_shade),
    ]
}
