//! Google Chrome 156's default colours for browser panes (Chrome parity program, 2026-12-02: "Chrome
//! Material colors (light and dark baseline) in browser panes", one token set so a later theme
//! decision changes one place).
//!
//! The values follow Chromium's own mixer chain at tag 156.0.8078.80 with no custom theme, no user
//! colour and no high contrast: the baseline reference palette (`ui/color/ref_color_mixer.cc`), the
//! system tokens over it (`ui/color/sys_color_mixer.cc`), and the browser colour ids over those
//! (`chrome/browser/ui/color/{material_chrome,chrome,omnibox}_color_mixer.cc`). Blends use
//! Chromium's `color_utils::AlphaBlend` (float weights, each channel rounded to 8 bits), so a
//! derived colour is the one Chrome paints, to the bit (for example the light location bar,
//! `kColorSysSurface4` = #6991D6 at 0x1E over white = #EDF2FA). The table with every source line is
//! `.cmux-scratch/chrome-parity/chromium-156-values.md` in hq, section 6.
//!
//! Translucent ids (`toolbarInkDropHover`, `resultsHoverOverlay`, ...) stay translucent, as Chrome
//! keeps them: the view lays them over its own ground.
//!
//! Op: `tokens.browser_material` `{dark}` -> [`BrowserMaterial`].

use crate::ops::{OpError, OpResult, parse, reply};
use crate::tokens::color::{Color, Rgb};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// An 8-bit ARGB colour, Chromium's `SkColor` (0xAARRGGBB).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Sk(pub u32);

#[allow(
    clippy::cast_possible_truncation,
    clippy::arithmetic_side_effects,
    reason = "8-bit channel packing: each shift and cast works on a value already masked or clamped to 0...255"
)]
impl Sk {
    /// `SkColorSetRGB`: opaque.
    pub const fn rgb(hex: u32) -> Sk {
        Sk(0xFF00_0000 | (hex & 0x00FF_FFFF))
    }

    fn channel(self, shift: u32) -> u8 {
        ((self.0 >> shift) & 0xFF) as u8
    }

    /// `SkColorGetA`.
    pub fn a(self) -> u8 {
        self.channel(24)
    }

    /// `SetAlpha` / `SkColorSetA`.
    pub fn with_alpha(self, alpha: u8) -> Sk {
        Sk((self.0 & 0x00FF_FFFF) | (u32::from(alpha) << 24))
    }

    /// `color_utils::AlphaBlend(foreground, background, alpha)`: float weights, rounded channels.
    pub fn alpha_blend(foreground: Sk, background: Sk, alpha: u8) -> Sk {
        let alpha = f32::from(alpha) / 255.0;
        if alpha == 0.0 {
            return background;
        }
        if alpha == 1.0 {
            return foreground;
        }
        let f_alpha = f32::from(foreground.a());
        let b_alpha = f32::from(background.a());
        let normalizer = f_alpha * alpha + b_alpha * (1.0 - alpha);
        if normalizer == 0.0 {
            return Sk(0);
        }
        let f_weight = f_alpha * alpha / normalizer;
        let b_weight = b_alpha * (1.0 - alpha) / normalizer;
        let mix = |shift: u32| -> u32 {
            let value = f32::from(foreground.channel(shift)) * f_weight
                + f32::from(background.channel(shift)) * b_weight;
            u32::from(value.round().clamp(0.0, 255.0) as u8)
        };
        let a = u32::from(normalizer.round().clamp(0.0, 255.0) as u8);
        Sk((a << 24) | (mix(16) << 16) | (mix(8) << 8) | mix(0))
    }

    /// `color_utils::GetResultingPaintColor(foreground, background)`: `foreground` painted on `background`.
    pub fn painted_on(self, background: Sk) -> Sk {
        Sk::alpha_blend(self.with_alpha(0xFF), background, self.a())
    }

    /// `color_utils::GetRelativeLuminance`: the sRGB channels linearized, Rec. 709 weights.
    pub fn luminance(self) -> f32 {
        let linear = |shift: u32| {
            let c = f32::from(self.channel(shift)) / 255.0;
            if c <= 0.04045 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
        };
        0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }

    /// `color_utils::GetContrastRatio` of two luminances.
    fn contrast(a: f32, b: f32) -> f32 {
        (a.max(b) + 0.05) / (a.min(b) + 0.05)
    }

