//! The window's and panes' backdrop plans (Swift `WindowBackdrop`, `WindowBackdrop+Current`,
//! `PaneBackdropPlan`, `PaneBackdropState`, `BackdropPin`, `TerminalBackgroundImage`): which
//! material the window takes for its opacity and blur, and what each pane draws under itself.

use crate::ops::{OpError, OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The art's opacity under Window Glass (`windowGlassArtOpacity`).
pub const WINDOW_GLASS_ART_OPACITY: f64 = 0.85;
/// The blur a glass setting takes where Liquid Glass is missing (`glassFallbackBlurRadius`).
pub const GLASS_FALLBACK_BLUR_RADIUS: i64 = 20;
/// The most a workspace tint covers the art (`maximumWorkspaceTint`).
pub const MAXIMUM_WORKSPACE_TINT: f64 = 1.0;
/// The window's own background alpha, so it still takes clicks (`windowBackgroundAlpha`).
pub const WINDOW_BACKGROUND_ALPHA: f64 = 0.001;
/// A pane's marker tint alpha (`PaneBackdropPlan.markerTintAlpha`).
pub const MARKER_TINT_ALPHA: f64 = 0.12;

/// `WindowMaterial`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Material {
    Opaque,
    Translucent,
    Frosted,
    GlassClear,
    GlassRegular,
}

/// A window's backdrop (`WindowBackdrop`): `selection` is the picture's id.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Backdrop {
    pub material: Material,
    pub tint_opacity: f64,
    #[serde(default)]
    pub art: Option<String>,
    #[serde(default)]
    pub selection: Option<String>,
    #[serde(default)]
    pub art_blur_radius: i64,
    #[serde(default = "one")]
    pub art_opacity: f64,
    #[serde(default)]
    pub window_blur_radius: i64,
}

fn one() -> f64 {
    1.0
}

/// Swift `max(_:_:)`: `y >= x ? y : x` (a NaN `x` stays).
fn swift_max(x: f64, y: f64) -> f64 {
    if y >= x { y } else { x }
}

/// Swift `min(_:_:)`: `y < x ? y : x` (a NaN `x` stays).
fn swift_min(x: f64, y: f64) -> f64 {
    if y < x { y } else { x }
}

/// `min(max(value, 0), 1)`.
fn clamp01(value: f64) -> f64 {
    swift_min(swift_max(value, 0.0), 1.0)
}

impl Backdrop {
    /// `init(backgroundOpacity:backgroundBlur:reduceTransparency:liquidGlass:)`.
    pub fn new(
        background_opacity: f64,
        background_blur: i64,
        reduce_transparency: bool,
        liquid_glass: bool,
    ) -> Self {
        let opacity = clamp01(background_opacity);
        let blur = if background_blur < 0 && !liquid_glass {
            GLASS_FALLBACK_BLUR_RADIUS
        } else {
            background_blur
        };
        let material = if reduce_transparency {
            Material::Opaque
        } else if blur == -2 {
            Material::GlassClear
        } else if blur < 0 {
            Material::GlassRegular
        } else if opacity < 1.0 {
            if blur > 0 { Material::Frosted } else { Material::Translucent }
        } else {
            Material::Opaque
        };
        Self {
            material,
            tint_opacity: if material == Material::Opaque { 1.0 } else { opacity },
            art: None,
            selection: None,
            art_blur_radius: 0,
            art_opacity: 1.0,
            window_blur_radius: if material == Material::Frosted { blur } else { 0 },
        }
    }

