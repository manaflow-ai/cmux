//! Looks the app picks between: CmuxNextDesign/AttentionHighlightLook.swift,
//! GlassLens/GlassLensMode.swift and OverlayMaterial.swift (`select`).

use serde::{Deserialize, Serialize};

/// The pane attention ring's strength (Swift `AttentionHighlightLook`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AttentionHighlightLook {
    #[default]
    Subtle,
    Strong,
    Flash,
}

/// The ring's opacities, as Swift's `Float`s widened.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AttentionOpacities {
    pub resting: f32,
    pub steady: f32,
    pub peak: f32,
}

impl AttentionHighlightLook {
    /// Swift `allCases`.
    pub const ALL: [AttentionHighlightLook; 3] = [
        AttentionHighlightLook::Subtle,
        AttentionHighlightLook::Strong,
        AttentionHighlightLook::Flash,
    ];
    /// `tunable.key` (AttentionHighlightLook.swift:63).
    pub const TUNABLE_KEY: &'static str = "notifications.attention.look";

    /// The raw value.
    pub fn raw(self) -> &'static str {
        match self {
            AttentionHighlightLook::Subtle => "subtle",
            AttentionHighlightLook::Strong => "strong",
            AttentionHighlightLook::Flash => "flash",
        }
    }

    /// The stored choice; one no case names (the retired `foreground`) reads the default.
    pub fn from_stored(raw: Option<&str>) -> Self {
        Self::ALL.into_iter().find(|l| Some(l.raw()) == raw).unwrap_or_default()
    }

    /// `tunableTitle` (AttentionHighlightLook.swift:22-28).
    pub fn title(self) -> &'static str {
        match self {
            AttentionHighlightLook::Subtle => "Subtle (faint after the flash)",
            AttentionHighlightLook::Strong => "Strong (full ring)",
            AttentionHighlightLook::Flash => "Flash only",
        }
    }

    /// `restingOpacity`, `steadyOpacity`, `peakOpacity` (AttentionHighlightLook.swift:31-55).
    pub fn opacities(self) -> AttentionOpacities {
        match self {
            AttentionHighlightLook::Subtle => {
                AttentionOpacities { resting: 0.4, steady: 0.75, peak: 0.85 }
            }
            AttentionHighlightLook::Strong => {
                AttentionOpacities { resting: 1.0, steady: 1.0, peak: 1.0 }
            }
            AttentionHighlightLook::Flash => {
                AttentionOpacities { resting: 0.0, steady: 0.0, peak: 0.85 }
            }
        }
    }
}

/// How web glass bends the wallpaper (Swift `GlassLensMode`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GlassLensMode {
    Lens,
    #[default]
    Plain,
    Spectrum,
    Engine,
}

impl GlassLensMode {
    /// Swift `allCases`.
    pub const ALL: [GlassLensMode; 4] =
        [GlassLensMode::Lens, GlassLensMode::Plain, GlassLensMode::Spectrum, GlassLensMode::Engine];
    /// `tunable.key` (GlassLensMode.swift:26).
    pub const TUNABLE_KEY: &'static str = "glass.lens";

    /// The raw value.
    pub fn raw(self) -> &'static str {
        match self {
            GlassLensMode::Lens => "lens",
            GlassLensMode::Plain => "plain",
            GlassLensMode::Spectrum => "spectrum",
            GlassLensMode::Engine => "engine",
        }
    }

    /// The stored choice, else the default.
    pub fn from_stored(raw: Option<&str>) -> Self {
        Self::ALL.into_iter().find(|m| Some(m.raw()) == raw).unwrap_or_default()
    }

    /// `tunableTitle` (GlassLensMode.swift:15-22).
    pub fn title(self) -> &'static str {
        match self {
            GlassLensMode::Lens => "Lens (refracts at the rim)",
            GlassLensMode::Plain => "Plain Glass (blur only)",
            GlassLensMode::Spectrum => "Spectrum (lens with a chromatic rim)",
            GlassLensMode::Engine => "Glass Engine (refraction, lit rim, adaptive tint)",
        }
    }

    /// `effective(reduceTransparency:lowPowerMode:)` (GlassLensMode.swift:31-33).
    pub fn effective(self, reduce_transparency: bool, low_power_mode: bool) -> Self {
        if reduce_transparency || low_power_mode { GlassLensMode::Plain } else { self }
    }

    /// `refracts` (GlassLensMode.swift:36).
    pub fn refracts(self) -> bool {
        self != GlassLensMode::Plain
    }

    /// `lensToggled` (GlassLensMode.swift:39).
    pub fn lens_toggled(self) -> Self {
        if self == GlassLensMode::Plain { GlassLensMode::Lens } else { GlassLensMode::Plain }
    }

    /// `current(store:reduceTransparency:lowPower:liquidGlass:)` (GlassLensMode.swift:51-55).
    pub fn current(
        stored: Option<&str>,
        reduce_transparency: bool,
        low_power_mode: bool,
        liquid_glass: bool,
    ) -> Self {
        if !liquid_glass {
            return GlassLensMode::Plain;
        }
        Self::from_stored(stored).effective(reduce_transparency, low_power_mode)
    }

    /// `choose(_:in:)` (GlassLensMode.swift:58-60): the value to store, `None` to reset the key.
    pub fn stored_choice(self) -> Option<&'static str> {
        (self != GlassLensMode::default()).then(|| self.raw())
    }
}

/// What an overlay draws with (Swift `OverlayMaterial`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OverlayMaterial {
    LiquidGlass,
    Vibrancy,
    Opaque,
}

impl OverlayMaterial {
    /// `select(liquidGlassAvailable:reduceTransparency:)` (OverlayMaterial.swift:21-24).
    pub fn select(liquid_glass_available: bool, reduce_transparency: bool) -> Self {
        if reduce_transparency {
            return OverlayMaterial::Opaque;
        }
        if liquid_glass_available {
            OverlayMaterial::LiquidGlass
        } else {
            OverlayMaterial::Vibrancy
        }
    }

    /// `ReduceTransparency.isEnabled` (OverlayMaterial.swift:68): the override, else the system's.
    pub fn reduce_transparency(override_value: Option<bool>, system: bool) -> bool {
        override_value.unwrap_or(system)
    }
}