    /// `color_utils::BlendForMinContrast(foreground, background, nullopt, 4.5).color`: `foreground` when it keeps
    /// 4.5:1 on `background`; else the least blend toward the colour of most contrast (white on a dark ground, Google
    /// Grey 900 on a light one: `GetColorWithMaxContrast`) that does, found by Chromium's binary search over alpha.
    pub fn blend_for_min_contrast(foreground: Sk, background: Sk) -> Sk {
        const RATIO: f32 = 4.5;
        // color_utils.cc: g_luminance_midpoint and g_darkest_color (kGoogleGrey900).
        const MIDPOINT: f32 = 0.211_692_04;
        let ground = background.luminance();
        if Sk::contrast(foreground.luminance(), ground) >= RATIO {
            return foreground;
        }
        let target = if ground < MIDPOINT { Sk::rgb(0xFFFFFF) } else { Sk::rgb(0x202124) };
        let mut best = target;
        let (mut low, mut high) = (0u16, 256u16);
        while low + 1 < high {
            let alpha = (low + high) / 2;
            let color = Sk::alpha_blend(target, foreground, alpha.min(255) as u8);
            if Sk::contrast(color.luminance(), ground) >= RATIO {
                best = color;
                high = alpha;
            } else {
                low = alpha;
            }
        }
        best
    }

    /// The token colour (0...1 components).
    pub fn rgb_color(self) -> Rgb {
        Rgb::hex(self.0 & 0x00FF_FFFF).with_alpha(f64::from(self.a()) / 255.0)
    }
}

/// The baseline reference palette Chrome 156 uses with no user colour (`ref_color_mixer.cc`
/// :31-164, the "else" neutrals: `kChromeDarkNeutrals26` is off).
pub mod reference {
    use super::Sk;

    pub const PRIMARY20: Sk = Sk::rgb(0x062E6F);
    pub const PRIMARY40: Sk = Sk::rgb(0x0B57D0);
    pub const PRIMARY80: Sk = Sk::rgb(0xA8C7FA);
    pub const PRIMARY90: Sk = Sk::rgb(0xD3E3FD);
    pub const SECONDARY50: Sk = Sk::rgb(0x047DB7);
    pub const NEUTRAL0: Sk = Sk::rgb(0x000000);
    pub const NEUTRAL10: Sk = Sk::rgb(0x1F1F1F);
    pub const NEUTRAL15: Sk = Sk::rgb(0x282828);
    pub const NEUTRAL25: Sk = Sk::rgb(0x3C3C3C);
    pub const NEUTRAL30: Sk = Sk::rgb(0x474747);
    pub const NEUTRAL40: Sk = Sk::rgb(0x5E5E5E);
    pub const NEUTRAL50: Sk = Sk::rgb(0x757575);
    pub const NEUTRAL80: Sk = Sk::rgb(0xC7C7C7);
    pub const NEUTRAL90: Sk = Sk::rgb(0xE3E3E3);
    pub const NEUTRAL99: Sk = Sk::rgb(0xFDFCFB);
    pub const NEUTRAL100: Sk = Sk::rgb(0xFFFFFF);
    pub const ERROR20: Sk = Sk::rgb(0x601410);
    pub const ERROR40: Sk = Sk::rgb(0xB3261E);
    pub const ERROR80: Sk = Sk::rgb(0xF2B8B5);
    pub const ERROR100: Sk = Sk::rgb(0xFFFFFF);
    /// `kColorSysSurfaceNumberedForeground` (sys_color_mixer.cc:183-185).
    pub const SURFACE_NUMBERED_LIGHT: Sk = Sk::rgb(0x6991D6);
    /// Google Red 600 / 300, the inputs of `kColorOmniboxSecurityChipDangerous` (omnibox_color_mixer.cc:440-451).
    pub const GOOGLE_RED600: Sk = Sk::rgb(0xD93025);
    pub const GOOGLE_RED300: Sk = Sk::rgb(0xF28B82);
}

/// The system tokens (`sys_color_mixer.cc`) one appearance resolves to.
#[derive(Debug, Clone, Copy)]
struct Sys {
    base: Sk,
    surface: Sk,
    on_surface: Sk,
    on_surface_secondary: Sk,
    on_surface_subtle: Sk,
    primary: Sk,
    omnibox_container: Sk,
    neutral_outline: Sk,
    tonal_outline: Sk,
    divider: Sk,
    error: Sk,
    on_error: Sk,
    base_container_elevated: Sk,
    hover_on_subtle: Sk,
    ripple_neutral_on_subtle: Sk,
    hover_bright_blend_protection: Sk,
    hover_dim_blend_protection: Sk,
    disabled: Sk,
    focus_ring: Sk,
    text_highlight: Sk,
    on_text_highlight: Sk,
}