    /// `init(_ tokens:reduceTransparency:art:selection:...tintOpacity:)`: `selection` falls back
    /// to `art`'s id.
    pub fn themed(
        tokens: &Tokens,
        art: Option<String>,
        selection: Option<String>,
        workspace_tint: Option<f64>,
    ) -> Self {
        let selection = selection.or_else(|| art.clone());
        let opacity = match (selection.is_some(), workspace_tint) {
            (true, Some(tint)) => swift_min(swift_max(tint, 0.0), MAXIMUM_WORKSPACE_TINT),
            (false, _) => tokens.background_opacity,
            (true, None) if tokens.background_opacity < 1.0 => tokens.background_opacity,
            (true, None) => tokens.wallpaper_tint_opacity,
        };
        let mut backdrop = Self::new(
            opacity,
            tokens.background_blur,
            tokens.reduce_transparency,
            tokens.liquid_glass,
        );
        let window_glass =
            selection.is_some() && !backdrop.is_opaque() && tokens.background_blur == -2;
        if window_glass {
            backdrop.art_opacity = WINDOW_GLASS_ART_OPACITY;
        }
        if selection.is_some() && backdrop.material == Material::Frosted {
            backdrop.art_blur_radius = backdrop.window_blur_radius;
        }
        backdrop.art = art;
        backdrop.selection = selection;
        backdrop
    }

    /// `isOpaque`.
    pub fn is_opaque(&self) -> bool {
        self.material == Material::Opaque
    }

    /// `hidesWhatIsBehind`: art over a see-through window at Window Glass opacity or more.
    pub fn hides_what_is_behind(&self) -> bool {
        self.selection.is_some()
            && !self.is_opaque()
            && self.art_opacity >= WINDOW_GLASS_ART_OPACITY
    }

    /// `panesPaintBackground`.
    pub fn panes_paint_background(&self) -> bool {
        self.is_opaque()
    }

    fn describe(&self) -> Value {
        let mut value = serde_json::to_value(self).unwrap_or(Value::Null);
        if let Value::Object(map) = &mut value {
            map.insert("isOpaque".into(), self.is_opaque().into());
            map.insert("hidesWhatIsBehind".into(), self.hides_what_is_behind().into());
            map.insert("panesPaintBackground".into(), self.panes_paint_background().into());
            map.insert("windowBackgroundAlpha".into(), WINDOW_BACKGROUND_ALPHA.into());
        }
        value
    }
}

/// What the token init reads of `ThemeTokens` and the system.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Tokens {
    pub background_opacity: f64,
    pub background_blur: i64,
    #[serde(default = "one")]
    pub wallpaper_tint_opacity: f64,
    #[serde(default)]
    pub reduce_transparency: bool,
    /// `Glass.isLiquidGlassAvailable`.
    #[serde(default = "yes")]
    pub liquid_glass: bool,
}

fn yes() -> bool {
    true
}

/// `ThemeScope.shownWindowOpacity`: the input opacity with no picture or an opaque window, else
/// the backdrop's tint.
pub fn shown_window_opacity(input_opacity: f64, backdrop: Option<&Backdrop>) -> f64 {
    match backdrop {
        Some(b) if b.selection.is_some() && !b.is_opaque() => b.tint_opacity,
        _ => input_opacity,
    }
}

/// `BackdropPin`: a pane's own background.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind", content = "id")]
pub enum Pin {
    #[default]
    Inherit,
    None,
    /// A picture's id.
    Selection(String),
}

/// `PaneBackgroundMode`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Mode {
    #[default]
    Shared,
    PerPane,
}

/// `PaneBackdropPlan`: `tint` is the pane's `PaneTint` as the app sends it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PanePlan {
    pub art: Option<Backdrop>,
    pub cover: bool,
    pub tint: Option<Value>,
    pub tint_alpha: f64,
}

impl PanePlan {
    /// `needsView`.
    pub fn needs_view(&self) -> bool {
        self.art.is_some() || self.cover || self.tint.is_some()
    }
}

/// `PaneBackdropPlan.resolve(mode:own:tint:backdrop:inheritedHasArt:themeArt:)`.
pub fn pane_plan(
    mode: Mode,
    own: &Pin,
    tint: Option<Value>,
    backdrop: &Backdrop,
    inherited_has_art: bool,
    theme_art: Option<&str>,
) -> PanePlan {
    if *own == Pin::Inherit
        && let Some(theme_art) = theme_art
    {
        let mut themed = backdrop.clone();
        themed.art = None;
        themed.selection = Some(theme_art.to_string());
        return pane_plan(Mode::PerPane, own, tint, &themed, inherited_has_art, None);
    }
    let mut plan = PanePlan { art: None, cover: false, tint, tint_alpha: MARKER_TINT_ALPHA };
    let owns_pick = *own != Pin::Inherit;
    if backdrop.selection.is_some() && !backdrop.is_opaque() && (mode == Mode::PerPane || owns_pick)
    {
        let mut art = backdrop.clone();
        art.material = Material::Translucent;
        plan.art = Some(art);
    } else if (*own == Pin::None || backdrop.is_opaque()) && inherited_has_art {
        plan.cover = true;
    }
    plan
}

