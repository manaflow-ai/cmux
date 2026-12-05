//! The `--cmux-*` variables (Windows/WebTheme.swift `init`, lines 143-242, and the helpers at
//! 123-130 and 557-583): every color a cmux web page reads, from the same tokens as the native
//! chrome.
//!
//! The inputs that other Swift types still answer (the window backdrop, the per-surface
//! backgrounds, the card and tooltip materials, the chrome shade, the sidebar row sizes, the app
//! theme's variables, the menu look and the wallpaper light) come in resolved; the choices and
//! the order they merge in are here.

use super::css::{css, px};
use crate::menu::color::ThemeRgb;
use crate::menu::material::{self, MaterialTokens};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// The `ThemeTokens` fields the web theme reads.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebTokens {
    #[serde(default)]
    pub is_dark: bool,
    pub window_background: ThemeRgb,
    pub surface_background: ThemeRgb,
    pub elevated_background: ThemeRgb,
    pub text_primary: ThemeRgb,
    pub text_secondary: ThemeRgb,
    pub text_tertiary: ThemeRgb,
    pub separator: ThemeRgb,
    pub hover_fill: ThemeRgb,
    pub pressed_fill: ThemeRgb,
    pub selection_fill: ThemeRgb,
    pub text_selection: ThemeRgb,
    pub caret: ThemeRgb,
    pub accent: ThemeRgb,
    pub on_accent: ThemeRgb,
    pub lit_glyph: ThemeRgb,
    pub scrim: ThemeRgb,
    pub glass_tint: ThemeRgb,
    /// ANSI 0...15 (more are ignored).
    #[serde(default)]
    pub ansi: Vec<ThemeRgb>,
}

impl WebTokens {
    /// The fields `GlassMenuMaterial.webClear(for:)` reads.
    pub fn material(&self) -> MaterialTokens {
        MaterialTokens {
            window_background: self.window_background,
            surface_background: self.surface_background,
            text_primary: self.text_primary,
            text_secondary: self.text_secondary,
            glass_tint: self.glass_tint,
            is_dark: self.is_dark,
        }
    }
}

/// `appearance.surfaces.splitDivider` (SurfaceBackgrounds.swift 125-130): a color, an opacity, or
/// both.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DividerOverride {
    #[serde(default)]
    pub color: Option<ThemeRgb>,
    #[serde(default)]
    pub opacity: Option<f64>,
}

impl DividerOverride {
    /// `SurfaceBackgrounds.dividerLine(base:)`: the override's color (else `base`), its alpha
    /// times the override's opacity when it sets one.
    pub fn line(&self, base: ThemeRgb) -> ThemeRgb {
        let Some(opacity) = self.opacity else {
            return self.color.unwrap_or(base);
        };
        let color = self.color.unwrap_or_else(|| base.with_alpha(1.0));
        color.with_alpha(color.alpha * opacity)
    }
}

