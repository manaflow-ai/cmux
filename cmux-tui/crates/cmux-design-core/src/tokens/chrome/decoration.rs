//! `SidebarRowDecoration.parse(_:glyph:)` (SidebarCustomization.swift): one `cmux.sidebar.rows/1`
//! decoration node's props read into a row's overrides. The protocols and the AppKit weight map
//! stay Swift (view shell).

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use unicode_segmentation::UnicodeSegmentation;

/// `SidebarRowDecoration.Weight`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Weight {
    /// `regular`.
    Regular,
    /// `medium`.
    Medium,
    /// `semibold`.
    Semibold,
    /// `bold`.
    Bold,
}

impl Weight {
    /// `Weight(rawValue:)`.
    pub fn from_raw(raw: &str) -> Option<Self> {
        match raw {
            "regular" => Some(Self::Regular),
            "medium" => Some(Self::Medium),
            "semibold" => Some(Self::Semibold),
            "bold" => Some(Self::Bold),
            _ => None,
        }
    }
}

/// `StatusIndicatorStyle` raw values (StatusIndicatorState.swift).
pub const INDICATOR_STYLES: [&str; 5] = ["arc", "native", "dot", "braille", "none"];

/// `SidebarRowGlyph`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarRowGlyph {
    /// `document`: compact JSON; none plays the look's thinking glyph.
    #[serde(default)]
    pub document: Option<String>,
    /// `trigger`: none plays `cycle`.
    #[serde(default)]
    pub trigger: Option<String>,
}

/// `SidebarRowDecoration`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarRowDecoration {
    /// `icon`: at most 64 characters.
    pub icon: Option<String>,
    /// `weight`.
    pub weight: Option<Weight>,
    /// `indicator`: a `StatusIndicatorStyle` raw value; `default` and unknown values read none.
    pub indicator: Option<String>,
    /// `badge`: at most 40 characters.
    pub badge: Option<String>,
    /// `glyph`.
    pub glyph: Option<SidebarRowGlyph>,
}

/// Swift's `String(s.prefix(n))`: the first `n` characters (grapheme clusters).
pub fn prefix(text: &str, n: usize) -> String {
    text.graphemes(true).take(n).collect()
}

fn non_empty<'a>(props: &'a BTreeMap<String, String>, key: &str) -> Option<&'a str> {
    props.get(key).map(String::as_str).filter(|v| !v.is_empty())
}

/// `parse(_:glyph:)`: the row key (`row`, else `title:<title>`) and its decoration; none without either.
pub fn parse(
    props: &BTreeMap<String, String>,
    glyph: Option<SidebarRowGlyph>,
) -> Option<(String, SidebarRowDecoration)> {
    let row = non_empty(props, "row")
        .map(str::to_string)
        .or_else(|| non_empty(props, "title").map(|t| format!("title:{t}")))?;
    let decoration = SidebarRowDecoration {
        icon: non_empty(props, "icon").map(|v| prefix(v, 64)),
        weight: props.get("weight").and_then(|w| Weight::from_raw(w)),
        indicator: props
            .get("indicator")
            .filter(|v| v.as_str() != "default" && INDICATOR_STYLES.contains(&v.as_str()))
            .cloned(),
        badge: non_empty(props, "badge").map(|v| prefix(v, 40)),
        glyph,
    };
    Some((row, decoration))
}