/// `PaneBackdropState.hasOwnValues`.
pub fn has_own_values(pin: &Pin, tint: Option<&Value>, glass: Option<f64>) -> bool {
    *pin != Pin::Inherit || tint.is_some() || glass.is_some()
}

/// `TerminalBackgroundImage`'s opacity, clamped to 0...1.
pub fn terminal_image_opacity(opacity: f64) -> f64 {
    clamp01(opacity)
}

/// Runs the plan ops: `windowBackdrop` (`{backgroundOpacity, backgroundBlur,
/// reduceTransparency?, liquidGlass?}`, or with `tokens` the token init: `{tokens, art?,
/// selection?, tintOpacity?}`), `shownWindowOpacity` (`{inputOpacity, backdrop?}`), `panePlan`
/// (`{mode, own, tint?, backdrop, inheritedHasArt, themeArt?}`), `paneHasOwnValues` (`{pin,
/// tint?, glass?}`), `terminalImageOpacity` (`{opacity}`).
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "windowBackdrop" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct R {
                tokens: Option<Tokens>,
                art: Option<String>,
                selection: Option<String>,
                tint_opacity: Option<f64>,
                background_opacity: Option<f64>,
                background_blur: Option<i64>,
                #[serde(default)]
                reduce_transparency: bool,
                #[serde(default = "yes")]
                liquid_glass: bool,
            }
            let r: R = parse(request)?;
            let backdrop = match r.tokens {
                Some(tokens) => Backdrop::themed(&tokens, r.art, r.selection, r.tint_opacity),
                None => Backdrop::new(
                    r.background_opacity
                        .ok_or_else(|| OpError::Invalid("missing backgroundOpacity".into()))?,
                    r.background_blur.unwrap_or(0),
                    r.reduce_transparency,
                    r.liquid_glass,
                ),
            };
            reply(&backdrop.describe())
        }
        "shownWindowOpacity" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct R {
                input_opacity: f64,
                backdrop: Option<Backdrop>,
            }
            let r: R = parse(request)?;
            reply(&shown_window_opacity(r.input_opacity, r.backdrop.as_ref()))
        }
        "panePlan" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct R {
                #[serde(default)]
                mode: Mode,
                #[serde(default)]
                own: Pin,
                tint: Option<Value>,
                backdrop: Backdrop,
                #[serde(default)]
                inherited_has_art: bool,
                theme_art: Option<String>,
            }
            let r: R = parse(request)?;
            let plan = pane_plan(
                r.mode,
                &r.own,
                r.tint,
                &r.backdrop,
                r.inherited_has_art,
                r.theme_art.as_deref(),
            );
            reply(&json!({
                "art": plan.art.as_ref().map(Backdrop::describe),
                "cover": plan.cover,
                "tint": plan.tint,
                "tintAlpha": plan.tint_alpha,
                "needsView": plan.needs_view(),
            }))
        }
        "paneHasOwnValues" => {
            #[derive(Deserialize)]
            struct R {
                #[serde(default)]
                pin: Pin,
                tint: Option<Value>,
                glass: Option<f64>,
            }
            let r: R = parse(request)?;
            reply(&has_own_values(&r.pin, r.tint.as_ref(), r.glass))
        }
        "terminalImageOpacity" => {
            #[derive(Deserialize)]
            struct R {
                opacity: f64,
            }
            let r: R = parse(request)?;
            reply(&terminal_image_opacity(r.opacity))
        }
        _ => Err(OpError::Unknown),
    }
}
