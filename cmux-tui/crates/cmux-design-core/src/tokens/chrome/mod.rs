//! Chrome metrics (CmuxNextDesign): the pane chrome (strip, pill, card top), tab and window
//! corners, the sidebar rows and cards, and small looks (sign-in button, thin scroller, enums).
//!
//! Ops: `tokens.chrome_*` (with the aliases `pane_chrome`, `tab_corner`, `sidebar_row`,
//! `sidebar_hover_card` and `small_looks`). Live values (density, settings, scale) come in the request.

pub mod decoration;
pub mod pane;
pub mod sidebar_row;
pub mod small_looks;
pub mod tab_corner;

use crate::ops::{OpError, OpResult, parse, reply};
use crate::tokens::density::DensityTokens;
use pane::PaneChromeMetrics;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sidebar_row::{SidebarCardMetrics, SidebarHoverCardMetrics, SidebarRowTokens};
use small_looks::{
    GooeyTabs, HomeCardStyle, SignInButtonMetrics, ThinScrollerTrack, TitleAreaTone,
    ToolbarButtonStyle, TrackPart,
};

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

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct WindowCornerRequest {
    macos_major: i64,
    #[serde(default)]
    reported: Option<f64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WindowCornerReply {
    standard: f64,
    drawn: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TabCornerRequest {
    #[serde(flatten)]
    tab: tab_corner::TabCornerInputs,
    #[serde(default)]
    card: Option<tab_corner::CardRadiusInputs>,
    #[serde(default)]
    item_corner_radius: Option<f64>,
    #[serde(default)]
    panel_corner_radius: Option<f64>,
    #[serde(default)]
    chip_height: Option<f64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TabCornerReply {
    tab_strip_card_radius: Option<f64>,
    chrome_tab_corner_radius: f64,
    tab_corner_radius: f64,
    item_corner_radius: f64,
    panel_corner_radius: f64,
    chip_corner_radius: Option<f64>,
    helium_tab_corner_radius: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PaneCornerRequest {
    pane_padding: f64,
    #[serde(default)]
    pane_border: bool,
    #[serde(default)]
    floating_panes: bool,
    #[serde(default)]
    floating_pane_corner_radius: f64,
    corner_radius: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SidebarRowRequest {
    #[serde(flatten)]
    row: SidebarRowTokens,
    #[serde(default = "one")]
    page_zoom: f64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SidebarRowReply {
    row_height: f64,
    extra_height: f64,
    horizontal_inset: f64,
    content_inset: f64,
    matches_codex: bool,
    row_gap: f64,
    list_row_corner_radius: f64,
    title_size: f64,
    caption_size: f64,
    band: SidebarRowTokens,
    card: SidebarCardMetrics,
    row_css: Vec<(String, String)>,
    card_css: Vec<(String, String)>,
    hover_card: SidebarHoverCardMetrics,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PxRequest {
    value: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SignInRequest {
    density: DensityTokens,
    corner_radius: f64,
    #[serde(default = "one")]
    scale: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TrackRequest {
    track: ThinScrollerTrack,
    #[serde(default)]
    position: Option<f64>,
    #[serde(default)]
    knob_start: Option<f64>,
    #[serde(default)]
    centered_at: Option<f64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TrackReply {
    travel: f64,
    part: Option<TrackPart>,
    value: Option<f64>,
    centered: Option<f64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ToolbarStyleLook {
    style: ToolbarButtonStyle,
    draws_group: bool,
    hover_style: Option<&'static str>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct LooksReply {
    gooey_tabs: Vec<(GooeyTabs, bool)>,
    home_card_style: &'static [HomeCardStyle],
    title_area_tone: &'static [TitleAreaTone],
    title_area_subtle_share: f64,
    toolbar_button_style: Vec<ToolbarStyleLook>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DecorationRequest {
    props: std::collections::BTreeMap<String, String>,
    #[serde(default)]
    glyph: Option<decoration::SidebarRowGlyph>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DecorationReply {
    row: String,
    decoration: decoration::SidebarRowDecoration,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ToneRequest {
    #[serde(default)]
    title_area_tone: TitleAreaTone,
    #[serde(default)]
    gooey_tabs: GooeyTabs,
}

fn sidebar_row_reply(row: &SidebarRowTokens, page_zoom: f64) -> SidebarRowReply {
    let card = row.card();
    SidebarRowReply {
        row_height: row.row_height(),
        extra_height: row.extra_height(),
        horizontal_inset: row.horizontal_inset(),
        content_inset: row.content_inset(),
        matches_codex: row.matches_codex(),
        row_gap: row.row_gap(),
        list_row_corner_radius: row.list_row_corner_radius(),
        title_size: row.title_size(),
        caption_size: row.caption_size(),
        band: row.band(),
        card,
        row_css: row.row_css_variables(page_zoom),
        card_css: card.css_variables(page_zoom),
        hover_card: row.hover_card(),
    }
}

/// Runs `tokens.chrome_*`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        // {metrics, scale} -> {metrics (clamped), pillTop, pillLeading, tabGap, resolvedStripHeight, terminalTextInset}
        "chrome_pane" | "pane_chrome" => {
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
        // {macosMajor, reported?} -> {standard, drawn}
        "chrome_window_corner" => {
            let r: WindowCornerRequest = parse(request)?;
            reply(&WindowCornerReply {
                standard: tab_corner::standard_window_corner_radius(r.macos_major),
                drawn: tab_corner::drawn_window_corner_radius(r.reported, r.macos_major),
            })
        }
        // {tabHeight, usesChromeRowCorner, tabCornerRadiusToken?, cornerRadius, tabStripCardInset,
        //  tabStripCardRadius? | card {..}, itemCornerRadius?, panelCornerRadius?, chipHeight?}
        "chrome_tab_corner" | "tab_corner" => {
            let r: TabCornerRequest = parse(request)?;
            let mut tab = r.tab;
            if let Some(card) = r.card.as_ref() {
                tab.tab_strip_card_radius = tab_corner::tab_strip_card_radius(card);
            }
            let item = tab_corner::item_corner_radius(
                r.item_corner_radius,
                tab.corner_radius,
                tab.tab_strip_card_inset,
            );
            reply(&TabCornerReply {
                tab_strip_card_radius: tab.tab_strip_card_radius,
                chrome_tab_corner_radius: tab_corner::chrome_tab_corner_radius(
                    tab.tab_corner_radius_token,
                    tab.tab_height,
                ),
                tab_corner_radius: tab_corner::tab_corner_radius(&tab),
                item_corner_radius: item,
                panel_corner_radius: tab_corner::panel_corner_radius(
                    r.panel_corner_radius,
                    tab.corner_radius,
                    tab.tab_strip_card_inset,
                ),
                chip_corner_radius: r.chip_height.map(|h| tab_corner::chip_corner_radius(item, h)),
                helium_tab_corner_radius: tab_corner::HELIUM_TAB_CORNER_RADIUS,
            })
        }
        "chrome_pane_corner_radius" => {
            let r: PaneCornerRequest = parse(request)?;
            reply(&tab_corner::pane_corner_radius(
                r.pane_padding,
                r.pane_border,
                r.floating_panes,
                r.floating_pane_corner_radius,
                r.corner_radius,
            ))
        }
        // {density, textSize, base {..}, pageZoom} -> the row, band, card, CSS and hover card
        "chrome_sidebar_row" | "sidebar_row" => {
            let r: SidebarRowRequest = parse(request)?;
            reply(&sidebar_row_reply(&r.row, r.page_zoom))
        }
        "chrome_sidebar_hover_card" | "sidebar_hover_card" => {
            let r: SidebarRowRequest = parse(request)?;
            reply(&r.row.hover_card())
        }
        "chrome_sidebar_px" => {
            let r: PxRequest = parse(request)?;
            reply(&sidebar_row::px(r.value))
        }
        "chrome_sign_in_button" => {
            let r: SignInRequest = parse(request)?;
            let density = DensityTokens::new(
                r.density.id,
                r.density.name,
                r.density.based_on,
                r.density.level,
                r.density.spacing,
                r.density.font_size,
                r.density.tokens,
            );
            reply(&SignInButtonMetrics::new(&density, r.corner_radius, r.scale))
        }
        "chrome_scroller_track" => {
            let r: TrackRequest = parse(request)?;
            reply(&TrackReply {
                travel: r.track.travel(),
                part: r.position.map(|p| r.track.part(p)),
                value: r.knob_start.map(|s| r.track.value(s)),
                centered: r.centered_at.map(|p| r.track.value_centered(p)),
            })
        }
        "chrome_small_looks" | "small_looks" => reply(&LooksReply {
            gooey_tabs: GooeyTabs::ALL.iter().map(|g| (*g, g.is_on())).collect(),
            home_card_style: &HomeCardStyle::ALL,
            title_area_tone: &TitleAreaTone::ALL,
            title_area_subtle_share: TitleAreaTone::SUBTLE_SHARE,
            toolbar_button_style: ToolbarButtonStyle::ALL
                .iter()
                .map(|s| ToolbarStyleLook {
                    style: *s,
                    draws_group: s.draws_group(),
                    hover_style: s.hover_style(),
                })
                .collect(),
        }),
        "chrome_effective_title_area_tone" => {
            let r: ToneRequest = parse(request)?;
            reply(&small_looks::effective_title_area_tone(r.title_area_tone, r.gooey_tabs))
        }
        // {props, glyph?} -> {row, decoration} or null (SidebarRowDecoration.parse)
        "chrome_sidebar_row_decoration" => {
            let r: DecorationRequest = parse(request)?;
            reply(
                &decoration::parse(&r.props, r.glyph)
                    .map(|(row, decoration)| DecorationReply { row, decoration }),
            )
        }
        _ => Err(OpError::Unknown),
    }
}