/// What the Swift side resolves for the variables (each field names the Swift it stands for).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebResolved {
    /// `WindowBackdrop.current(tokens, reduceTransparency:).panesPaintBackground`.
    pub page_opaque: bool,
    /// `WindowBackdrop.current(tokens, reduceTransparency:).hidesWhatIsBehind`.
    pub hides_what_is_behind: bool,
    /// `WindowBackdrop.currentTint(tokens)`.
    pub window_tint: f64,
    /// `backgrounds.fill(for: surface, tokens:, windowTint:)`; nil without a surface or override.
    #[serde(default)]
    pub surface_fill: Option<ThemeRgb>,
    /// `backgrounds.opaqueFill(for: surface, tokens:, base: surface.withAlpha(1), windowTint:)`;
    /// nil without a surface.
    #[serde(default)]
    pub surface_opaque_fill: Option<ThemeRgb>,
    /// `backgrounds.fill(for: .sidebar, tokens:, windowTint:)`.
    #[serde(default)]
    pub sidebar_fill: Option<ThemeRgb>,
    /// `backgrounds.overrides[.splitDivider]`.
    #[serde(default)]
    pub split_divider: Option<DividerOverride>,
    /// `tokens.opaqueOverlayFill(lift: ChromeTunables.opaqueOverlayLift.value)`.
    pub popup_surface: ThemeRgb,
    /// `TooltipSurface(tokens, lift:).tint` and `.ink`.
    pub tooltip_tint: ThemeRgb,
    pub tooltip_ink: ThemeRgb,
    /// `CardMaterial(tokens, lift:, minimumOpacity:).tint` and `.rim`.
    pub card_tint: ThemeRgb,
    pub card_rim: ThemeRgb,
    /// `Borders.drawsLines`.
    pub draws_lines: bool,
    /// `ChromeTunables.dividerStrength.value`.
    pub divider_strength: f64,
    /// `CornerFlush.current.isOn`.
    pub corner_flush_on: bool,
    /// `Metrics.mainPaneChromeShade(isDark: tokens.isDark, tokens: tokens)`.
    pub chrome_shade: f64,
    /// `Metrics.folderTabMinimumShade`.
    pub folder_tab_minimum_shade: f64,
    /// `Metrics.drawsInkFrame`.
    pub draws_ink_frame: bool,
    /// `Metrics.buttonCornerRadius`.
    pub button_corner_radius: f64,
    /// `DesignSettings.shared.uiScale`.
    pub ui_scale: f64,
    /// `(app ?? ThemeScope.app.store.appTheme ?? tokens.app).cssVariables`.
    #[serde(default)]
    pub app_variables: BTreeMap<String, String>,
    /// `SidebarRowTokens.current.card.cssVariables(pageZoom: uiScale)`.
    #[serde(default)]
    pub sidebar_card_variables: BTreeMap<String, String>,
    /// `SidebarRowTokens.current.rowCSSVariables(pageZoom: uiScale)`.
    #[serde(default)]
    pub sidebar_row_variables: BTreeMap<String, String>,
    /// `DesignSettings.shared.menuLook.webVariables` (the menu slice's `menu.webVariables`).
    #[serde(default)]
    pub menu_look_variables: BTreeMap<String, String>,
    /// `BackdropImageStore.shared.light.cssVariables`.
    #[serde(default)]
    pub wallpaper_light_variables: BTreeMap<String, String>,
}

/// `WebTheme.pageBackground` (WebTheme.swift 123-130): the surface's own background when it has
/// one, else the surface token, opaque in an opaque window and clear over a material.
pub fn page_background(tokens: &WebTokens, resolved: &WebResolved) -> ThemeRgb {
    let surface = tokens.surface_background;
    resolved.surface_fill.unwrap_or_else(|| {
        if resolved.page_opaque { surface.with_alpha(1.0) } else { surface.with_alpha(0.0) }
    })
}

/// `WebTheme.drawsFolderTabs` (WebTheme.swift 561-563): the flush corner is on and its shade
/// reads.
pub fn draws_folder_tabs(resolved: &WebResolved) -> bool {
    resolved.corner_flush_on && resolved.chrome_shade >= resolved.folder_tab_minimum_shade
}

/// `WebTheme.sidebarSurface` (WebTheme.swift 566-572): the user's sidebar color, else the chrome
/// shade in black (or the text color under the ink frame), else `transparent`.
pub fn sidebar_surface(tokens: &WebTokens, resolved: &WebResolved) -> String {
    if let Some(fill) = resolved.sidebar_fill {
        return css(fill);
    }
    let shade = resolved.chrome_shade;
    let ink = if resolved.draws_ink_frame { tokens.text_primary } else { ThemeRgb::BLACK };
    if shade > 0.0 { css(ink.with_alpha(shade)) } else { "transparent".to_string() }
}

/// `WebTheme.chromeDivider` (WebTheme.swift 578-583): the split divider's override when set, else
/// the separator with its alpha times the divider strength (at most 1); `transparent` without
/// lines.
pub fn chrome_divider(tokens: &WebTokens, resolved: &WebResolved) -> String {
    if !resolved.draws_lines {
        return "transparent".to_string();
    }
    let separator = tokens.separator;
    let base = separator.with_alpha((separator.alpha * resolved.divider_strength).min(1.0));
    css(resolved.split_divider.map_or(base, |o| o.line(base)))
}

