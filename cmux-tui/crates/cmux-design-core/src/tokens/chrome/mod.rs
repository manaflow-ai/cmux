//! Chrome metrics (CmuxNextDesign): the pane chrome (strip, pill, card top), tab and window
//! corners, the sidebar rows and cards, and small looks (sign-in button, thin scroller, enums).
//!
//! Ops: `tokens.chrome_*`. Live values (density, settings, scale) come in the request.

pub mod pane;

use crate::ops::{OpError, OpResult, parse, reply};
use pane::PaneChromeMetrics;
use serde::{Deserialize, Serialize};
use serde_json::Value;

fn one() -> f64 {
    1.0
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PaneRequest {
    metrics: PaneChromeMetrics,
    #[serde(default = "one")]
    scale: f64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PaneReply {
    metrics: PaneChromeMetrics,
    pill_top: f64,
    pill_leading: f64,
    tab_gap: f64,
    resolved_strip_height: f64,
    terminal_text_inset: f64,
}

fn pane_reply(m: PaneChromeMetrics, scale: f64) -> PaneReply {
    PaneReply {
        metrics: m,
        pill_top: m.pill_top(scale),
        pill_leading: m.pill_leading(scale),
        tab_gap: m.tab_gap(scale),
        resolved_strip_height: m.resolved_strip_height(scale),
        terminal_text_inset: pane::TERMINAL_TEXT_INSET,
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PillTopAtRequest {
    metrics: PaneChromeMetrics,
    strip_top: f64,
    #[serde(default)]
    rim: f64,
    #[serde(default = "one")]
    scale: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PillCenterRequest {
    metrics: PaneChromeMetrics,
    card_top: f64,
    #[serde(default)]
    rim: f64,
    #[serde(default = "one")]
    scale: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CardTopRequest {
    metrics: PaneChromeMetrics,
    center_y: f64,
    #[serde(default)]
    rim: f64,
    #[serde(default = "one")]
    scale: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EvenSplitRequest {
    metrics: PaneChromeMetrics,
    card_top: f64,
    lower: f64,
    upper: f64,
    #[serde(default)]
    rim: f64,
    #[serde(default = "one")]
    scale: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CurrentRequest {
    #[serde(flatten)]
    inputs: pane::CurrentInputs,
    #[serde(default = "one")]
    scale: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EvenIconRequest {
    row_height: f64,
    icon_size: f64,
    #[serde(default = "two")]
    scale: f64,
}

fn two() -> f64 {
    2.0
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EndGapRequest {
    #[serde(default)]
    corner_padding_or_radius_set: bool,
    pane_chrome_inset: f64,
    #[serde(default)]
    end_gap_token: Option<f64>,
    pill_top_2x: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TrailingRequest {
    pane_chrome_inset: f64,
    tab_strip_height: f64,
    tab_height: f64,
}

/// Runs `tokens.chrome_*`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        // {metrics, scale} -> {metrics (clamped), pillTop, pillLeading, tabGap, resolvedStripHeight, terminalTextInset}
        "chrome_pane" => {
            let r: PaneRequest = parse(request)?;
            reply(&pane_reply(r.metrics.clamped(), r.scale))
        }
        // {tabStripHeight, tabHeight, panePadding, floatingPanes, paneBorder, scale} -> chrome_pane's reply
        "chrome_pane_current" => {
            let r: CurrentRequest = parse(request)?;
            reply(&pane_reply(pane::current(&r.inputs), r.scale))
        }
        "chrome_pane_pill_top_at" => {
            let r: PillTopAtRequest = parse(request)?;
            reply(&r.metrics.clamped().pill_top_at(r.strip_top, r.rim, r.scale))
        }
        "chrome_pane_pill_center" => {
            let r: PillCenterRequest = parse(request)?;
            reply(&r.metrics.clamped().top_row_pill_center(r.card_top, r.rim, r.scale))
        }
        "chrome_pane_card_top" => {
            let r: CardTopRequest = parse(request)?;
            reply(&r.metrics.clamped().card_top(r.center_y, r.rim, r.scale))
        }
        "chrome_pane_card_top_keeping_strip_centering" => {
            let r: CardTopRequest = parse(request)?;
            reply(&r.metrics.clamped().card_top_keeping_strip_centering(r.center_y, r.scale))
        }
        "chrome_pane_even_split_card_top" => {
            let r: EvenSplitRequest = parse(request)?;
            reply(
                &r.metrics
                    .clamped()
                    .even_split_card_top(r.card_top, r.lower, r.upper, r.rim, r.scale),
            )
        }
        "chrome_pane_even_icon_leading_inset" => {
            let r: EvenIconRequest = parse(request)?;
            reply(&pane::even_icon_leading_inset(r.row_height, r.icon_size, r.scale))
        }
        "chrome_pane_strip_end_gap" => {
            let r: EndGapRequest = parse(request)?;
            reply(&pane::tab_strip_end_gap(
                r.corner_padding_or_radius_set,
                r.pane_chrome_inset,
                r.end_gap_token,
                r.pill_top_2x,
            ))
        }
        "chrome_pane_trailing_control_center" => {
            let r: TrailingRequest = parse(request)?;
            reply(&pane::trailing_control_center(
                r.pane_chrome_inset,
                r.tab_strip_height,
                r.tab_height,
            ))
        }
        _ => Err(OpError::Unknown),
    }
}