impl Sys {
    fn new(dark: bool) -> Sys {
        use reference::*;
        let pick = |light: Sk, dark_value: Sk| if dark { dark_value } else { light };
        let surface = pick(NEUTRAL100, NEUTRAL10);
        Sys {
            base: pick(NEUTRAL100, NEUTRAL25),
            surface,
            on_surface: pick(NEUTRAL10, NEUTRAL90),
            on_surface_secondary: pick(NEUTRAL30, NEUTRAL80),
            on_surface_subtle: pick(NEUTRAL30, NEUTRAL80),
            primary: pick(PRIMARY40, PRIMARY80),
            // kColorSysOmniboxContainer = kColorSysSurface4 : Neutral15 (:381-382, :201-202).
            omnibox_container: pick(
                Sk::alpha_blend(SURFACE_NUMBERED_LIGHT, surface, 0x1E),
                NEUTRAL15,
            ),
            neutral_outline: pick(NEUTRAL80, NEUTRAL50),
            tonal_outline: pick(PRIMARY80, SECONDARY50),
            divider: pick(PRIMARY90, NEUTRAL40),
            error: pick(ERROR40, ERROR80),
            on_error: pick(ERROR100, ERROR20),
            base_container_elevated: pick(NEUTRAL100, NEUTRAL25),
            hover_on_subtle: pick(NEUTRAL10.with_alpha(0x0F), NEUTRAL99.with_alpha(0x1A)),
            ripple_neutral_on_subtle: pick(NEUTRAL10.with_alpha(0x14), NEUTRAL99.with_alpha(0x29)),
            hover_bright_blend_protection: pick(
                NEUTRAL10.with_alpha(0x0F),
                NEUTRAL99.with_alpha(0x29),
            ),
            hover_dim_blend_protection: pick(
                PRIMARY20.with_alpha(0x2E),
                NEUTRAL99.with_alpha(0x1A),
            ),
            disabled: pick(NEUTRAL10.with_alpha(0x60), NEUTRAL90.with_alpha(0x60)),
            focus_ring: pick(PRIMARY40, PRIMARY80),
            text_highlight: pick(PRIMARY40, PRIMARY80),
            on_text_highlight: pick(NEUTRAL100, NEUTRAL0),
        }
    }
}

