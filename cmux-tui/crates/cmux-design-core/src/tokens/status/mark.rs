//! `StatusMark` (CmuxNextDesign/StatusIndicator/StatusMark.swift): a still mark an icon set draws
//! for a wait, done or error. On the wire it is tagged by `kind`:
//! `{"kind":"badge","container":"circle","figure":"check"}`, `{"kind":"vector","glyph":"dot"}`.

use super::static_glyph_table::StaticStatusGlyph;
use serde::{Deserialize, Serialize};

/// A drawn mark.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum StatusMark {
    /// A bare figure.
    Glyph { figure: Figure },
    /// A filled container, its figure cut out.
    Badge {
        container: Container,
        #[serde(default)]
        figure: Option<Figure>,
    },
    /// A stroked container, its figure drawn inside.
    Outline {
        container: Container,
        #[serde(default)]
        figure: Option<Figure>,
    },
    /// A letter cut out of a rounded square.
    Letter { letter: String },
    /// An SF Symbol (the host draws it).
    Symbol { name: String },
    /// A static status glyph.
    Vector { glyph: StaticStatusGlyph },
}

impl StatusMark {
    pub fn glyph(figure: Figure) -> StatusMark {
        StatusMark::Glyph { figure }
    }

    pub fn badge(container: Container, figure: Option<Figure>) -> StatusMark {
        StatusMark::Badge { container, figure }
    }

    pub fn outline(container: Container, figure: Option<Figure>) -> StatusMark {
        StatusMark::Outline { container, figure }
    }

    pub fn letter(letter: &str) -> StatusMark {
        StatusMark::Letter { letter: letter.into() }
    }

    pub fn symbol(name: &str) -> StatusMark {
        StatusMark::Symbol { name: name.into() }
    }

    pub fn vector(glyph: StaticStatusGlyph) -> StatusMark {
        StatusMark::Vector { glyph }
    }
}

/// `StatusMark.Container`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Container {
    Circle,
    RoundedSquare,
    Triangle,
    Octagon,
}

/// `StatusMark.Figure`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Figure {
    Exclamation,
    Question,
    Key,
    Check,
    Cross,
    Hand,
    Shield,
    Bubble,
    BubbleQuestion,
    Sparkle,
    Dot,
    Pip,
    HollowPip,
    Diamond,
}
