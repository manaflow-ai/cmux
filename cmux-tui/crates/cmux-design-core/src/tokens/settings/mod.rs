//! Design settings (DesignSettings.swift): the metric override keys and their ranges, the
//! scalar defaults, the interface scale script, the chrome and metric tunables and the type scale.
//!
//! Ops (`tokens.NAME`): `settings_defaults`, `settings_metric_keys`, `settings_allowed_range`,
//! `settings_clamp`, `settings_clamped_ui_scale`, `settings_clamped_interface_scale`,
//! `settings_scale`, `settings_composer_script`, `settings_tunables`, `settings_tunable` (alias `tunable`),
//! `settings_metric_default`, `settings_resolve_glyph`, `settings_icon_families`,
//! `settings_updated_card_modes`, `settings_border_width`, `settings_type_scale`,
//! `settings_typography` (alias `type_scale`), `settings_format_g`, `settings_swift_double`,
//! `settings_density_family`, `settings_density_for_family`, `settings_available_densities`,
//! `settings_density_by_id`, `settings_derived`, `settings_borders`, `settings_change_effects`,
//! `settings_metric_value`.
//! Live values (density, overrides, zoom) come in the request.

pub mod defaults;
pub mod format;
pub mod keys;
pub mod live;
pub mod script;
pub mod tunables;
pub mod type_scale;

use crate::ops::{OpError, OpResult, parse, reply};
use crate::tokens::density::{DensityPreset, DensityTokens};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// A density by preset (`density`) or in full (`tokens`); neither is the default, Compact.
#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct DensityInput {
    #[serde(default)]
    density: Option<DensityPreset>,
    #[serde(default)]
    tokens: Option<DensityTokens>,
}

