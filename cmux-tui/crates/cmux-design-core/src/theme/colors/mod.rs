//! Colours and looks drawn from a theme: CmuxNextDesign's MachineColor.swift,
//! MachineColorOverrides.swift, AgentPresenceColor.swift, AgentIdentityTone.swift,
//! CardMaterial.swift, AttentionHighlightLook.swift, OverlayMaterial.swift (`select`),
//! GlassLens/GlassLensMode.swift and GlassLens/GlassBackdropPayload.swift. Pinned by
//! `tests/theme_scope.rs`.

pub mod card;
pub mod looks;
pub mod machine;
pub mod payload;

pub use card::*;
pub use looks::*;
pub use machine::*;
pub use payload::*;

use crate::ops::{OpError, OpResult, parse, reply};
use crate::tokens::color::{Color, Rgb};
use crate::tokens::themes::WireTokens;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// The grounds a machine's text fits on.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
enum Grounds {
    /// `MachineColor.rowGrounds`.
    Row,
    /// `pickedCardTextColor`'s.
    Card {
        lift: f64,
        #[serde(default = "default_minimum_opacity")]
        minimum_opacity: f64,
    },
    /// These colours.
    Colors { colors: Vec<Color> },
}

fn default_minimum_opacity() -> f64 {
    DEFAULT_MINIMUM_OPACITY
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MachineRequest {
    name: String,
    #[serde(default)]
    tokens: WireTokens,
    #[serde(default)]
    machine_colors: BTreeMap<String, String>,
    #[serde(default)]
    grounds: Option<Grounds>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EntriesRequest {
    #[serde(default)]
    entries: BTreeMap<String, String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PresenceRequest {
    key: String,
    #[serde(default)]
    tokens: WireTokens,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FillRequest {
    fill: Color,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ToneRequest {
    #[serde(default)]
    tone: Option<i64>,
    #[serde(default)]
    tokens: WireTokens,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredRequest {
    #[serde(default)]
    stored: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CardRequest {
    /// From a theme: its overlay fill at `lift`, its primary and secondary text.
    #[serde(default)]
    tokens: Option<WireTokens>,
    #[serde(default)]
    lift: f64,
    #[serde(default)]
    fill: Option<Color>,
    #[serde(default)]
    inks: Vec<Color>,
    #[serde(default)]
    is_dark: bool,
    #[serde(default = "default_minimum_opacity")]
    minimum_opacity: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OverlayRequest {
    liquid_glass_available: bool,
    #[serde(default)]
    reduce_transparency_override: Option<bool>,
    #[serde(default)]
    system_reduce_transparency: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LensRequest {
    #[serde(default)]
    stored: Option<String>,
    #[serde(default)]
    reduce_transparency: bool,
    #[serde(default)]
    low_power_mode: bool,
    #[serde(default = "yes")]
    liquid_glass: bool,
}

fn yes() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PayloadRequest {
    payload: GlassBackdropPayload,
    #[serde(default)]
    sent: Option<GlassBackdropPayload>,
    #[serde(default)]
    image: Option<String>,
}

fn color(c: Rgb) -> Color {
    c.into()
}

/// Runs `theme.NAME` for the colour ops; others are `Unknown`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "machine_color" => {
            let r: MachineRequest = parse(request)?;
            let tokens = r.tokens.tokens();
            let overrides = MachineColorOverrides::new(&r.machine_colors);
            let key = machine_key(&r.name);
            let grounds = r.grounds.map(|g| match g {
                Grounds::Row => row_grounds(&tokens),
                Grounds::Card { lift, minimum_opacity } => {
                    card_grounds(&tokens, lift, minimum_opacity)
                }
                Grounds::Colors { colors } => colors.into_iter().map(Rgb::from).collect(),
            });
            let text = grounds.map(|g| color(machine_text_rgb(&r.name, &tokens, &overrides, &g)));
            Ok(json!({
                "key": key,
                "rgb": color(machine_rgb(&r.name, &tokens, &overrides)),
                "picked": overrides.rgb(&key, &tokens).map(color),
                "text": text,
            }))
        }
        "machine_overrides" => {
            let r: EntriesRequest = parse(request)?;
            reply(&MachineColorOverrides::new(&r.entries))
        }
        "agent_presence" => {
            let r: PresenceRequest = parse(request)?;
            let tokens = r.tokens.tokens();
            let group = presence_color(&r.key);
            let rgb = presence_rgb_of(group, &tokens);
            Ok(json!({
                "index": presence_index(&r.key, PRESENCE_ORDER.len()),
                "color": group,
                "rgb": color(rgb),
                "ink": color(ink_on(rgb)),
            }))
        }
        "group_ink" => {
            let r: FillRequest = parse(request)?;
            reply(&color(ink_on(r.fill.into())))
        }
        "agent_tone" => {
            let r: ToneRequest = parse(request)?;
            let t = r.tokens.tokens();
            Ok(json!({
                "valid": tone_valid(r.tone),
                "rgb": tone_rgb(r.tone, t.is_dark, &t.ansi, t.text_primary).map(color),
            }))
        }
        "attention_look" => {
            let r: StoredRequest = parse(request)?;
            let look = AttentionHighlightLook::from_stored(r.stored.as_deref());
            Ok(json!({
                "look": look,
                "title": look.title(),
                "opacities": look.opacities(),
                "key": AttentionHighlightLook::TUNABLE_KEY,
                "options": AttentionHighlightLook::ALL.map(|l| json!({"value": l.raw(), "title": l.title()})),
            }))
        }
        "card_material" => {
            let r: CardRequest = parse(request)?;
            let card = match (&r.tokens, r.fill) {
                (Some(tokens), _) => {
                    CardMaterial::for_tokens(&tokens.tokens(), r.lift, r.minimum_opacity)
                }
                (None, Some(fill)) => {
                    let inks: Vec<Rgb> = r.inks.iter().map(|c| Rgb::from(*c)).collect();
                    CardMaterial::new(fill.into(), &inks, r.minimum_opacity, r.is_dark)
                }
                (None, None) => {
                    return Err(OpError::Invalid("card_material needs tokens or a fill".into()));
                }
            };
            Ok(json!({
                "fill": color(card.fill),
                "opacity": card.opacity,
                "rim": color(card.rim),
                "tint": color(card.tint()),
            }))
        }
        "overlay_material" => {
            let r: OverlayRequest = parse(request)?;
            let reduce = OverlayMaterial::reduce_transparency(
                r.reduce_transparency_override,
                r.system_reduce_transparency,
            );
            reply(&OverlayMaterial::select(r.liquid_glass_available, reduce))
        }
        "glass_lens_mode" => {
            let r: LensRequest = parse(request)?;
            let chosen = GlassLensMode::from_stored(r.stored.as_deref());
            let current = GlassLensMode::current(
                r.stored.as_deref(),
                r.reduce_transparency,
                r.low_power_mode,
                r.liquid_glass,
            );
            Ok(json!({
                "chosen": chosen,
                "current": current,
                "title": chosen.title(),
                "refracts": current.refracts(),
                "lensToggled": chosen.lens_toggled(),
                "toggledStored": chosen.lens_toggled().stored_choice(),
                "key": GlassLensMode::TUNABLE_KEY,
                "options": GlassLensMode::ALL.map(|m| json!({"value": m.raw(), "title": m.title()})),
            }))
        }
        "glass_payload" => {
            let r: PayloadRequest = parse(request)?;
            let fields = r.payload.changes(r.sent.as_ref(), r.image.as_deref());
            let script = fields.as_ref().map(GlassBackdropPayload::script);
            Ok(json!({ "fields": fields, "script": script }))
        }
        _ => Err(OpError::Unknown),
    }
}
