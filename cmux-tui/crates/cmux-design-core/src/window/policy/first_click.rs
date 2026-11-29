//! `FirstClickPolicy` (FirstClickPolicy.swift), `TitlebarDragPolicy` (TitlebarDragPolicy.swift),
//! `SurfaceDrawInputs`/`WindowDrawPolicy` (Windows/WindowDrawPolicy.swift), `ChildWindowPolicy`
//! (Overlay/ChildWindowPolicy.swift) and `ActiveAppKeyPanel` (ActiveAppKeyPanel.swift): which
//! press acts at once, which moves the window, which surface draws, which child window may sit
//! above a page and when a panel that could not take the keys gives up. The app reads the windows
//! and the hit chain; these take the answers.

use crate::ops::OpResult;
use crate::window::{EventKind, Point, Rect, run};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

// MARK: FirstClickPolicy

/// What `takesFirstClick(type:modifiers:in:keyWindow:mainWindow:appIsActive:appIsModal:)`
/// (FirstClickPolicy.swift:64-78) reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct FirstClickFacts {
    /// Only a mouse-down qualifies.
    pub event_type: EventKind,
    /// The event carries the Command modifier.
    pub command: bool,
    pub app_is_active: bool,
    pub app_is_modal: bool,
    /// `window.isKeyWindow`.
    pub window_is_key: bool,
    /// `window.canBecomeKey`.
    pub can_become_key: bool,
    /// `window.attachedSheet != nil`.
    pub has_attached_sheet: bool,
    /// There is a key window (`NSApp.keyWindow != nil`).
    pub has_key_window: bool,
    /// The key window is this window.
    pub key_is_window: bool,
    /// `keyWindow.sheetParent != nil`.
    pub key_is_sheet: bool,
    /// The key window's parents include this window.
    pub key_descends_from_window: bool,
    /// The key window is an `NSPanel`.
    pub key_is_panel: bool,
    /// The key window has no parent.
    pub key_is_top: bool,
    /// There is a main window.
    pub has_main_window: bool,
    /// The main window is this window.
    pub main_is_window: bool,
}

impl Default for FirstClickFacts {
    fn default() -> Self {
        Self {
            event_type: EventKind::LeftMouseDown,
            command: false,
            app_is_active: false,
            app_is_modal: false,
            window_is_key: false,
            can_become_key: false,
            has_attached_sheet: false,
            has_key_window: false,
            key_is_window: false,
            key_is_sheet: false,
            key_descends_from_window: false,
            key_is_panel: false,
            key_is_top: false,
            has_main_window: false,
            main_is_window: false,
        }
    }
}

/// Whether the press acts at once (the caller makes the window key first).
pub fn takes_first_click(f: &FirstClickFacts) -> bool {
    if !matches!(
        f.event_type,
        EventKind::LeftMouseDown | EventKind::RightMouseDown | EventKind::OtherMouseDown
    ) {
        return false;
    }
    let key_is_sheet = f.has_key_window && f.key_is_sheet;
    if !f.app_is_active
        || f.app_is_modal
        || f.window_is_key
        || !f.can_become_key
        || f.has_attached_sheet
        || key_is_sheet
    {
        return false;
    }
    let other_key = f.has_key_window && !f.key_is_window;
    if other_key && f.key_descends_from_window {
        return true;
    }
    if f.command || (f.has_main_window && !f.main_is_window) {
        return false;
    }
    if !other_key {
        return true;
    }
    f.key_is_panel && f.key_is_top
}

/// `window.firstClick` `FirstClickFacts` → bool.
pub(super) fn op_first_click(request: &Value) -> OpResult {
    run(request, |f: FirstClickFacts| takes_first_click(&f))
}

// MARK: TitlebarDragPolicy

/// What a left mouse-down in the titlebar band does (`TitlebarPress`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TitlebarPress {
    MovesWindow,
    StaysPut,
}

/// `TitlebarDragPolicy.bandRect(in:)` (TitlebarDragPolicy.swift:45-51): `content` is the content
/// view's bounds in window coordinates, `layout_max_y` is `contentLayoutRect.maxY`.
pub fn band_rect(content: &Rect, layout_max_y: f64) -> Rect {
    if content.max_y() <= layout_max_y {
        return Rect::default();
    }
    Rect::new(content.min_x(), layout_max_y, content.width, content.max_y() - layout_max_y)
}

/// `topRowContains` (TitlebarDragPolicy.swift:55-59): the row is `max(tabStripHeight,
/// titlebarHeight)` (`Metrics`, by density).
pub fn top_row_contains(
    point: Point,
    band: &Rect,
    tab_strip_height: f64,
    titlebar_height: f64,
) -> bool {
    let row = tab_strip_height.max(titlebar_height);
    band.height > 0.0 && point.y >= band.min_y().min(band.max_y() - row)
}