/// Chrome 156's browser colour ids for one appearance. Each field names its Chromium id.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BrowserMaterial {
    /// A dark appearance.
    pub dark: bool,

    // Toolbar (material_chrome_color_mixer.cc:527-549).
    /// `kColorToolbar` = SysBase: the toolbar band (#FFFFFF / #3C3C3C).
    pub toolbar: Color,
    /// `kColorToolbarButtonIcon` (and Hovered, Pressed) = SysOnSurfaceSecondary (#474747 / #C7C7C7).
    pub toolbar_button_icon: Color,
    /// `kColorToolbarButtonIconInactive`: SysStateDisabled painted on the toolbar (#ABABAB / #7B7B7B).
    pub toolbar_button_icon_inactive: Color,
    /// `kColorToolbarInkDropHover` = SysStateHoverOnSubtle, translucent (Neutral10 @0x0F / Neutral99 @0x1A).
    pub toolbar_ink_drop_hover: Color,
    /// `kColorToolbarInkDropRipple` = SysStateRippleNeutralOnSubtle, translucent.
    pub toolbar_ink_drop_ripple: Color,
    /// `kColorToolbarSeparatorDefault`: the button icon at 0x3A over the toolbar (#D5D5D5 / #5C5C5C).
    pub toolbar_separator: Color,
    /// `kColorToolbarExtensionSeparatorEnabled` = SysDivider (#D3E3FD / #5E5E5E).
    pub toolbar_extension_separator: Color,
    /// `kColorAppMenuZoomButtonBackground` = SysBaseContainerElevated.
    pub app_menu_zoom_button_background: Color,
    /// `kColorAppMenuZoomButtonSeparator` = SysNeutralOutline.
    pub app_menu_zoom_button_separator: Color,

    // Location bar (chrome_color_mixer.cc:125-135, omnibox_color_mixer.cc:31-85).
    /// `kColorLocationBarBackground` = SysOmniboxContainer (#EDF2FA / #282828).
    pub location_bar_background: Color,
    /// `kColorLocationBarBackgroundHovered`: SysStateHoverBrightBlendProtection painted on the bar (#E1E6ED / #4A4A4A).
    pub location_bar_background_hovered: Color,
    /// `kColorLocationBarBorderOnMismatch` = SysNeutralOutline.
    pub location_bar_border_on_mismatch: Color,
    /// `kColorOmniboxText` = SysOnSurface (#1F1F1F / #E3E3E3).
    pub omnibox_text: Color,
    /// `kColorOmniboxTextDimmed` = SysOnSurfaceSubtle (#474747 / #C7C7C7): the scheme and path.
    pub omnibox_text_dimmed: Color,
    /// `kColorOmniboxSelectionBackground` = SysStateTextHighlight (#0B57D0 / #A8C7FA).
    pub omnibox_selection_background: Color,
    /// `kColorOmniboxSelectionForeground` = SysStateOnTextHighlight (#FFFFFF / #000000).
    pub omnibox_selection_foreground: Color,
    /// `kColorOmniboxActionIcon` = SysOnSurfaceSubtle: the star and the other trailing icons.
    pub omnibox_action_icon: Color,
    /// `kColorOmniboxIconBackground` = SysBaseContainerElevated: the page-info icon's circle.
    pub omnibox_icon_background: Color,
    /// `kColorOmniboxIconHover` = SysStateHoverDimBlendProtection, translucent.
    pub omnibox_icon_hover: Color,
    /// `kColorOmniboxIconPressed` = SysStateRippleNeutralOnSubtle, translucent.
    pub omnibox_icon_pressed: Color,
    /// `kColorOmniboxSecurityChipDangerousBackground` = SysError (#B3261E / #F2B8B5).
    pub omnibox_security_chip_dangerous_background: Color,
    /// `kColorOmniboxSecurityChipText` = SysOnError (#FFFFFF / #601410).
    pub omnibox_security_chip_text: Color,
    /// `kColorOmniboxSecurityChipDangerous`: Google Red 600 / 300 raised to 4.5:1 over the hovered
    /// bar (`BlendForMinContrast` against kColorToolbarBackgroundSubtleEmphasisHovered,
    /// omnibox_color_mixer.cc:436-448): #C22E25 / #F5A49C.
    pub omnibox_security_chip_dangerous: Color,
    /// `kColorFocusableBorderFocused` = SysStateFocusRing (#0B57D0 / #A8C7FA): the bar's focus halo.
    pub focus_ring: Color,

    // Suggestions (omnibox_color_mixer.cc:93-131; omnibox_popup_shared_style.css:88-98).
    /// `kColorOmniboxResultsBackground` = SysBase (#FFFFFF / #3C3C3C); also the focused bar.
    pub results_background: Color,
    /// `kColorOmniboxResultsBackgroundHovered` (= Selected): HoverOnSubtle painted on the results (#F2F2F2 / #50504F).
    pub results_background_hovered: Color,
    /// `kColorOmniboxResultsBackgroundHoverOverlay` = SysStateHoverOnSubtle, translucent (the WebUI rows).
    pub results_hover_overlay: Color,
    /// `kColorOmniboxResultsIcon` (= Selected) = SysOnSurfaceSubtle.
    pub results_icon: Color,
    /// `kColorOmniboxResultsUrl` (= UrlSelected) = SysPrimary (#0B57D0 / #A8C7FA).
    pub results_url: Color,
    /// `kColorOmniboxResultsTextDimmed` = SysOnSurfaceSubtle.
    pub results_text_dimmed: Color,
    /// `kColorOmniboxResultsFocusIndicator` = SysStateFocusRing.
    pub results_focus_indicator: Color,
    /// `kColorOmniboxResultsButtonBorder` = SysTonalOutline (#A8C7FA / #047DB7).
    pub results_button_border: Color,
    /// `kColorOmniboxResultsButtonIcon` = the results URL colour.
    pub results_button_icon: Color,
    /// The popup's ambient shadow, `0 0 12px` (rgba(60,64,67,.08); black in dark).
    pub results_shadow_ambient: Color,
    /// The popup's key shadow, `0 12px 16px` (rgba(60,64,67,.18); black in dark).
    pub results_shadow_key: Color,

    // Bubbles and buttons beside the bar.
    /// `kColorDownloadToolbarButtonActive`: SysPrimary (Chrome picks a readable Google blue at run time).
    pub download_active: Color,
    /// `kColorDownloadToolbarButtonRingBackground` = SysNeutralOutline (#C7C7C7 / #757575).
    pub download_ring_background: Color,
    /// `kColorFindBarBackground` = SysSurface (#FFFFFF / #1F1F1F).
    pub find_bar_background: Color,
    /// `kColorSysSurface`: the plain dialog and bubble surface.
    pub surface: Color,
    /// `kColorSysOnSurface`: text on bubbles and menus.
    pub on_surface: Color,
    /// `kColorSysOnSurfaceSubtle`: secondary text and icons on bubbles and menus.
    pub on_surface_subtle: Color,
    /// `kColorSysPrimary`: links and the default button.
    pub primary: Color,
    /// `kColorSysDivider`.
    pub divider: Color,
}

