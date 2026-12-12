//! The web theme (CmuxNextDesign Windows/WebTheme.swift and WebTheme+UserScripts.swift) and the
//! theme files it reads (ThemeDecorations, ThemeFlourishes, PromptThemeFile, ThemeFonts).
//!
//! Ops (`theme.NAME`, camelCase JSON in and out):
//! - `webVariables` `{tokens, resolved}`: the `--cmux-*` map.
//! - `webTheme` `{tokens, resolved, settings}`: `{theme, payloadJson, applyScript}`.
//! - `webPageBackground` `{tokens, resolved}`: the page background color.
//! - `webTerminal` `{tokens, fontFamily?, fallbackFamilies?}`.
//! - `webScripts` `{}`: `{bootstrapScript, userScripts}`; `webApplyScript` `{payloadJson}`.
//! - `webPushInputs` [`payload::PushInputs`]: the strings the app compares.
//! - `webCss` `{color}`: `{css, hex, rounded, alpha}`; `webPx` `{value}`.
//! - `webAppFontStack` `{family?}`, `webPageSmoothing` `{setting, nativeSmoothsStems}`,
//!   `webMotion` `{categoryAnimates, reduceMotion}`, `webGlass` `{liquidGlass, mode?,
//!   previousGlass, animatesLoops?, statusStatic?}`.
//! - `decorations` [`decorations::DecorationToggles`]: slot to name.
//! - `flourishes` `{isDark, glow?, tabClose?, paneArtCount?, index?}`.
//! - `promptFilePublish` [`files::PublishInputs`]: `skip`, `remove` or `write`.
//! - `fontsUse` `{registered, files}`: [`files::FontChange`].

pub mod css;
pub mod decorations;
pub mod files;
pub mod flourishes;
pub mod payload;
pub mod scripts;
pub mod vars;

use crate::menu::color::ThemeRgb;
use crate::ops::{OpError, OpResult, parse, reply};
use serde::Deserialize;
use serde_json::{Value, json};
use vars::{WebResolved, WebTokens};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VarsRequest {
    tokens: WebTokens,
    resolved: WebResolved,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ThemeRequest {
    tokens: WebTokens,
    resolved: WebResolved,
    settings: payload::WebSettings,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TerminalRequest {
    tokens: WebTokens,
    #[serde(default)]
    font_family: Option<String>,
    #[serde(default)]
    fallback_families: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApplyRequest {
    payload_json: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ColorRequest {
    color: ThemeRgb,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ValueRequest {
    value: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FontRequest {
    #[serde(default)]
    family: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SmoothingRequest {
    setting: String,
    #[serde(default)]
    native_smooths_stems: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MotionRequest {
    category_animates: bool,
    #[serde(default)]
    reduce_motion: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GlassRequest {
    #[serde(default)]
    liquid_glass: bool,
    #[serde(default)]
    mode: Option<String>,
    #[serde(default)]
    previous_glass: bool,
    #[serde(default = "yes")]
    animates_loops: bool,
    #[serde(default)]
    status_static: bool,
}

fn yes() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FlourishRequest {
    #[serde(default)]
    is_dark: bool,
    #[serde(default)]
    glow: Option<flourishes::Glow>,
    #[serde(default)]
    tab_close: flourishes::TabClose,
    #[serde(default)]
    pane_art_count: usize,
    #[serde(default)]
    index: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FontsRequest {
    #[serde(default)]
    registered: Vec<String>,
    #[serde(default)]
    files: Vec<String>,
}

/// Runs the `theme.*` ops this module owns.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "webVariables" => {
            let r: VarsRequest = parse(request)?;
            reply(&vars::variables(&r.tokens, &r.resolved))
        }
        "webTheme" => {
            let r: ThemeRequest = parse(request)?;
            let theme = payload::WebTheme::new(&r.tokens, &r.resolved, &r.settings);
            let payload_json = theme.payload_json();
            let apply_script = scripts::apply_script(&payload_json);
            Ok(json!({"theme": theme, "payloadJson": payload_json, "applyScript": apply_script}))
        }
        "webPageBackground" => {
            let r: VarsRequest = parse(request)?;
            reply(&vars::page_background(&r.tokens, &r.resolved))
        }
        "webTerminal" => {
            let r: TerminalRequest = parse(request)?;
            reply(&payload::Terminal::new(&r.tokens, r.font_family, r.fallback_families))
        }
        "webScripts" => Ok(json!({
            "bootstrapScript": scripts::BOOTSTRAP_SCRIPT,
            "userScripts": scripts::user_scripts(),
        })),
        "webApplyScript" => {
            let r: ApplyRequest = parse(request)?;
            reply(&scripts::apply_script(&r.payload_json))
        }
        "webPushInputs" => reply(&payload::push_inputs(&parse(request)?)),
        "webCss" => {
            let r: ColorRequest = parse(request)?;
            Ok(json!({
                "css": css::css(r.color),
                "hex": css::hex(r.color),
                "rounded": css::css_rounded(r.color),
                "alpha": css::css_alpha(r.color.alpha),
            }))
        }
        "webPx" => {
            let r: ValueRequest = parse(request)?;
            reply(&css::px(r.value))
        }
        "webAppFontStack" => {
            let r: FontRequest = parse(request)?;
            reply(&css::app_font_stack(r.family.as_deref()))
        }
        "webPageSmoothing" => {
            let r: SmoothingRequest = parse(request)?;
            reply(&css::page_smoothing(&r.setting, r.native_smooths_stems))
        }
        "webMotion" => {
            let r: MotionRequest = parse(request)?;
            reply(&css::motion_value(r.category_animates, r.reduce_motion))
        }
        "webGlass" => {
            let r: GlassRequest = parse(request)?;
            Ok(json!({
                "glass": css::glass_value(r.liquid_glass, r.mode.as_deref().unwrap_or("lens")),
                "glassLevels": css::glass_levels(r.previous_glass),
                "statusIndicators": css::status_indicators(r.animates_loops, r.status_static),
            }))
        }
        "decorations" => reply(&decorations::payload(&parse(request)?)),
        "flourishes" => {
            let r: FlourishRequest = parse(request)?;
            Ok(json!({
                "glowColor": r.glow.map(|g| g.color(r.is_dark)),
                "tabCloseTo": r.tab_close.to(r.is_dark),
                "tabCloseIsSet": r.tab_close.is_set(),
                "paneArtIndex": flourishes::pane_art_index(r.pane_art_count, r.index),
            }))
        }
        "promptFilePublish" => reply(&files::publish(&parse(request)?)),
        "fontsUse" => {
            let r: FontsRequest = parse(request)?;
            reply(&files::use_fonts(&r.registered, &r.files))
        }
        _ => Err(OpError::Unknown),
    }
}