/// A view on the hit chain, from the hit view up.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HitView {
    /// A `TitlebarPressDeciding` view's answer at the point.
    pub decides: Option<TitlebarPress>,
    /// An `NSControl`.
    pub is_control: bool,
    /// `mouseDownCanMoveWindow`.
    pub can_move_window: bool,
    /// The window's content view (the walk stops there).
    pub is_content_view: bool,
}

/// `TitlebarDragPolicy.decide(at:in:)` (TitlebarDragPolicy.swift:62-78). `chain` is empty when the
/// hit test found no view.
pub fn titlebar_press(
    point: Point,
    band: &Rect,
    top_row: bool,
    chain: &[HitView],
) -> TitlebarPress {
    if !top_row || chain.is_empty() {
        return TitlebarPress::StaysPut;
    }
    let mut background = true;
    let mut reached_content = false;
    for view in chain {
        if let Some(decided) = view.decides {
            return decided;
        }
        if view.is_control || !view.can_move_window {
            background = false;
        }
        if view.is_content_view {
            reached_content = true;
            break;
        }
    }
    if !reached_content || !band.contains(point) {
        return TitlebarPress::StaysPut;
    }
    if background { TitlebarPress::MovesWindow } else { TitlebarPress::StaysPut }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BandRequest {
    content: Rect,
    layout_max_y: f64,
}

/// `window.titlebarBand` `{content, layoutMaxY}` → rect.
pub(super) fn op_titlebar_band(request: &Value) -> OpResult {
    run(request, |r: BandRequest| band_rect(&r.content, r.layout_max_y))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TopRowRequest {
    point: Point,
    band: Rect,
    tab_strip_height: f64,
    titlebar_height: f64,
}

/// `window.titlebarTopRowContains` `{point, band, tabStripHeight, titlebarHeight}` → bool.
pub(super) fn op_titlebar_top_row_contains(request: &Value) -> OpResult {
    run(request, |r: TopRowRequest| {
        top_row_contains(r.point, &r.band, r.tab_strip_height, r.titlebar_height)
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PressRequest {
    point: Point,
    band: Rect,
    tab_strip_height: f64,
    titlebar_height: f64,
    #[serde(default)]
    chain: Vec<HitView>,
}

/// `window.titlebarPress` `{point, band, tabStripHeight, titlebarHeight, chain}` → `"movesWindow"` |
/// `"staysPut"`.
pub(super) fn op_titlebar_press(request: &Value) -> OpResult {
    run(request, |r: PressRequest| {
        let top_row = top_row_contains(r.point, &r.band, r.tab_strip_height, r.titlebar_height);
        titlebar_press(r.point, &r.band, top_row, &r.chain)
    })
}

// MARK: WindowDrawPolicy

/// `SurfacePause` (Windows/WindowDrawPolicy.swift): its raw values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SurfacePause {
    NotInWindow,
    WindowOccluded,
    Hidden,
    Parked,
    Suspended,
}

/// `SurfaceDrawInputs`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SurfaceDrawInputs {
    pub in_window: bool,
    pub window_visible: bool,
    pub hidden: bool,
    pub parked: bool,
    pub suspended: bool,
    pub forced: bool,
    pub draw_when_occluded: bool,
}

impl SurfaceDrawInputs {
    /// `pause`: why the surface does not draw.
    pub fn pause(&self) -> Option<SurfacePause> {
        if self.forced {
            return None;
        }
        if !self.in_window {
            return Some(SurfacePause::NotInWindow);
        }
        if self.hidden {
            return Some(SurfacePause::Hidden);
        }
        if self.parked {
            return Some(SurfacePause::Parked);
        }
        if self.suspended {
            return Some(SurfacePause::Suspended);
        }
        if !self.window_visible && !self.draw_when_occluded {
            return Some(SurfacePause::WindowOccluded);
        }
        None
    }

    /// `draws`.
    pub fn draws(&self) -> bool {
        self.pause().is_none()
    }
}

/// `WindowDrawPolicy.isAutomationLaunch` in a DEBUG build (a release build answers false).
pub fn is_automation_launch(environment: &BTreeMap<String, String>) -> bool {
    environment.get("CMUX_NEXT_NO_ACTIVATE").is_some_and(|v| v == "1")
        || environment.get("CMUX_NEXT_SOCKET_MODE").is_some_and(|v| v == "automation")
}

/// `WindowDrawPolicy.isDrawable`: `on_screen` is `None` without a window.
pub fn is_drawable(on_screen: Option<bool>, draws_when_occluded: bool) -> bool {
    on_screen.is_some_and(|on| on || draws_when_occluded)
}

#[derive(Serialize)]
struct PauseReply {
    pause: Option<SurfacePause>,
    draws: bool,
}

/// `window.surfacePause` `SurfaceDrawInputs` → `{pause, draws}`.
pub(super) fn op_surface_pause(request: &Value) -> OpResult {
    run(request, |i: SurfaceDrawInputs| PauseReply { pause: i.pause(), draws: i.draws() })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DrawableRequest {
    on_screen: Option<bool>,
    #[serde(default)]
    draws_when_occluded: bool,
}

/// `window.surfaceDrawable` `{onScreen?, drawsWhenOccluded}` → bool.
pub(super) fn op_surface_drawable(request: &Value) -> OpResult {
    run(request, |r: DrawableRequest| is_drawable(r.on_screen, r.draws_when_occluded))
}

#[derive(Deserialize)]
struct EnvironmentRequest {
    #[serde(default)]
    environment: BTreeMap<String, String>,
}

/// `window.automationLaunch` `{environment}` → bool (the DEBUG rule).
pub(super) fn op_automation_launch(request: &Value) -> OpResult {
    run(request, |r: EnvironmentRequest| is_automation_launch(&r.environment))
}

// MARK: ChildWindowPolicy

/// `ChildWindowPolicy.legacyPanels`.
pub const LEGACY_PANELS: &[&str] = &[
    "DividerMousePanel",
    "PalettePanel",
    "PageInfoPanel",
    "TabGroupEditorPanel",
    "HoverCardPanel",
    "NSPanel",
    "NotificationsPanel",
    "_NSPopoverWindow",
];

/// What `ChildWindowPolicy.allows(_:parent:)` reads of a child window.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ChildWindowFacts {
    pub is_page_window: bool,
    pub is_app_kit_chrome: bool,
    /// The child is the parent's overlay host panel.
    pub is_host_panel: bool,
    pub is_overlay_host_panel: bool,
    pub is_native_popup_panel: bool,
    /// `String(describing: type(of: child))`.
    pub class_name: String,
}

/// `ChildWindowPolicy.allows(_:parent:)`.
pub fn child_window_allows(f: &ChildWindowFacts) -> bool {
    f.is_page_window
        || f.is_app_kit_chrome
        || f.is_host_panel
        || f.is_overlay_host_panel
        || f.is_native_popup_panel
        || LEGACY_PANELS.contains(&f.class_name.as_str())
}

/// `ChildWindowPolicy.isStrict`.
pub fn child_window_strict(environment: &BTreeMap<String, String>) -> bool {
    environment.get("CMUX_NEXT_STRICT_CHILD_WINDOWS").is_some_and(|v| v == "1")
}

/// `window.childWindowAllows` `ChildWindowFacts` → bool.
pub(super) fn op_child_window_allows(request: &Value) -> OpResult {
    run(request, |f: ChildWindowFacts| child_window_allows(&f))
}

/// `window.childWindowStrict` `{environment}` → bool.
pub(super) fn op_child_window_strict(request: &Value) -> OpResult {
    run(request, |r: EnvironmentRequest| child_window_strict(&r.environment))
}

// MARK: ActiveAppKeyPanel

/// What reaches an `ActiveAppKeyPanel` (ActiveAppKeyPanel.swift:26-60).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum KeyPanelEvent {
    MakeKey,
    MakeKeyAndOrderFront,
    BecomeKey,
    OrderOut,
    /// `didBecomeKeyNotification` for another window while this panel is not key.
    KeyElsewhere,
}

/// What the panel does after a [`KeyPanelEvent`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KeyPanelStep {
    /// `super.makeKey()` / `super.makeKeyAndOrderFront`.
    pub makes_key: bool,
    /// `orderFront` without the keys.
    pub orders_front: bool,
    /// `onKeyElsewhere` fires.
    pub key_elsewhere: bool,
}

/// One step: `watching` is whether a key-elsewhere observer is out, `app_is_active` is
/// `canBecomeKey`.
pub fn key_panel_step(
    watching: &mut bool,
    app_is_active: bool,
    event: KeyPanelEvent,
) -> KeyPanelStep {
    let mut step = KeyPanelStep::default();
    match event {
        KeyPanelEvent::MakeKey | KeyPanelEvent::MakeKeyAndOrderFront if app_is_active => {
            step.makes_key = true;
        }
        KeyPanelEvent::MakeKey => *watching = true,
        KeyPanelEvent::MakeKeyAndOrderFront => {
            step.orders_front = true;
            *watching = true;
        }
        KeyPanelEvent::BecomeKey | KeyPanelEvent::OrderOut => *watching = false,
        KeyPanelEvent::KeyElsewhere => {
            if *watching {
                *watching = false;
                step.key_elsewhere = true;
            }
        }
    }
    step
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeyPanelRequest {
    #[serde(default)]
    watching: bool,
    app_is_active: bool,
    event: KeyPanelEvent,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct KeyPanelReply {
    watching: bool,
    #[serde(flatten)]
    step: KeyPanelStep,
}

/// `window.activeKeyPanelStep` `{watching, appIsActive, event}` → `{watching, makesKey,
/// ordersFront, keyElsewhere}`.
pub(super) fn op_active_key_panel_step(request: &Value) -> OpResult {
    run(request, |r: KeyPanelRequest| {
        let mut watching = r.watching;
        let step = key_panel_step(&mut watching, r.app_is_active, r.event);
        KeyPanelReply { watching, step }
    })
}
