//! `DesignSettings.interfaceScaleScript(pageZoom:)` and its composer part (DesignSettings.swift):
//! the JavaScript a page host runs to set the `--cmux-*` scale variables. The scales come in as
//! numbers (Typography's page scales, read live in the app); this module writes the text.

use super::format::{format_g, swift_double};
use crate::tokens::density::tokens::smax;
use serde::Deserialize;
use std::collections::BTreeMap;

/// The live values the script carries.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScriptInputs {
    /// `Typography.pageScale`.
    pub page_scale: f64,
    /// `Typography.pageDensityScale`.
    pub page_density_scale: f64,
    /// `Typography.pageDensityTextScale`.
    pub page_density_text_scale: f64,
    /// `Typography.pageChatTextScale`.
    pub page_chat_text_scale: f64,
    /// `Typography.pageRowTextScale`.
    pub page_row_text_scale: f64,
    /// `Typography.pageRowIconScale`.
    pub page_row_icon_scale: f64,
    /// `DesignSettings.uiScale`.
    #[serde(default = "one")]
    pub ui_scale: f64,
    /// The host's page zoom, when it passes one.
    #[serde(default)]
    pub page_zoom: Option<f64>,
    /// `Metrics.tokens.tokens` (the density's exact tokens).
    #[serde(default)]
    pub tokens: BTreeMap<String, f64>,
    /// `overrides[.composerPadding]`.
    #[serde(default)]
    pub composer_padding: Option<f64>,
    /// `overrides[.composerMinHeight]`.
    #[serde(default)]
    pub composer_min_height: Option<f64>,
}

fn one() -> f64 {
    1.0
}

fn set(name: &str, value: &str) -> String {
    format!("document.documentElement.style.setProperty('{name}', '{value}');")
}

/// `composerScript`: the composer's variables, each set (empty when unset).
pub fn composer_script(inputs: &ScriptInputs) -> String {
    let token = |k: &str| inputs.tokens.get(k).copied();
    let values: [(&str, Option<String>); 10] = [
        ("--cmux-composer-zoom", token("composerZoom").map(format_g)),
        (
            "--cmux-composer-column",
            token("composerMaxWidth").map(|v| format!("min({}px, 100%)", format_g(v))),
        ),
        ("--cmux-composer-pad-block", None),
        ("--cmux-composer-inset", inputs.composer_padding.map(|v| format!("{}px", format_g(v)))),
        ("--cmux-composer-text-size", None),
        ("--cmux-composer-icon-size", None),
        ("--cmux-composer-chip-text-size", None),
        ("--cmux-composer-row-radius-extra", None),
        ("--cmux-chat-editor-min", token("chatEditorMin").map(|v| format!("{}px", format_g(v)))),
        ("--cmux-composer-box", inputs.composer_min_height.map(|v| format!("{}px", format_g(v)))),
    ];
    values.iter().map(|(name, value)| set(name, value.as_deref().unwrap_or(""))).collect()
}

/// `interfaceScaleScript(pageZoom:)`.
pub fn interface_scale_script(inputs: &ScriptInputs) -> String {
    let effective_page_zoom = smax(inputs.page_zoom.unwrap_or(inputs.ui_scale), 0.01);
    let mut out = String::new();
    out += &set("--cmux-interface-scale", &swift_double(inputs.page_scale));
    out += &set("--cmux-density-scale", &swift_double(inputs.page_density_scale));
    out += &set("--cmux-density-text-scale", &swift_double(inputs.page_density_text_scale));
    out += &set("--cmux-chat-text-scale", &swift_double(inputs.page_chat_text_scale));
    out += "if (window.__cmuxSyncPageZoom) { window.__cmuxSyncPageZoom(); } else { ";
    out += &set("--cmux-ui-scale", &swift_double(effective_page_zoom));
    out += " }";
    out += &composer_script(inputs);
    out += &set("--cmux-row-text-scale", &swift_double(inputs.page_row_text_scale));
    out += &set("--cmux-row-icon-scale", &swift_double(inputs.page_row_icon_scale));
    out += "window.dispatchEvent(new Event('cmux-ui-scale-change'))";
    out
}
