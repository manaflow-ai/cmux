//! What the Chief Teleport chip shows for a state (CmuxNextHomeEngine `ChiefTeleportChip.swift`,
//! `ChiefTeleportChipStyle.swift`): its tone, which words and glyph, the inks, which parts show, the
//! fill, border, dot, padding and height. The words themselves stay in the app's String Catalogs: the
//! op names which of them the chip shows, and AppKit draws it.

use serde::{Deserialize, Serialize};

/// `ChiefTeleportPhase`'s case (its payloads are the app's).
#[derive(Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Phase {
    Idle,
    Checking,
    Moving,
    Verifying,
    Done,
    Failed,
    RollingBack,
    RolledBack,
}

/// `ChiefLocation`'s case.
#[derive(Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Location {
    ThisMac,
    Cloud,
    Host,
}

/// `ChiefTeleportChipStyle`.
#[derive(Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Style {
    Plain,
    Capsule,
    Outline,
    Dot,
    IconOnly,
    AwayBadge,
    Field,
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct ChipInputs {
    pub phase: Phase,
    pub location: Location,
    pub style: Style,
    /// The menu names the place (`menu().currentTitle`, a host's group name).
    #[serde(default)]
    pub has_current_title: bool,
    /// `ChiefTeleportMenuBuilder.statusLine(phase)` is not nil.
    #[serde(default)]
    pub has_status_line: bool,
    /// The marks name a fork.
    #[serde(default)]
    pub has_fork: bool,
}

#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Tone {
    Here,
    Away,
    Running,
    Failed,
}

/// The place's words: the menu's title, else This Mac's, cmux Cloud's or the host's name.
#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Place {
    Current,
    ThisMac,
    Cloud,
    Host,
}

/// The chip's words: the move's status line, the place, or the place with the fork
/// (`ChiefTeleportStrings.withFork`).
#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Text {
    Status,
    Place,
    WithFork,
}

/// A `ThemedInk` (and the palette color of the same name).
#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Ink {
    Primary,
    Secondary,
    Tertiary,
    Danger,
}

#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Fill {
    /// `Palette.selectionFill`.
    Selection,
    /// `Palette.hoverFill`.
    Hover,
}

#[derive(Serialize, PartialEq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Chip {
    pub tone: Tone,
    pub place: Place,
    pub text: Text,
    /// An SF Symbol name.
    pub symbol: &'static str,
    pub label_ink: Ink,
    pub glyph_ink: Ink,
    pub chevron_ink: Ink,
    pub shows_glyph: bool,
    pub shows_text: bool,
    pub shows_chevron: bool,
    pub shows_dot: bool,
    /// The words as the tooltip (a glyph alone is named by it).
    pub tooltip: bool,
    pub fill: Option<Fill>,
    pub border_width: u8,
    pub dot_ink: Ink,
    pub padding: u8,
    /// `Metrics.controlHeight` and its corner radius, the body font and the up-down chevron (a field is
    /// as tall as the pickers beside it); else 20 pt, half-height corners, the caption font and a
    /// small down chevron.
    pub field_shape: bool,
    pub chevron_symbol: &'static str,
}

/// `ChiefTeleportChip.placeSymbol`.
pub fn place_symbol(location: Location) -> &'static str {
    match location {
        Location::ThisMac => "laptopcomputer",
        Location::Cloud => "cloud",
        Location::Host => "macmini",
    }
}

/// `ChiefTeleportChip.show()`, `updateLayer()`, `padding` and `applyShape()`'s choices.
pub fn chip(i: &ChipInputs) -> Chip {
    let place = if i.has_current_title {
        Place::Current
    } else {
        match i.location {
            Location::ThisMac => Place::ThisMac,
            Location::Cloud => Place::Cloud,
            Location::Host => Place::Host,
        }
    };
    let status_or_place = if i.has_status_line { Text::Status } else { Text::Place };
    let (tone, text, symbol) = match i.phase {
        Phase::Checking | Phase::Moving | Phase::Verifying | Phase::RollingBack => (
            Tone::Running,
            status_or_place,
            if i.phase == Phase::RollingBack {
                "arrow.uturn.backward"
            } else {
                "arrow.triangle.2.circlepath"
            },
        ),
        Phase::Failed => (Tone::Failed, status_or_place, "exclamationmark.triangle"),
        Phase::Idle | Phase::Done | Phase::RolledBack => {
            let here = i.location == Location::ThisMac;
            let text = if here && i.has_fork { Text::WithFork } else { Text::Place };
            (if here { Tone::Here } else { Tone::Away }, text, place_symbol(i.location))
        }
    };
    let style = i.style;
    let label_ink = match tone {
        Tone::Failed => Ink::Danger,
        Tone::Here => {
            if style == Style::Field {
                Ink::Primary
            } else {
                Ink::Secondary
            }
        }
        Tone::Away => {
            if style == Style::Plain {
                Ink::Secondary
            } else {
                Ink::Primary
            }
        }
        Tone::Running => Ink::Primary,
    };
    let shows_text = style != Style::IconOnly;
    let filled = style == Style::Capsule
        || style == Style::Field
        || (style == Style::AwayBadge && tone != Tone::Here);
    let field_shape = style == Style::Field;
    Chip {
        tone,
        place,
        text,
        symbol,
        label_ink,
        glyph_ink: label_ink,
        chevron_ink: if field_shape { Ink::Primary } else { Ink::Tertiary },
        shows_glyph: style != Style::Dot,
        shows_text,
        shows_chevron: style != Style::IconOnly && style != Style::Dot,
        shows_dot: style == Style::Dot,
        tooltip: !shows_text,
        fill: filled.then_some(if style == Style::AwayBadge || field_shape {
            Fill::Selection
        } else {
            Fill::Hover
        }),
        border_width: u8::from(style == Style::Outline),
        dot_ink: match tone {
            Tone::Here => Ink::Tertiary,
            Tone::Away | Tone::Running => Ink::Primary,
            Tone::Failed => Ink::Danger,
        },
        padding: if matches!(style, Style::Plain | Style::IconOnly | Style::Dot) { 2 } else { 8 },
        field_shape,
        chevron_symbol: if field_shape { "chevron.up.chevron.down" } else { "chevron.down" },
    }
}