/// `WebTheme.menuClear` (WebTheme.swift): `--cmux-menu-clear`, the menu slice's `web_clear` over
/// the popup surface (`--cmux-popup-surface`, what a web menu's glass mixes from) to 3 decimals.
pub fn menu_clear(tokens: &WebTokens, resolved: &WebResolved) -> String {
    material::web_clear_css(&tokens.material(), resolved.popup_surface)
}

/// Adds every entry of `extra` whose name `own` lacks (Swift's `merging(_:) { own, _ in own }`).
fn merge_own(own: &mut BTreeMap<String, String>, extra: &BTreeMap<String, String>) {
    for (name, value) in extra {
        own.entry(name.clone()).or_insert_with(|| value.clone());
    }
}

/// `WebTheme.variables` (WebTheme.swift 146-242): the theme's own variables, then the app theme's,
/// the sidebar card's and row's, the button radius, the menu look's and the wallpaper light's,
/// each adding only names not set before.
pub fn variables(tokens: &WebTokens, resolved: &WebResolved) -> BTreeMap<String, String> {
    let surface = tokens.surface_background;
    let page = page_background(tokens, resolved);
    let folder = draws_folder_tabs(resolved);
    let lines = resolved.draws_lines;
    let divider = chrome_divider(tokens, resolved);
    let reading = if resolved.hides_what_is_behind {
        surface.with_alpha(0.0)
    } else {
        surface.with_alpha(1.0)
    };
    let solid = resolved.surface_opaque_fill.unwrap_or_else(|| surface.with_alpha(1.0));
    let own: Vec<(&str, String)> = vec![
        ("--cmux-surface-background", css(page)),
        ("--cmux-surface-token", css(surface)),
        ("--cmux-window-tint", css(tokens.window_background.with_alpha(resolved.window_tint))),
        ("--cmux-surface-solid", css(solid)),
        ("--cmux-reading-background", css(reading)),
        ("--cmux-elevated-background", css(tokens.elevated_background)),
        ("--cmux-popup-surface", css(resolved.popup_surface)),
        ("--cmux-tooltip-tint", css(resolved.tooltip_tint)),
        ("--cmux-tooltip-ink", css(resolved.tooltip_ink)),
        ("--cmux-card-tint", css(resolved.card_tint)),
        ("--cmux-card-rim", if lines { css(resolved.card_rim) } else { "transparent".into() }),
        ("--cmux-menu-clear", menu_clear(tokens, resolved)),
        ("--cmux-text", css(tokens.text_primary)),
        ("--cmux-text-secondary", css(tokens.text_secondary)),
        ("--cmux-text-tertiary", css(tokens.text_tertiary)),
        ("--cmux-separator", if lines { css(tokens.separator) } else { "transparent".into() }),
        ("--cmux-chrome-divider", divider.clone()),
        ("--cmux-sidebar-line", divider),
        ("--cmux-chrome-tone", if folder { "1" } else { "0" }.into()),
        ("--cmux-folder-fill", if folder { css(page) } else { "transparent".into() }),
        ("--cmux-sidebar-surface", sidebar_surface(tokens, resolved)),
        ("--cmux-hover", css(tokens.hover_fill)),
        ("--cmux-pressed", css(tokens.pressed_fill)),
        ("--cmux-selection", css(tokens.selection_fill)),
        ("--cmux-text-selection", css(tokens.text_selection)),
        ("--cmux-caret", css(tokens.caret)),
        ("--cmux-accent", css(tokens.accent)),
        ("--cmux-on-accent", css(tokens.on_accent)),
        ("--cmux-lit-glyph", css(tokens.lit_glyph)),
        ("--cmux-scrim", css(tokens.scrim)),
    ];
    let mut vars: BTreeMap<String, String> =
        own.into_iter().map(|(name, value)| (name.to_string(), value)).collect();
    merge_own(&mut vars, &resolved.app_variables);
    merge_own(&mut vars, &resolved.sidebar_card_variables);
    merge_own(&mut vars, &resolved.sidebar_row_variables);
    let radius = px(resolved.button_corner_radius / resolved.ui_scale.max(0.01));
    merge_own(&mut vars, &BTreeMap::from([("--cmux-button-radius".to_string(), radius)]));
    merge_own(&mut vars, &resolved.menu_look_variables);
    merge_own(&mut vars, &resolved.wallpaper_light_variables);
    vars
}