impl BrowserMaterial {
    /// The colour ids for a light (`dark` false) or dark appearance.
    pub fn new(dark: bool) -> BrowserMaterial {
        let sys = Sys::new(dark);
        let c = |s: Sk| Color::from(s.rgb_color());
        let toolbar = sys.base;
        let icon = sys.on_surface_secondary;
        let bar = sys.omnibox_container;
        let results = sys.base;
        // omnibox_popup_shared_style.css:88-98: rgba(60, 64, 67, .08 / .18); the dark base is black.
        let shadow_base = if dark { Sk::rgb(0x000000) } else { Sk::rgb(0x3C4043) };
        BrowserMaterial {
            dark,
            toolbar: c(toolbar),
            toolbar_button_icon: c(icon),
            toolbar_button_icon_inactive: c(sys.disabled.painted_on(toolbar)),
            toolbar_ink_drop_hover: c(sys.hover_on_subtle),
            toolbar_ink_drop_ripple: c(sys.ripple_neutral_on_subtle),
            toolbar_separator: c(Sk::alpha_blend(icon, toolbar, 0x3A)),
            toolbar_extension_separator: c(sys.divider),
            app_menu_zoom_button_background: c(sys.base_container_elevated),
            app_menu_zoom_button_separator: c(sys.neutral_outline),
            location_bar_background: c(bar),
            location_bar_background_hovered: c(sys.hover_bright_blend_protection.painted_on(bar)),
            location_bar_border_on_mismatch: c(sys.neutral_outline),
            omnibox_text: c(sys.on_surface),
            omnibox_text_dimmed: c(sys.on_surface_subtle),
            omnibox_selection_background: c(sys.text_highlight),
            omnibox_selection_foreground: c(sys.on_text_highlight),
            omnibox_action_icon: c(sys.on_surface_subtle),
            omnibox_icon_background: c(sys.base_container_elevated),
            omnibox_icon_hover: c(sys.hover_dim_blend_protection),
            omnibox_icon_pressed: c(sys.ripple_neutral_on_subtle),
            omnibox_security_chip_dangerous_background: c(sys.error),
            omnibox_security_chip_text: c(sys.on_error),
            omnibox_security_chip_dangerous: c(Sk::blend_for_min_contrast(
                if dark { reference::GOOGLE_RED300 } else { reference::GOOGLE_RED600 },
                sys.hover_bright_blend_protection.painted_on(bar),
            )),
            focus_ring: c(sys.focus_ring),
            results_background: c(results),
            results_background_hovered: c(sys.hover_on_subtle.painted_on(results)),
            results_hover_overlay: c(sys.hover_on_subtle),
            results_icon: c(sys.on_surface_subtle),
            results_url: c(sys.primary),
            results_text_dimmed: c(sys.on_surface_subtle),
            results_focus_indicator: c(sys.focus_ring),
            results_button_border: c(sys.tonal_outline),
            results_button_icon: c(sys.primary),
            results_shadow_ambient: c(shadow_base.with_alpha(0x14)),
            results_shadow_key: c(shadow_base.with_alpha(0x2E)),
            download_active: c(sys.primary),
            download_ring_background: c(sys.neutral_outline),
            find_bar_background: c(sys.surface),
            surface: c(sys.surface),
            on_surface: c(sys.on_surface),
            on_surface_subtle: c(sys.on_surface_subtle),
            primary: c(sys.primary),
            divider: c(sys.divider),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MaterialRequest {
    #[serde(default)]
    dark: bool,
}

/// Runs the `tokens.browser_material` op.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        // {dark?} -> BrowserMaterial
        "browser_material" => {
            let r: MaterialRequest = parse(request)?;
            reply(&BrowserMaterial::new(r.dark))
        }
        _ => Err(OpError::Unknown),
    }
}