impl DensityInput {
    fn resolve(self) -> DensityTokens {
        match (self.tokens, self.density) {
            (Some(t), _) => DensityTokens::new(
                t.id,
                t.name,
                t.based_on,
                t.level,
                t.spacing,
                t.font_size,
                t.tokens,
            ),
            (None, Some(d)) => d.tokens().clone(),
            (None, None) => DensityPreset::Compact.tokens().clone(),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeyRequest {
    key: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClampRequest {
    key: String,
    #[serde(default)]
    value: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ValueRequest {
    value: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TunablesRequest {
    #[serde(flatten)]
    density: DensityInput,
    #[serde(flatten)]
    live: tunables::Live,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TunableRequest {
    key: String,
    #[serde(flatten)]
    density: DensityInput,
    #[serde(flatten)]
    live: tunables::Live,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GlyphRequest {
    #[serde(flatten)]
    density: DensityInput,
    compact: f64,
    comfortable: f64,
    #[serde(default)]
    token: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BorderWidthRequest {
    mode: String,
    width: f64,
}

fn one() -> f64 {
    1.0
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TypographyRequest {
    #[serde(flatten)]
    density: DensityInput,
    #[serde(default)]
    chrome_font_size: Option<f64>,
    #[serde(default)]
    tab_font_size: Option<f64>,
    /// The interface scale while Interface Size is on, else 1.
    #[serde(default = "one")]
    interface_scale: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MetricValueRequest {
    key: String,
    #[serde(flatten)]
    density: DensityInput,
    #[serde(flatten)]
    live: tunables::Live,
    #[serde(default, rename = "override")]
    debug_override: Option<f64>,
    #[serde(default = "one")]
    interface_scale: f64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct MetricValueReply {
    value: f64,
    explicit_value: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FamilyRequest {
    family: crate::tokens::density::tokens::Family,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CustomDensitiesRequest {
    #[serde(default)]
    id: Option<String>,
    #[serde(default)]
    custom_densities: Vec<DensityTokens>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BordersRequest {
    #[serde(default)]
    mode: live::BorderMode,
    #[serde(default, rename = "override")]
    debug_override: Option<live::BorderMode>,
    #[serde(default)]
    width: Option<f64>,
    #[serde(default)]
    alpha: Option<f64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct BordersReply {
    #[serde(flatten)]
    borders: live::Borders,
    width: Option<f64>,
    alpha: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChangeRequest {
    key: String,
    #[serde(default)]
    old: Value,
    #[serde(default)]
    new: Value,
    #[serde(default)]
    state: Value,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct MetricKeyReply {
    key: &'static str,
    range: (f64, f64),
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TypeScaleReply {
    font_stack: &'static str,
    sizes: [f64; 6],
    base: Vec<(&'static str, f64, f64)>,
    scene_styles: Vec<(&'static str, f64, &'static str)>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct IconFamilyReply {
    family: &'static str,
    title: &'static str,
    is_shipped: bool,
    overlay: Option<&'static str>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CardModeReply {
    mode: &'static str,
    title: &'static str,
    opens_beside: bool,
}

/// Runs `tokens.settings_*`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        // {} -> {name: default} (enum values are Swift case names)
        "settings_defaults" => {
            let map: Map<String, Value> =
                defaults::defaults().into_iter().map(|(k, v)| (k.to_string(), v)).collect();
            Ok(Value::Object(map))
        }
        "settings_metric_keys" => reply(
            &keys::METRIC_KEYS
                .iter()
                .map(|(key, lo, hi)| MetricKeyReply { key, range: (*lo, *hi) })
                .collect::<Vec<_>>(),
        ),
        "settings_allowed_range" => {
            let r: KeyRequest = parse(request)?;
            let range = keys::allowed_range(&r.key)
                .ok_or_else(|| OpError::Invalid(format!("unknown metric key {}", r.key)))?;
            reply(&range)
        }
        // {key, value?} -> the stored override (null clears)
        "settings_clamp" => {
            let r: ClampRequest = parse(request)?;
            if keys::allowed_range(&r.key).is_none() {
                return Err(OpError::Invalid(format!("unknown metric key {}", r.key)));
            }
            reply(&keys::clamp_override(&r.key, r.value))
        }
        "settings_clamped_ui_scale" => {
            let r: ValueRequest = parse(request)?;
            reply(&keys::clamped_ui_scale(r.value))
        }
        "settings_clamped_interface_scale" => {
            let r: ValueRequest = parse(request)?;
            reply(&keys::clamped_interface_scale(r.value))
        }
        // ScriptInputs -> interfaceScaleScript(pageZoom:)
        "settings_scale" => {
            let r: script::ScriptInputs = parse(request)?;
            reply(&script::interface_scale_script(&r))
        }
        "settings_composer_script" => {
            let r: script::ScriptInputs = parse(request)?;
            reply(&script::composer_script(&r))
        }
        // {density|tokens, overrides, compactTabs, tabIconEvenLeadingInset, codePanePadding} -> descriptors
        "settings_tunables" => {
            let r: TunablesRequest = parse(request)?;
            reply(&tunables::all(&r.density.resolve(), &r.live))
        }
        "settings_tunable" | "tunable" => {
            let r: TunableRequest = parse(request)?;
            let all = tunables::all(&r.density.resolve(), &r.live);
            let found = all.into_iter().find(|d| d.key == r.key);
            reply(&found.ok_or_else(|| OpError::Invalid(format!("unknown tunable {}", r.key)))?)
        }
        // {key: metric name, ...live} -> the metric's derived default
        "settings_metric_default" => {
            let r: TunableRequest = parse(request)?;
            let metric = tunables::METRICS
                .iter()
                .find(|m| m.name == r.key)
                .ok_or_else(|| OpError::Invalid(format!("unknown metric {}", r.key)))?;
            reply(&metric.default_value(&r.density.resolve(), &r.live))
        }
        "settings_resolve_glyph" => {
            let r: GlyphRequest = parse(request)?;
            let token = r.token.clone();
            reply(&tunables::resolve_glyph(
                &r.density.resolve(),
                r.compact,
                r.comfortable,
                token.as_deref(),
            ))
        }
        "settings_icon_families" => reply(
            &tunables::ICON_FAMILIES
                .iter()
                .map(|(family, title, shipped)| IconFamilyReply {
                    family,
                    title,
                    is_shipped: *shipped,
                    overlay: tunables::icon_family_overlay(family),
                })
                .collect::<Vec<_>>(),
        ),
        "settings_updated_card_modes" => reply(
            &tunables::UPDATED_CARD_PREVIEW_MODES
                .iter()
                .map(|(mode, title, beside)| CardModeReply { mode, title, opens_beside: *beside })
                .collect::<Vec<_>>(),
        ),
        "settings_border_width" => {
            let r: BorderWidthRequest = parse(request)?;
            reply(&tunables::border_width(&r.mode, r.width))
        }
        "settings_type_scale" => reply(&TypeScaleReply {
            font_stack: type_scale::FONT_STACK,
            sizes: type_scale::SIZES,
            base: type_scale::BASE.to_vec(),
            scene_styles: type_scale::SCENE_STYLES.to_vec(),
        }),
        "settings_typography" | "type_scale" => {
            let r: TypographyRequest = parse(request)?;
            let tokens = r.density.resolve();
            reply(&type_scale::typography(
                &tokens,
                r.chrome_font_size,
                r.tab_font_size,
                r.interface_scale,
            ))
        }
        "settings_format_g" => {
            let r: ValueRequest = parse(request)?;
            reply(&format::format_g(r.value))
        }
        "settings_swift_double" => {
            let r: ValueRequest = parse(request)?;
            reply(&format::swift_double(r.value))
        }
        // {density|tokens} -> "compact" | "comfortable"
        "settings_density_family" => {
            let r: DensityInput = parse(request)?;
            reply(&r.resolve().family())
        }
        // {family} -> the built-in the `density` setter picks
        "settings_density_for_family" => {
            let r: FamilyRequest = parse(request)?;
            reply(&live::preset_for_family(r.family).tokens())
        }
        "settings_available_densities" => {
            let r: CustomDensitiesRequest = parse(request)?;
            reply(&live::available_densities(&r.custom_densities))
        }
        // {id, customDensities} -> the density or null
        "settings_density_by_id" => {
            let r: CustomDensitiesRequest = parse(request)?;
            let id = r.id.ok_or_else(|| OpError::Invalid("id is required".into()))?;
            reply(&live::density_by_id(&id, &r.custom_densities))
        }
        // LiveState -> every effective value
        "settings_derived" => {
            let r: live::LiveState = parse(request)?;
            reply(&live::derive(&r))
        }
        // {mode, override?, width?, alpha?} -> {mode, drawsLines, width, alpha}
        "settings_borders" => {
            let r: BordersRequest = parse(request)?;
            let b = live::Borders::current(r.mode, r.debug_override);
            reply(&BordersReply {
                borders: b,
                width: r.width.map(|w| b.width(w)),
                alpha: r.alpha.map(|a| b.alpha(a)),
            })
        }
        // {key: metric name, density|tokens, ...live, override?, interfaceScale?} -> {value, explicitValue}
        "settings_metric_value" => {
            let r: MetricValueRequest = parse(request)?;
            let metric = tunables::METRICS
                .iter()
                .find(|m| m.name == r.key)
                .ok_or_else(|| OpError::Invalid(format!("unknown metric {}", r.key)))?;
            let tokens = r.density.resolve();
            reply(&MetricValueReply {
                value: live::metric_value(
                    metric,
                    &tokens,
                    &r.live,
                    r.debug_override,
                    r.interface_scale,
                ),
                explicit_value: live::metric_explicit_value(
                    metric,
                    &tokens,
                    &r.live,
                    r.debug_override,
                    r.interface_scale,
                ),
            })
        }
        // {key, old, new, state?} -> the didSet's effects, in order
        "settings_change_effects" => {
            let r: ChangeRequest = parse(request)?;
            reply(&live::change_effects(&r.key, &r.old, &r.new, &r.state))
        }
        _ => Err(OpError::Unknown),
    }
}
