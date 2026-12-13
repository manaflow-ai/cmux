//! The theme scope tree, the theme store and the appearance cascade: CmuxNextDesign's
//! ThemeScope.swift, ThemeStore.swift, AppearanceCascade.swift, AppearanceProperty.swift and
//! CmuxNextDesignTokens' AppearanceLevel.swift and PaneTint.swift. Pinned by
//! `tests/theme_scope.rs`.

pub mod cascade;
pub mod store;
pub mod tree;

pub use cascade::*;
pub use store::*;
pub use tree::*;

use crate::ops::{OpError, OpResult, parse, reply};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeMap;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CascadeResolveRequest {
    #[serde(default)]
    cascade: AppearanceCascade,
    property: AppearanceProperty,
    /// With a level: the value the levels above it give (`inherited(_:below:)`).
    #[serde(default)]
    below: Option<AppearanceLevel>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CascadeSetRequest {
    #[serde(default)]
    cascade: AppearanceCascade,
    property: AppearanceProperty,
    level: AppearanceLevel,
    /// None resets the value.
    #[serde(default)]
    value: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AcceptsRequest {
    property: AppearanceProperty,
    value: String,
    #[serde(default)]
    backdrop_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PropertyRequest {
    property: AppearanceProperty,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TextRequest {
    text: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BackdropIdRequest {
    id: String,
    #[serde(default)]
    backdrop_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScopeRequest {
    scopes: Vec<ScopeNode>,
    scope: usize,
    #[serde(default)]
    candidate: Option<usize>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PinRequest {
    pin: BackdropPin,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TintRequest {
    #[serde(default)]
    tint: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LevelRequest {
    level: ThemeLevel,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OverrideRequest {
    has_spec: bool,
    has_input: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AppearanceRequest {
    #[serde(default)]
    parent_is_dark: Option<bool>,
    is_dark: bool,
}

/// A store change (the `ThemeStore` methods).
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
enum StoreAction {
    Apply {
        input: WireInput,
    },
    SetAppTheme {
        #[serde(default)]
        input: Option<WireInput>,
    },
    ApplyBackground {
        opacity: f64,
        blur: i32,
    },
    SetAccent {
        accent: String,
    },
    SetSelection {
        selection: String,
    },
    SetAccentFollowsArt {
        follows: bool,
    },
    SetMachineColors {
        entries: BTreeMap<String, String>,
    },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoreRequest {
    #[serde(default)]
    store: WireStore,
    action: StoreAction,
}

fn invalid(what: String) -> OpError {
    OpError::Invalid(what)
}

/// Runs `theme.NAME` for the scope ops; others are `Unknown`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "cascade_resolve" => {
            let r: CascadeResolveRequest = parse(request)?;
            let resolved = match r.below {
                Some(level) => r.cascade.inherited(r.property, level),
                None => r.cascade.resolved(r.property),
            };
            reply(&resolved)
        }
        "cascade_set" => {
            let mut r: CascadeSetRequest = parse(request)?;
            match r.value {
                Some(value) => r.cascade.set(r.property, value, r.level),
                None => r.cascade.reset(r.property, r.level),
            }
            reply(&r.cascade)
        }
        "appearance_property" => {
            let r: PropertyRequest = parse(request)?;
            Ok(json!({
                "levels": r.property.levels(),
                "cursorStyles": CURSOR_STYLES,
                "materials": MATERIALS,
            }))
        }
        "appearance_accepts" => {
            let r: AcceptsRequest = parse(request)?;
            Ok(json!({ "accepts": r.property.accepts(&r.value, &r.backdrop_ids) }))
        }
        "appearance_level" => {
            let r: TextRequest = parse(request)?;
            reply(&AppearanceLevel::from_name(&r.text))
        }
        "pane_tint" => {
            let r: TextRequest = parse(request)?;
            reply(&PaneTint::parse(&r.text))
        }
        "backdrop_id" => {
            let r: BackdropIdRequest = parse(request)?;
            Ok(json!({ "valid": backdrop_selection_id(&r.id, &r.backdrop_ids) }))
        }
        "scope_resolve" | "scope_can_show" => {
            let r: ScopeRequest = parse(request)?;
            let tree = ScopeTree::new(&r.scopes)?;
            let in_range = |i: usize| {
                (i < r.scopes.len()).then_some(i).ok_or_else(|| invalid(format!("no scope {i}")))
            };
            let scope = in_range(r.scope)?;
            if name == "scope_resolve" {
                reply(&tree.resolve(scope))
            } else {
                let candidate = r.candidate.map(in_range).transpose()?;
                Ok(json!({ "canShow": tree.can_show(scope, candidate) }))
            }
        }
        "scope_pin" => {
            let r: PinRequest = parse(request)?;
            reply(&PinState::pin(&r.pin))
        }
        "scope_tint" => {
            let r: TintRequest = parse(request)?;
            Ok(json!({ "tint": clamp_tint(r.tint) }))
        }
        "scope_level" => {
            let r: LevelRequest = parse(request)?;
            reply(&ThemeLevel::for_new_scope(r.level))
        }
        "scope_set_override" => {
            let r: OverrideRequest = parse(request)?;
            let (has_spec, has_override_input) = set_override(r.has_spec, r.has_input);
            Ok(json!({ "hasSpec": has_spec, "hasOverrideInput": has_override_input }))
        }
        "scope_appearance" => {
            let r: AppearanceRequest = parse(request)?;
            Ok(json!({ "explicit": explicit_appearance(r.parent_is_dark, r.is_dark) }))
        }
        "store_step" => {
            let r: StoreRequest = parse(request)?;
            let mut store = r.store.store();
            let mut entries = r.store.machine_colors.clone();
            let changed = match r.action {
                StoreAction::Apply { input } => store.apply(input.input()),
                StoreAction::SetAppTheme { input } => store.set_app_theme(input.map(|i| i.input())),
                StoreAction::ApplyBackground { opacity, blur } => {
                    store.apply_background(opacity, blur)
                }
                StoreAction::SetAccent { accent } => {
                    let accent = cmux_theme_tokens::ThemeAccent::parse(&accent)
                        .ok_or_else(|| invalid(format!("unknown accent {accent:?}")))?;
                    store.set_accent(accent)
                }
                StoreAction::SetSelection { selection } => {
                    let selection = cmux_theme_tokens::ThemeSelection::ALL
                        .into_iter()
                        .find(|s| s.as_str() == selection)
                        .ok_or_else(|| invalid(format!("unknown selection {selection:?}")))?;
                    store.set_selection(selection)
                }
                StoreAction::SetAccentFollowsArt { follows } => {
                    store.set_accent_follows_art(follows)
                }
                StoreAction::SetMachineColors { entries: next } => {
                    let changed = store.set_machine_colors(
                        crate::theme::colors::machine::MachineColorOverrides::new(&next),
                    );
                    if changed {
                        entries = next;
                    }
                    changed
                }
            };
            let tokens = store.tokens();
            Ok(json!({
                "store": WireStore::from_store(&store, entries),
                "changed": changed,
                "isDark": tokens.is_dark,
            }))
        }
        _ => Err(OpError::Unknown),
    }
}
