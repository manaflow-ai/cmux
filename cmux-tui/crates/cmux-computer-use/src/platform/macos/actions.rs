//! The input half of the macOS desktop: each action picks the most
//! semantic route that can prove its target (an AX action or attribute
//! write, then events posted to the window's process) and refuses rather
//! than send input that could land in another window.

use super::ax::{Ax, ax_error};
use super::input::{self, Route};
use super::locked_keys::{FOCUS_UNREAD, focus_unread, locked, locked_key_route};
use super::sys::Cf;
use super::{MacDesktop, Target, keymap, readback, roles, workspace};
use crate::desktop::*;
use crate::keys::KeyCombo;
use crate::menus;

mod hand_back;
mod insert;
mod slider;
mod values;
mod web_field;

pub(super) use self::hand_back::reporting_hand_back;
use self::hand_back::*;
use self::insert::*;
pub(super) use self::slider::slider_value_at;
use self::slider::*;
use self::values::*;
pub(super) use self::values::{perform_action, set_value};
use self::web_field::*;
pub(super) use self::web_field::{
    chromium, show_web_content, wait_web_content, web_value_eligible, web_value_write,
};

/// The AX actions a plain click maps to, in order of preference.
fn press_actions(button: Button) -> &'static [&'static str] {
    match button {
        Button::Left => &["AXPress", "AXConfirm", "AXPick"],
        Button::Right => &["AXShowMenu"],
        Button::Middle => &[],
    }
}

fn route_name(ax_action: &str) -> String {
    format!("ax_{}", roles::snake(ax_action))
}

/// `confirmed` when the element's value changed (read again after the
/// settle), else `delivered`.
/// `effects`: what a press on it must show elsewhere, read before the
/// press ([`press_effects`]).
fn outcome_after(
    d: &MacDesktop,
    route: &str,
    action: &str,
    before: Option<readback::Known<String>>,
    el: &Ax,
    effects: Option<readback::Check>,
) -> ActionOutcome {
    // Read strictly: a failed read is no value change and no baseline.
    let after = el.try_value_text().ok().flatten();
    let role = el.string("AXRole").unwrap_or_default();
    // What the press asks of the value: a direction for increment and
    // decrement, a selected radio button, else any other value (a toggle).
    let wanted = match action {
        "AXIncrement" => readback::Wanted::Direction(1.0),
        "AXDecrement" => readback::Wanted::Direction(-1.0),
        _ if role == "AXRadioButton" => readback::Wanted::from_request("1"),
        _ => readback::Wanted::Other,
    };
    let baseline = before.as_ref().filter(|b| !b.get().is_empty());
    let mut out = match (baseline, &after) {
        (Some(b), Some(a))
            if readback::wanted_reached(b.get(), a, &wanted, readback::tolerance_for(el, 0.0))
                && a != b.get() =>
        {
            let mut out = ActionOutcome::confirmed(route);
            out.expect = d.keep_check(Some(readback::Check::value_from(el, b, wanted, 0.0)));
            out
        }
        // A radio button already on stays on when pressed: done already,
        // not "no effect" (the read-back states no change).
        (Some(b), _) if roles::press_already_done(&role, action, b.get()) => {
            let mut out = ActionOutcome::delivered(route);
            out.expect = d.keep_check(Some(readback::Check::value_from(el, b, wanted, 0.0)));
            out
        }
        _ => {
            let mut out = ActionOutcome::delivered(route);
            out.expect = d.keep_check(effects);
            out
        }
    };
    // A value control (a checkbox, radio button, switch, disclosure
    // triangle, stepper, slider) pressed, incremented or decremented shows
    // it in its value; a button, a confirm or cancel, a custom action may
    // act where nothing shows.
    if baseline.is_some()
        && roles::press_shows_value(&role, el.string("AXSubrole").as_deref(), action)
    {
        out = out.showing("value");
    }
    if let Some(frame) = el.frame() {
        out = out.at(roles::center(&frame));
    }
    out
}

/// How long a foreground action waits for its app to become the active app.
const RAISE_WAIT: std::time::Duration = std::time::Duration::from_millis(1000);
/// How many times a foreground action asks its app to come forward.
const RAISE_ASKS: usize = 2;

impl MacDesktop {
    /// Raises the window and its app for a Foreground delivery. This is the
    /// only path that changes what is in front, and only when asked.
    fn raise(&self, t: &Target) -> DResult<()> {
        // AXFrontmost asks the app to activate; the window server makes it
        // the active app a little later (and may refuse under cooperative
        // activation). System-wide input (the HID tap) goes to whatever is
        // really active, so wait for the app's activation notification, up to
        // RAISE_WAIT, and refuse rather than send input elsewhere. Asking is
        // no input, so an app that did not come forward is asked once more
        // before the refusal.
        let pid = t.window.pid;
        for _ in 0..RAISE_ASKS {
            let (app, win) = self.ax_window(t)?;
            win.perform("AXRaise").map_err(|e| ax_error(e, "raising the window"))?;
            if let Some(yes) = Cf::boolean(true) {
                app.set("AXFrontmost", &yes)
                    .map_err(|e| ax_error(e, "bringing the app forward"))?;
            }
            if super::ax::wait_activated(pid, RAISE_WAIT, &|| super::frontmost_pid() == Some(pid)) {
                return Ok(());
            }
        }
        Err(DesktopError::Unsupported(format!(
            "window {}'s app did not come to the front when asked twice (macOS may hold another app active), so system-wide input would reach another app and nothing was sent; use delivery background",
            t.window.id
        )))
    }

    /// The route for pointer events into a window: its process, never the
    /// HID tap, which moves the person's pointer (input.rs).
    fn pointer_route(&self, t: &Target, delivery: Delivery) -> DResult<Route> {
        self.require_input()?;
        match delivery {
            Delivery::Foreground => {
                super::refuse_if_locked("foreground input")?;
                self.raise(t)?;
                Ok(Route::Pid { pid: t.window.pid, window: t.window.id })
            }
            Delivery::Background if t.window.on_screen => {
                Ok(Route::Pid { pid: t.window.pid, window: t.window.id })
            }
            Delivery::Background => Err(DesktopError::Unsupported(format!(
                "window {} is not on screen (minimized, hidden or on another Space); pointer events cannot reach it. Use element_id targets",
                t.window.id
            ))),
        }
    }

    /// A menu item of the app's menu bar runs against the app's key window,
    /// so it is pressed only when the target window is that window (or keys
    /// would reach it, see key_route); one that opens a submenu is refused
    /// (it would open a menu), and one the deny list blocks is refused.
    fn check_menu_item(&self, t: &Target, el: &Ax, delivery: Delivery) -> DResult<()> {
        // Read strictly: an element whose place cannot be read is not
        // let past the menu checks as if it were not a menu item.
        // An app that did not answer is asked again for a moment first.
        match crate::reread::reread(crate::reread::REREAD_WAIT, || super::ax::try_in_menu_bar(el)) {
            Some(false) => return Ok(()),
            Some(true) => {}
            None => return Err(DesktopError::Unsupported(roles::MENU_PLACE_UNREAD.into())),
        }
        let role = el.string("AXRole").unwrap_or_default();
        let has_submenu = el
            .elements("AXChildren")
            .iter()
            .any(|c| c.string("AXRole").as_deref() == Some("AXMenu"));
        if let Some(why) = roles::submenu_refusal(&role, has_submenu) {
            return Err(DesktopError::Unsupported(why.into()));
        }
        let title =
            match crate::reread::reread_result(crate::reread::REREAD_WAIT, || el.attr("AXTitle")) {
                Ok(v) => v.and_then(|v| v.as_string()).unwrap_or_default(),
                // Unreadable: refused, whatever the deny list, with its own reason.
                Err(_) => {
                    return Err(DesktopError::Unsupported(menus::UNREADABLE_ITEM_REFUSAL.into()));
                }
            };
        let mut check = self.menu_item_check_titled(el, &title);
        // The app names are still loading (just after start): checked again
        // once they are, within NAMES_WAIT.
        if check == roles::ItemCheck::Unknown && workspace::app_names_ready_soon() {
            check = self.menu_item_check_titled(el, &title);
        }
        if check == roles::ItemCheck::Unknown {
            return Err(DesktopError::Unsupported(menus::APP_NAMES_LOADING.into()));
        }
        if check == roles::ItemCheck::Unplaced {
            return Err(DesktopError::Unsupported(menus::UNREADABLE_ITEM_REFUSAL.into()));
        }
        if check == roles::ItemCheck::Blocked {
            return Err(DesktopError::Unsupported(menus::block_message(
                menus::BlockReason::Denied,
                None,
            )));
        }
        // Menu commands act on the app's key window: the same rule as keys.
        // In the foreground the window is raised first (it becomes the key
        // window), as for keys.
        self.key_route(t, delivery).map(|_| ())
    }

    /// The route for key events. Keys posted to a process go to its key
    /// window, so in the background they are sent only when the target is
    /// that window or the app's only window.
    pub(super) fn key_route(&self, t: &Target, delivery: Delivery) -> DResult<Route> {
        // Which window has the keys is read again for a moment when the app
        // did not answer (it may be activating); nothing is sent meanwhile.
        crate::reread::reread_result(crate::reread::REREAD_WAIT, || {
            match self.key_route_once(t, delivery) {
                Err(DesktopError::Unsupported(why)) if why.starts_with(FOCUS_UNREAD) => {
                    Err(DesktopError::Unsupported(why))
                }
                Err(other) => Ok(Err(other)),
                Ok(route) => Ok(Ok(route)),
            }
        })
        .unwrap_or_else(Err)
    }

    fn key_route_once(&self, t: &Target, delivery: Delivery) -> DResult<Route> {
        self.require_input()?;
        if delivery == Delivery::Foreground {
            super::refuse_if_locked("foreground input")?;
            self.raise(t)?;
            // Raising does not prove the window takes keys: an app-modal alert,
            // a sheet or a floating panel of the app can stay its key window,
            // and keys (or a menu command such as Close or Delete) would act
            // there instead. Refused only when the app names a different focused
            // window: an app just activated may report none yet, and some apps
            // (not AppKit) do not report one at all; those are typed into, as
            // the person's keys would be.
            let (app, win) = self.ax_window(t)?;
            let focused = app.try_element("AXFocusedWindow").map_err(|_| focus_unread(t))?;
            if focused.is_some_and(|f| !f.same(&win)) {
                return Err(DesktopError::Unsupported(format!(
                    "window {} did not become the app's key window when raised (an alert, sheet or panel of the app has it), so keys would reach another window; take a screenshot of the app and deal with that window first",
                    t.window.id
                )));
            }
            return Ok(Route::Hid);
        }
        let (app, win) = match self.ax_window(t) {
            Err(DesktopError::TargetNotFound(_)) if locked() => return locked_key_route(t),
            found => found?,
        };
        // Read strictly: which window has the keys must be known.
        let focused = app.try_element("AXFocusedWindow").map_err(|_| focus_unread(t))?;
        let is_key = focused.as_ref().is_some_and(|f| f.same(&win));
        // Count the windows keys could go to instead: standard, not minimized.
        // Apps keep hidden helper windows (Safari lists 8 with one visible),
        // and counting those refused keys to an app's only real window.
        // Read strictly: a window that cannot be read may be the key one.
        let mut windows = 0;
        for w in app.try_elements("AXWindows").map_err(|_| focus_unread(t))? {
            let standard = w.try_string("AXSubrole").map_err(|_| focus_unread(t))?.as_deref()
                == Some("AXStandardWindow");
            let minimized = w.try_bool("AXMinimized").map_err(|_| focus_unread(t))? == Some(true);
            if standard && !minimized {
                windows += 1;
            }
        }
        let target_is_standard =
            win.try_string("AXSubrole").map_err(|_| focus_unread(t))?.as_deref()
                == Some("AXStandardWindow");
        // Keys go to the key window. When the target is not it, send them only
        // if the app has no key window that could take them instead: none, or
        // one that is minimized or hidden. A dialog or panel as key window (a
        // Save sheet's alert, a floating panel) would get them otherwise.
        let other_key_window = match &focused {
            Some(f) if !f.same(&win) => {
                f.try_bool("AXMinimized").map_err(|_| focus_unread(t))? != Some(true)
            }
            _ => false,
        };
        if roles::keys_reach_target(is_key, windows, target_is_standard, other_key_window) {
            return Ok(Route::Pid { pid: t.window.pid, window: t.window.id });
        }
        // An inline editor over the target (Finder's rename field) has the
        // app's keys and no window of its own: keys for the target go there,
        // as the person's would.
        if focused.is_none() && overlay_editor_over(&app, &win, t) {
            return Ok(Route::Pid { pid: t.window.pid, window: t.window.id });
        }
        // The key window is another agent's: it is not taken from them.
        if let Some((id, label)) = focused
            .as_ref()
            .and_then(Ax::window_id)
            .and_then(|id| crate::leases::held_by_other(&id.to_string()).map(|label| (id, label)))
        {
            return Err(DesktopError::Unsupported(format!(
                "window {} is not its app's key window, and the key window {id} is another agent's ({label}): keys would reach that agent's page, so nothing was sent. Use type_text with element_id, set_value or perform_action (they need no key window), or open a window of your own with press_key cmd+n",
                t.window.id
            )));
        }
        Err(DesktopError::Unsupported(format!(
            "the app has {windows} windows and window {} is not its key window, so keys sent in the background would reach another window. Use type_text with element_id, set_value or perform_action, or delivery foreground",
            t.window.id
        )))
    }
}

/// Whether the app's focused element is an inline editor lying over the
/// target window ([`roles::keys_reach_overlay_editor`]); unreadable: no.
fn overlay_editor_over(app: &Ax, win: &Ax, t: &Target) -> bool {
    let main_is_target =
        app.try_element("AXMainWindow").ok().flatten().is_some_and(|m| m.same(win));
    let editor = app.try_element("AXFocusedUIElement").ok().flatten().and_then(|el| {
        let in_other_window = match el.try_element("AXWindow") {
            Ok(Some(w)) => !w.same(win),
            Ok(None) => false,
            // Unreadable: it may be another window's.
            Err(_) => return None,
        };
        Some(roles::OverlayEditor {
            role: el.string("AXRole").unwrap_or_default(),
            in_other_window,
            frame: el.frame(),
        })
    });
    roles::keys_reach_overlay_editor(false, main_is_target, editor.as_ref(), &t.window.frame)
}

impl MacDesktop {
    /// A point of the window, or why it is not one.
    fn point_in(&self, t: &Target, p: Point) -> DResult<Point> {
        if !roles::contains(&t.window.frame, p) {
            return Err(DesktopError::TargetNotFound(format!(
                "point ({:.0}, {:.0}) is outside window {}",
                p.x, p.y, t.window.id
            )));
        }
        Ok(roles::clamp_into(&t.window.frame, p))
    }

    fn element_center(&self, t: &Target, element_id: &str) -> DResult<Point> {
        let el = self.element(t, element_id)?;
        let frame = el.frame().ok_or_else(|| {
            DesktopError::Unsupported(format!("element {element_id} has no frame to aim at"))
        })?;
        self.point_in(t, roles::center(&frame))
    }

    /// The window's focused element, when it is inside this window.
    pub(super) fn focused_in(&self, t: &Target) -> Option<Ax> {
        let (app, win) = self.ax_window(t).ok()?;
        let el = app.element("AXFocusedUIElement")?;
        el.element("AXWindow").filter(|w| w.same(&win)).map(|_| el)
    }

    /// Whether the window's app is the frontmost app, where the person's
    /// keys and caret are.
    pub(super) fn is_persons_app(&self, t: &Target) -> bool {
        // The person's app: the active app or the one with the keyboard (a
        // non-activating panel); either unreadable counts as the person's
        // (fail closed).
        let pid = t.window.pid;
        super::active_pid().is_none_or(|p| p == pid)
            || super::frontmost_pid().is_none_or(|p| p == pid)
    }

    /// Whether a background activation of `el` opens a menu, and whether
    /// that may happen ([`crate::menus`]): `Ok(None)` opens none,
    /// `Ok(Some(role))` opens one the setting allows; a menu bar menu, or
    /// any menu under `refuse`, is refused.
    fn menu_gate(&self, el: &Ax) -> DResult<Option<String>> {
        let Some(role) = menu_role(el)? else { return Ok(None) };
        if roles::is_menu_bar(&role) {
            return Err(DesktopError::Unsupported(menus::MENU_BAR_REFUSAL.into()));
        }
        if !self.menu_policy().opens() {
            return Err(DesktopError::Unsupported(roles::menu_refusal(&role)));
        }
        Ok(Some(role))
    }

    /// Refuses a context menu under `refuse`.
    fn context_menu_allowed(&self) -> DResult<()> {
        if self.menu_policy().opens() {
            Ok(())
        } else {
            Err(DesktopError::Unsupported(roles::CONTEXT_MENU_REFUSAL.into()))
        }
    }

    /// Refuses keys or text that open a focused pop-up's menu (Space, Return,
    /// arrows) where [`Self::menu_gate`] would. An editable combo box only
    /// types them.
    fn refuse_menu_keys(&self, el: &Ax) -> DResult<()> {
        match menu_role(el)? {
            Some(role) if role != "AXComboBox" => {
                // A menu opened by a key would skip the keyboard guard and
                // the open-menu record: refuse in both modes, naming what works.
                self.menu_gate(el)?;
                Err(DesktopError::Unsupported(menus::MENU_KEYS_REFUSAL.into()))
            }
            _ => Ok(()),
        }
    }

    /// The menu-opening element a background pointer click at `at` would
    /// land on (the app's own hit test, then a few ancestors: the click may
    /// hit a pop-up's inner cell or text), refused as [`Self::menu_gate`]
    /// says; a menu item there that leads to a denied app is refused too.
    fn menu_at(&self, t: &Target, at: Point) -> DResult<Option<Ax>> {
        // A hit test that fails says nothing about a menu there: refused.
        let Some(hit) = crate::reread::reread(crate::reread::REREAD_WAIT, || {
            Ax::application(t.window.pid).and_then(|app| app.element_at(at.x, at.y))
        }) else {
            return Err(DesktopError::Unsupported(roles::MENU_UNREAD_REFUSAL.into()));
        };
        let mut el = Some(hit);
        for _ in 0..4 {
            let Some(current) = el else { break };
            self.refuse_denied_item(&current)?;
            if self.menu_gate(&current)?.is_some() {
                return Ok(Some(current));
            }
            // Read strictly: a parent that cannot be read may be the opener.
            el = current
                .try_element("AXParent")
                .map_err(|_| DesktopError::Unsupported(roles::MENU_UNREAD_REFUSAL.into()))?;
        }
        Ok(None)
    }

    /// Refuses a point whose element (or an ancestor) is a menu item that
    /// leads to a denied app.
    fn refuse_denied_at(&self, t: &Target, at: Point) -> DResult<()> {
        // A point on the recorded menu's window is hit-tested in that
        // window's owner (a System Settings pane draws its menus in a
        // helper process); there, a point that reaches no readable menu
        // item is refused, whatever the deny list.
        // A submenu opened later shows in a window of the same owner at the
        // menu layer: it counts as the menu's too.
        let on_menu = self.recorded_menu().and_then(|(_, windows)| {
            let screen = super::cgwindows::on_screen();
            let owners: Vec<i32> =
                screen.iter().filter(|w| windows.contains(&w.id)).map(|w| w.pid).collect();
            screen.into_iter().find(|w| {
                (windows.contains(&w.id) || (w.layer == MENU_LAYER && owners.contains(&w.pid)))
                    && roles::contains(&w.frame, at)
            })
        });
        let pid = on_menu.as_ref().map_or(t.window.pid, |w| w.pid);
        // Read strictly: a failed hit test or read may hide a denied item.
        let unread = || DesktopError::Unsupported(roles::MENU_UNREAD_REFUSAL.into());
        let mut el = Some(
            Ax::application(pid).and_then(|app| app.element_at(at.x, at.y)).ok_or_else(unread)?,
        );
        let mut found_item = false;
        for _ in 0..4 {
            let Some(current) = el else { break };
            let role = current.try_string("AXRole").map_err(|_| unread())?;
            found_item |= role.as_deref() == Some("AXMenuItem");
            self.refuse_denied_item(&current)?;
            self.refuse_submenu_open(&current)?;
            el = current.try_element("AXParent").map_err(|_| unread())?;
        }
        if on_menu.is_some() && !found_item {
            return Err(DesktopError::Unsupported(menus::NO_MENU_ITEM_AT_POINT.into()));
        }
        Ok(())
    }

    /// Opens the menu of `el` (which [`Self::menu_gate`] allowed) and leaves
    /// it open with its items in the result.
    fn open_menu_of(&self, t: &Target, el: &Ax, element: &str) -> DResult<ActionOutcome> {
        self.refuse_left_open_in_persons_app(t)?;
        let action = roles::open_action(&el.actions()).ok_or_else(|| {
            DesktopError::Unsupported(format!(
                "element {element} has no press or show-menu action to open its menu"
            ))
        })?;
        self.open_and_list(t, el, action)
    }
}

/// The window layer of pop-up and context menus (`NSPopUpMenuWindowLevel`).
const MENU_LAYER: i64 = 101;

/// Roles that might open a menu; anything else needs no further reads.
const MENU_CANDIDATES: &[&str] =
    &["AXPopUpButton", "AXMenuButton", "AXComboBox", "AXMenuBarItem", "AXMenuExtra"];

/// The element's role when activating it opens a menu ([`roles::opens_menu`]).
/// Read strictly: an unreadable role, or children that cannot be read, may
/// be a menu opener, and are refused (`Err`) rather than let through.
fn menu_role(el: &Ax) -> DResult<Option<String>> {
    // A read the app did not answer is read again for a moment first.
    crate::reread::reread_result(crate::reread::REREAD_WAIT, || menu_role_once(el))
}

fn menu_role_once(el: &Ax) -> DResult<Option<String>> {
    let unread = || DesktopError::Unsupported(roles::MENU_UNREAD_REFUSAL.into());
    let Some(role) = el.try_string("AXRole").map_err(|_| unread())? else { return Ok(None) };
    if !MENU_CANDIDATES.contains(&role.as_str()) {
        return Ok(None);
    }
    let in_web = roles::menu_gate_web(in_web_area(el));
    let has_menu = menu_of(el).ok_or_else(unread)?.is_some();
    Ok(roles::opens_menu(&role, in_web, has_menu).then_some(role))
}

/// Whether the element is, or sits inside, web content (an `AXWebArea`),
/// read strictly: a read that fails on the way, or a walk past its bound,
/// is `Unknown`, which each caller takes on its safe side.
pub(super) fn in_web_area(el: &Ax) -> roles::Web {
    roles::web_content(web_walk(el))
}

/// The roles from `el` up to its window (inclusive), or `None` when a read
/// failed or the walk ran past its bound.
/// Ends only at the window or the app: a missing parent or an unreadable
/// role on the way is unknown.
fn web_walk(el: &Ax) -> Option<Vec<String>> {
    let mut roles = Vec::new();
    let mut current = el.clone();
    for _ in 0..64 {
        let role = current.try_string("AXRole").ok()??;
        let end = matches!(role.as_str(), "AXWindow" | "AXApplication");
        roles.push(role);
        if end {
            return Some(roles);
        }
        current = current.try_element("AXParent").ok()??;
    }
    None
}

/// The menu a pop-up or menu button holds as its child, when it shows it
/// while closed.
/// `None` when the children or a role cannot be read; `Some(None)`: no menu.
fn menu_of(el: &Ax) -> Option<Option<Ax>> {
    for c in el.try_elements("AXChildren").ok()? {
        if c.try_string("AXRole").ok()?.as_deref() == Some("AXMenu") {
            return Some(Some(c));
        }
    }
    Some(None)
}

/// Whether a click opens a context menu: a right click, or a left click
/// with Control held (AppKit's context-menu gesture).
/// A click with `menu_item`: the menu it opens (a context menu for a right
/// click or control-click, else a pop-up's or menu button's) has the item
/// pressed and is closed in this one call. Pressed through accessibility
/// in either delivery: the menu is never left open.
fn click_menu_item(
    d: &MacDesktop,
    t: &Target,
    target: &PointerTarget,
    spec: &ClickSpec,
    value: &str,
) -> DResult<ActionOutcome> {
    if opens_context_menu(spec) {
        d.context_menu_allowed()?;
        return match target {
            PointerTarget::Point { point, .. } => {
                d.context_pick_at(t, d.point_in(t, *point)?, value)
            }
            PointerTarget::Element { element_id, .. } => {
                let el = d.element(t, element_id)?;
                if roles::is_menu_bar(&el.string("AXRole").unwrap_or_default()) {
                    return Err(DesktopError::Unsupported(menus::MENU_BAR_REFUSAL.into()));
                }
                if el.actions().iter().any(|a| a == "AXShowMenu") {
                    d.element_menu_pick(t, &el, value)
                } else {
                    d.context_pick_at(t, d.element_center(t, element_id)?, value)
                }
            }
        };
    }
    let (el, element_id) = match target {
        PointerTarget::Element { element_id, .. } => {
            (d.element(t, element_id)?, element_id.clone())
        }
        PointerTarget::Point { point, .. } => {
            let at = d.point_in(t, *point)?;
            let el = d.menu_at(t, at)?.ok_or_else(|| {
                DesktopError::Unsupported(
                    "menu_item needs a click that opens a menu: a right click or control-click, or a click on a pop-up or menu button".into(),
                )
            })?;
            (el, format!("at ({:.0}, {:.0})", at.x, at.y))
        }
    };
    if d.menu_gate(&el)?.is_none() {
        return Err(DesktopError::Unsupported(format!(
            "element {element_id} opens no menu; menu_item needs a right click or control-click, or a pop-up or menu button"
        )));
    }
    choose_menu_item(d, t, &el, &element_id, value)
}

fn opens_context_menu(spec: &ClickSpec) -> bool {
    spec.button == Button::Right
        || (spec.button == Button::Left && spec.modifiers.contains(&crate::keys::Modifier::Control))
}

fn click_point(
    d: &MacDesktop,
    t: &Target,
    point: Point,
    spec: &ClickSpec,
) -> DResult<ActionOutcome> {
    let at = d.point_in(t, point)?;
    // A foreground click first closes a menu left open in another app; one
    // that stays (Finder's context menu ignores Escape) floats over the
    // point. A click on a menu left open presses the item under it in either
    // delivery: a point there that is (or may be) a hidden item is refused.
    if spec.delivery != Delivery::Background {
        d.close_other_menus(t);
    }
    if spec.delivery != Delivery::Background || d.menu_open_in(t.window.pid) {
        d.refuse_denied_at(t, at)?;
    }
    if spec.delivery == Delivery::Background
        && let Some(el) = d.menu_at(t, at)?
    {
        return d.open_menu_of(t, &el, &format!("at ({:.0}, {:.0})", at.x, at.y));
    }
    // A plain background click on a control or a list row: what the point
    // hits is pressed or selected through accessibility, as cua-driver
    // does. A background window takes no first click on a control that does
    // not accept first mouse (Finder's list selects nothing), and AX needs no
    // pointer. Anything else (text, canvas, web content) gets the events.
    if spec.delivery == Delivery::Background
        && spec.button == Button::Left
        && spec.count <= 1
        && spec.modifiers.is_empty()
        && let Some(out) = ax_click_at(d, t, at)?
    {
        return Ok(out);
    }
    let route = d.pointer_route(t, spec.delivery)?;
    let pid = t.window.pid;
    unprimed(route, |p| {
        let flags = keymap::flags(&spec.modifiers);
        // Read under the posting lock, right before the post; readings that disagree post nothing.
        let front = super::aimed(pid)?;
        input::click(p, at, spec.button, spec.count, flags, spec.gap, front)
    })?;
    super::clicked_field::remember(d, t, at, spec.delivery);
    Ok(ActionOutcome::delivered(route.name()).at(at))
}

/// The element a background click at `at` acts on through accessibility:
/// the app's hit test at the point, kept only when it is inside the target
/// window. A label or image inside a control counts as the control.
fn ax_click_at(d: &MacDesktop, t: &Target, at: Point) -> DResult<Option<ActionOutcome>> {
    // A window off screen keeps refusing point clicks (pointer_route).
    if !roles::hit_usable(t.window.on_screen, true) {
        return Ok(None);
    }
    let Ok((app, win)) = d.ax_window(t) else { return Ok(None) };
    let Some(hit) = app.element_at(at.x, at.y) else { return Ok(None) };
    if !roles::hit_usable(true, hit.element("AXWindow").is_some_and(|w| w.same(&win))) {
        return Ok(None);
    }
    let mut el = hit;
    for _ in 0..2 {
        let role = el.string("AXRole").unwrap_or_default();
        if !roles::is_label_role(&role) {
            break;
        }
        match el.element("AXParent") {
            Some(parent) if roles::is_press_role(&parent.string("AXRole").unwrap_or_default()) => {
                el = parent;
            }
            _ => break,
        }
    }
    let role = el.string("AXRole").unwrap_or_default();
    let actions = el.actions();
    // A row already selected takes the click itself (an editable cell gets
    // its caret from the events); only an unselected row is selected.
    let unselected_row = selectable(&el).is_some_and(|row| row.bool("AXSelected") != Some(true));
    let denied = d.refuse_denied_item(&el);
    let blocked = denied.is_err();
    // Text: the caret goes where the click is, through accessibility; not
    // in a row (a click there selects the row, it does not start editing)
    // and not in the person's app (it would move their caret).
    if roles::caret_click_allowed(blocked, selectable(&el).is_some(), d.is_persons_app(t))
        && let Some(out) = caret_click(d, t, &el, at)?
    {
        return Ok(Some(out));
    }
    match roles::hit_click(&role, actions.iter().any(|a| a == "AXPress"), unselected_row, blocked) {
        roles::HitClick::Refuse => denied.map(|()| None),
        roles::HitClick::Press => {
            d.refuse_submenu_open(&el)?;
            let holder = value_holder(&el);
            let before = readback::Known::value(&holder);
            let effects = press_effects(&el, "AXPress");
            let mut out = match el.perform("AXPress") {
                Ok(()) => outcome_after(d, "ax_hit_press", "AXPress", before, &holder, effects),
                // Not taken at all: the events.
                Err(e) if roles::press_error_falls_back(e) => return Ok(None),
                // It may have run (a modal loop, a popped menu): no second click.
                Err(_) => {
                    let mut out = ActionOutcome::delivered("ax_hit_press");
                    out.note = "the app did not answer the press in time; it may have run (a dialog or menu it opened would hold it), so no click was posted after it".into();
                    out
                }
            };
            out.cursor_at = Some(at);
            Ok(Some(out))
        }
        roles::HitClick::Select => {
            let Some(row) = selectable(&el) else { return Ok(None) };
            let check = select_check(&row);
            if !select_only(&row) {
                return Ok(None);
            }
            let mut out = select_outcome(d, &row, check);
            out.cursor_at = Some(at);
            Ok(Some(out))
        }
        roles::HitClick::Events => Ok(None),
    }
}

/// The element whose value shows a press on `el`: `el` when it has a value,
/// else its stepper (an arrow of an AXIncrementor has none; the stepper's
/// value changes).
fn value_holder(el: &Ax) -> Ax {
    if el.value_text().is_some() {
        return el.clone();
    }
    el.element("AXParent")
        .filter(|p| p.string("AXRole").as_deref() == Some("AXIncrementor"))
        .unwrap_or_else(|| el.clone())
}

/// An editable text element (a text field or area, not a secure field, not
/// web content, whose page may handle clicks itself) that takes a selection
/// through accessibility.
fn ax_text(el: &Ax) -> bool {
    let role = el.string("AXRole").unwrap_or_default();
    roles::is_text_input(&role)
        && !roles::is_secure(&role, el.string("AXSubrole").as_deref())
        && el.settable("AXSelectedTextRange")
        && roles::native_route(in_web_area(el))
}

/// Runs AX writes to `pid`'s app while no other session's key-in-app scope
/// is open on it (under the same lock input takes): refused when one stays
/// open past the bound, nothing written.
fn ax_unprimed<T>(pid: i32, write: impl FnOnce() -> T) -> DResult<T> {
    super::activation::post_unprimed(Route::Pid { pid, window: 0 }, |_| write())
        .ok_or_else(|| DesktopError::Unsupported(super::activation::PRIMED_KEYS_REFUSAL.into()))
}

/// Read-backs of a delivered press on a button, after the settle: a sheet
/// or popover opening in its window, the sheet it is in closing, or a
/// digit button's digit ending the one text that changed (a calculator).
fn press_effects(el: &Ax, action: &str) -> Option<readback::Check> {
    if el.string("AXRole").as_deref() != Some("AXButton") || action != "AXPress" {
        return None;
    }
    let mut checks = Vec::new();
    if let Some(gone) = readback::Check::gone_of(el) {
        checks.push(gone);
    }
    if let Some(win) = el.element("AXWindow") {
        if let Some(opened) = readback::Check::opened(&win) {
            checks.push(opened);
        }
        // A "New …" button (Notes' New Note) adds a row to a list.
        let named_new = [el.string("AXTitle"), el.string("AXDescription")]
            .into_iter()
            .flatten()
            .any(|t| t.trim().starts_with("New "));
        if named_new && let Some(grew) = readback::Check::rows_grew_in(&win) {
            checks.push(grew);
        }
        if let Some(ch) = digit_of(el)
            && let Some(digit) = readback::Check::digit(&win, ch)
        {
            checks.push(digit);
        }
    }
    readback::Check::any(checks)
}

/// What a menu item titled `title` must show, read before it is pressed:
/// Save writes the window's document file; an item that makes something
/// new in a focused list leaves one new row selected.
fn item_effect(d: &MacDesktop, t: &Target, title: Option<&str>) -> Option<readback::Check> {
    let title = title?.trim();
    if title == "Save" {
        let (_, win) = d.ax_window(t).ok()?;
        return readback::Check::saved_doc(&win);
    }
    if title.starts_with("New ") {
        let list = d.focused_in(t).filter(|el| {
            matches!(el.string("AXRole").as_deref(), Some("AXTable" | "AXOutline" | "AXList"))
        })?;
        return readback::Check::new_row(&list);
    }
    None
}

/// A menu item's toggle read-back joined with what its title must show;
/// `None` when neither has a known baseline.
fn menu_checks(
    toggle: Option<readback::Check>,
    effect: Option<readback::Check>,
) -> Option<readback::Check> {
    readback::Check::any(toggle.into_iter().chain(effect).collect())
}

/// The digit a button types: its title or description is one digit.
fn digit_of(el: &Ax) -> Option<char> {
    [el.string("AXTitle"), el.string("AXDescription")]
        .into_iter()
        .flatten()
        .find_map(|t| roles::single_digit(&t))
}

/// What a pointer gesture done through AX writes (a caret, a text
/// selection, a scroll, a slider) may do in `pid`'s app.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum AxWrite<T> {
    /// Written; the write's result.
    Done(T),
    /// The app is the person's front app (or that cannot be read): nothing
    /// written, the events run instead (their caret or view would move).
    PersonsApp,
}

/// Runs `write` under `pid`'s input lock while no key-in-app scope is open
/// on the app (waiting at most `bound`; refused after it) and the app is
/// not the person's (`front_is_target`, read again under the lock).
pub(super) fn gated_in<T>(
    registry: &super::activation::Registry,
    pid: i32,
    bound: std::time::Duration,
    front_is_target: impl Fn() -> bool,
    write: impl FnOnce() -> T,
) -> DResult<AxWrite<T>> {
    if front_is_target() {
        return Ok(AxWrite::PersonsApp);
    }
    registry
        .post_unprimed(pid, 0, bound, |_| {
            if front_is_target() { AxWrite::PersonsApp } else { AxWrite::Done(write()) }
        })
        .ok_or_else(|| DesktopError::Unsupported(super::activation::PRIMED_KEYS_REFUSAL.into()))
}

/// [`gated_in`] on the process-wide registry, for `t`'s app.
fn gated<T>(d: &MacDesktop, t: &Target, write: impl FnOnce() -> T) -> DResult<AxWrite<T>> {
    gated_in(
        super::activation::registry(),
        t.window.pid,
        super::activation::WAIT_BOUND,
        || d.is_persons_app(t),
        write,
    )
}

/// Focuses `el` (when it is not) and selects `range` of its text: whether
/// both writes were taken.
fn focus_and_select(el: &Ax, range: super::sys::CFRange) -> bool {
    let focused = el.bool("AXFocused") == Some(true)
        || Cf::boolean(true).is_some_and(|yes| el.set("AXFocused", &yes).is_ok());
    focused && el.set_selected_range(range).is_ok()
}

/// A plain click in text puts the caret at the character under the point
/// (`AXRangeForPosition`) and focuses the element, as the click would; the
/// caret is read back, and again after the settle. Posted clicks do not
/// reach a background AppKit text view (macOS 27.0.1: TextEdit and the
/// fixture's text view kept their selection). `None` only before anything
/// was written: once a write was tried, no click is posted after it.
fn caret_click(d: &MacDesktop, t: &Target, el: &Ax, at: Point) -> DResult<Option<ActionOutcome>> {
    if !ax_text(el) {
        return Ok(None);
    }
    let Some(under) = el.range_for_position(at.x, at.y) else { return Ok(None) };
    let caret = super::sys::CFRange { location: under.location, length: 0 };
    // The baseline, before the write (unread: no read-back, uncertain).
    let check = readback::Check::range(el, caret);
    let AxWrite::Done(taken) = gated(d, t, || focus_and_select(el, caret))? else {
        return Ok(None);
    };
    let mut out = if taken && el.selected_range() == Some(caret) {
        ActionOutcome::confirmed("ax_caret")
    } else {
        let mut out = ActionOutcome::delivered("ax_caret");
        if !taken {
            out.note =
                "the caret could not be set through accessibility; no click was posted after it"
                    .into();
        }
        out
    };
    out.expect = d.keep_check(check);
    Ok(Some(out.showing("selection").at(at)))
}

/// A left drag from `from` to `to` inside one text element selects the text
/// between the two points through accessibility (read back, and again after
/// the settle). Not in the person's app (it would move their selection) and
/// not in a row (editable cells). `None` only before anything was written.
fn select_drag(
    d: &MacDesktop,
    t: &Target,
    from: Point,
    to: Point,
) -> DResult<Option<ActionOutcome>> {
    let Ok((app, win)) = d.ax_window(t) else { return Ok(None) };
    let Some(el) = app.element_at(from.x, from.y) else { return Ok(None) };
    if !el.element("AXWindow").is_some_and(|w| w.same(&win))
        || !ax_text(&el)
        || !roles::caret_click_allowed(false, selectable(&el).is_some(), d.is_persons_app(t))
        || !app.element_at(to.x, to.y).is_some_and(|end| end.same(&el))
    {
        return Ok(None);
    }
    let (Some(a), Some(b)) =
        (el.range_for_position(from.x, from.y), el.range_for_position(to.x, to.y))
    else {
        return Ok(None);
    };
    let (a, b) = (a.location, b.location);
    let range = super::sys::CFRange { location: a.min(b), length: (a - b).abs() };
    if range.length == 0 {
        return Ok(None);
    }
    let check = readback::Check::range(&el, range);
    let AxWrite::Done(taken) = gated(d, t, || focus_and_select(&el, range))? else {
        return Ok(None);
    };
    let mut out = if taken && el.selected_range() == Some(range) {
        ActionOutcome::confirmed("ax_select_text")
    } else {
        let mut out = ActionOutcome::delivered("ax_select_text");
        if !taken {
            out.note =
                "the selection could not be set through accessibility; no drag was posted after it"
                    .into();
        }
        out
    };
    out.expect = d.keep_check(check);
    Ok(Some(out.showing("selection").at(to)))
}

/// Makes a background app validate its menus against `t`'s window
/// ([`super::activation`]) and waits for `item` to be enabled; the scope
/// hands the window back when ended. Refused (nothing pressed) when the
/// item stays disabled: the command does not apply to that window.
fn enable_menu_item(
    d: &MacDesktop,
    t: &Target,
    item: &Ax,
    element_id: &str,
) -> DResult<(super::activation::KeyInApp<'static>, super::ax::TimeoutGuard)> {
    let title = item.string("AXTitle").unwrap_or_default();
    let key = key_in_app(d, t).ok_or_else(|| {
        DesktopError::Unsupported(format!(
            "menu item {title:?} ({element_id}) is disabled while its app is in the background, and the window could not be made the app's key window; nothing was pressed. A context menu runs in the background: click the window's content or an item in it with button right and menu_item, if it lists the command; else delivery foreground if it is allowed"
        ))
    })?;
    // Short reads; the item keeps them while the scope is open (the caller
    // presses it), and gets the long timeout back on every exit.
    let short = item.timeout_until_drop(
        super::activation::AX_TIMEOUT_IN_SCOPE,
        super::ax::MESSAGE_TIMEOUT_SECONDS,
    );
    // Only an AXEnabled read as true counts (unreadable: not enabled).
    if key.wait_until(super::activation::VALIDATE_WAIT, &|| item.bool("AXEnabled") == Some(true)) {
        return Ok((key, short));
    }
    drop(short);
    Err(DesktopError::Unsupported(format!(
        "menu item {title:?} ({element_id}) stays disabled with window {} as the app's key window: the command does not apply to it now, so nothing was pressed",
        t.window.id
    )))
}

/// The longest the app gets to take its window as key before the input.
const KEY_SETTLE: std::time::Duration = std::time::Duration::from_millis(250);

/// `t`'s window as its app's key window (to the app only), or `None` unless
/// the app reports it as its focused window within KEY_SETTLE (then the
/// scope is handed back at once).
fn key_in_app(_d: &MacDesktop, t: &Target) -> Option<super::activation::KeyInApp<'static>> {
    let key = super::activation::KeyInApp::enter(t.window.id, t.window.pid)?;
    key.wait_until(KEY_SETTLE, &|| focused_on_target(t)).then_some(key)
}

/// The read-back of selecting `row` alone, its baseline read now (before
/// the selection); `None` when its list or selection cannot be read.
fn select_check(row: &Ax) -> Option<readback::Check> {
    let list = row.try_element("AXParent").ok()??;
    readback::Check::selected(row, &list)
}

/// `confirmed` when the row reads back as the only selected one (and again
/// after the settle, through `check`, built before the selection).
fn select_outcome(d: &MacDesktop, row: &Ax, check: Option<readback::Check>) -> ActionOutcome {
    let mut out =
        if check.as_ref().is_some_and(readback::Check::states_change) && only_selected(row) {
            ActionOutcome::confirmed("ax_select")
        } else {
            ActionOutcome::delivered("ax_select")
        }
        .showing("selection");
    out.expect = d.keep_check(check);
    if let Some(frame) = row.frame() {
        out = out.at(roles::center(&frame));
    }
    out
}

pub(super) fn click(
    d: &MacDesktop,
    target: &PointerTarget,
    spec: &ClickSpec,
) -> DResult<ActionOutcome> {
    reporting_hand_back(|| click_inner(d, target, spec))
}

fn click_inner(d: &MacDesktop, target: &PointerTarget, spec: &ClickSpec) -> DResult<ActionOutcome> {
    let t = d.target(target.window_id())?;
    // menu_item: open the menu, press the item, close it, in this call.
    if let Some(value) = spec.menu_item.as_deref() {
        return click_menu_item(d, &t, target, spec, value);
    }
    if spec.delivery == Delivery::Background && opens_context_menu(spec) {
        d.context_menu_allowed()?;
        d.refuse_left_open_in_persons_app(&t)?;
        return match target {
            PointerTarget::Point { point, .. } => d.context_menu_at(&t, d.point_in(&t, *point)?),
            PointerTarget::Element { element_id, .. } => {
                let el = d.element(&t, element_id)?;
                if roles::is_menu_bar(&el.string("AXRole").unwrap_or_default()) {
                    return Err(DesktopError::Unsupported(menus::MENU_BAR_REFUSAL.into()));
                }
                if el.actions().iter().any(|a| a == "AXShowMenu") {
                    d.open_and_list(&t, &el, "AXShowMenu")
                } else {
                    d.context_menu_at(&t, d.element_center(&t, element_id)?)
                }
            }
        };
    }
    let element_id = match target {
        PointerTarget::Point { point, .. } => return click_point(d, &t, *point, spec),
        PointerTarget::Element { element_id, .. } => element_id,
    };
    let el = d.element(&t, element_id)?;
    d.refuse_submenu_open(&el)?;
    if spec.delivery == Delivery::Background {
        d.refuse_denied_item(&el)?;
        if d.menu_gate(&el)?.is_some() {
            return d.open_menu_of(&t, &el, element_id);
        }
    } else {
        d.refuse_denied_item(&el)?;
        d.close_other_menus(&t);
        // A menu that stays open may float over the element's center.
        if let Some(frame) = el.frame() {
            d.refuse_denied_at(&t, roles::center(&frame))?;
        }
    }
    d.check_menu_item(&t, &el, spec.delivery)?;
    // A menu bar item has no screen frame to click while its menu is closed:
    // after check_menu_item raised the window (foreground) it is pressed
    // through AX in either delivery.
    let in_menu_bar = super::ax::in_menu_bar(&el);
    // A background app has no key window, so a menu item that acts on one is
    // disabled; the target window is made the app's key window (to the app
    // only) until the press is done.
    let semantic = (spec.delivery == Delivery::Background || in_menu_bar)
        && spec.modifiers.is_empty()
        && spec.count <= 1;
    // Read before any scope opens: a click that cannot press never primes.
    let available = if semantic { el.actions() } else { Vec::new() };
    let has_press = press_actions(spec.button).iter().any(|a| available.iter().any(|x| x == a));
    // The item's short AX timeout while a scope is open; the long one comes
    // back when this drops, on every exit.
    let mut item_timeout: Option<super::ax::TimeoutGuard> = None;
    // The item's title before the scope: inside it only the title is read
    // again (the deny list, the protected apps and its place were checked
    // above and by prime_block_of, outside the scope).
    let mut title_before: Option<String> = None;
    let mut place_before: Option<super::ax::MenuContext> = None;
    // A menu bar item's title and check mark before any scope: read back
    // after the settle (a toggle changes one of them).
    let item_toggle = if in_menu_bar { readback::Check::menu_item(&el) } else { None };
    let item_effect = if in_menu_bar {
        item_effect(d, &t, el.try_string("AXTitle").ok().flatten().as_deref())
    } else {
        None
    };
    // A disabled item of an app that cannot be made to validate (the
    // person's front app, or the scope off) is not pressed: the press would
    // do nothing.
    if spec.delivery == Delivery::Background
        && in_menu_bar
        && semantic
        && el.bool("AXEnabled") == Some(false)
        && d.is_persons_app(&t)
    {
        let title = el.string("AXTitle").unwrap_or_default();
        return Err(DesktopError::Unsupported(format!(
            "menu item {title:?} ({element_id}) is disabled, so nothing was pressed"
        )));
    }
    let mut menu_key = if spec.delivery == Delivery::Background
        && in_menu_bar
        && el.bool("AXEnabled") == Some(false)
        && !d.is_persons_app(&t)
    {
        // Never made available: launch-list items and items that open or
        // reveal documents or apps (they can run a denied app).
        if let Some(why) = prime_block_of(&el, None) {
            return Err(DesktopError::Unsupported(why.into()));
        }
        roles::primed_click(true, has_press)
            .map_err(|why| DesktopError::Unsupported(why.into()))?;
        // Readable here: prime_block_of blocks an unreadable title.
        title_before = el.attr("AXTitle").ok().flatten().and_then(|v| v.as_string());
        // Its place, read before the scope: a title the app changes while
        // validating it is held to the deny list again without an AX read.
        place_before = super::ax::menu_context(&el);
        let (key, short) = enable_menu_item(d, &t, &el, element_id)?;
        item_timeout = Some(short);
        Some(key)
    } else {
        None
    };
    // An element in a row or cell that has no press action (a Finder file
    // name, System Settings' sidebar, table cells): a plain click selects
    // its row, so the row is selected through accessibility. Before the
    // element's own AXConfirm or AXOpen: those confirm an edit or open the
    // item, which a single click does not (Finder's AXConfirm on a name did
    // nothing at all).
    if semantic
        && spec.button == Button::Left
        && !available.iter().any(|a| a == "AXPress")
        && let Some(row) = selectable(&el)
    {
        let check = select_check(&row);
        if select_only(&row) {
            return Ok(select_outcome(d, &row, check));
        }
    }
    if semantic
        && let Some(action) =
            press_actions(spec.button).iter().find(|a| available.iter().any(|x| x == *a))
    {
        // In a scope: focus still on the target, the item's title as before
        // or a new one the deny list allows (short reads), then live (not stopped, not past its bound, the
        // person did not switch to the app) last, right before the press.
        if let Some(key) = menu_key.as_ref() {
            let title_now = el.attr("AXTitle").ok().flatten().and_then(|v| v.as_string());
            if let Err(why) = roles::primed_press(true, focused_on_target(&t), false)
                .and_then(|()| {
                    roles::same_or_allowed(title_before.as_deref(), title_now.as_deref(), |now| {
                        d.menu_item_check_in(place_before.as_ref(), now, &workspace::apps_named)
                    })
                })
                .and_then(|()| roles::primed_press(key.live(), true, false))
            {
                return Err(scope_refusal(menu_key.take(), why));
            }
        }
        // No value read inside a scope (the item has none to compare).
        let primed_press = menu_key.is_some();
        let before = if menu_key.is_some() { None } else { readback::Known::value(&el) };
        // Read before the press: effects and frame (fallback if press dismisses/moves it).
        let pre_frame = (!in_menu_bar).then(|| el.frame()).flatten();
        let effects = if menu_key.is_some() { None } else { press_effects(&el, action) };
        let mut out = match el.perform(action) {
            Ok(()) if menu_key.is_some() => ActionOutcome::delivered(&route_name(action)),
            Ok(()) => outcome_after(d, &route_name(action), action, before, &el, effects),
            Err(e) if roles::press_error_falls_back(e) => {
                let err = ax_error(e, &format!("element {element_id}"));
                return Err(with_hand_back(err, menu_key.take()));
            }
            // Timeout/cannot-complete may return after the press opened a dialog.
            Err(_) => press_outcome(Err(super::sys::AX_CANNOT_COMPLETE), &route_name(action))?,
        };
        drop(item_timeout.take());
        // Closed menu bar items report off-screen frames: no cursor there.
        if in_menu_bar {
            out.cursor_at = None;
        } else if out.cursor_at.is_none() {
            out.cursor_at = pre_frame.as_ref().map(roles::center);
        }
        // Not after a scope: validation/primed presses stay uncertain.
        if in_menu_bar && out.evidence != "confirmed" && menu_key.is_none() && !primed_press {
            out.expect = d.keep_check(menu_checks(item_toggle, item_effect));
        }
        // AXPress runs the item's action before it returns: hand back now.
        if let Some(key) = menu_key.take()
            && key.end() == super::activation::Ended::HandBackFailed
        {
            super::activation::append_note(&mut out.note, super::activation::HAND_BACK_FAILED);
        }
        return Ok(out);
    }
    let center = d.element_center(&t, element_id)?;
    let mut out = click_point(d, &t, center, spec)?;
    if semantic {
        out.note = "the element has no press action; clicked its center".into();
    }
    Ok(out)
}

pub(super) fn type_text(
    d: &MacDesktop,
    window_id: &str,
    element_id: Option<&str>,
    text: &str,
    delivery: Delivery,
) -> DResult<ActionOutcome> {
    let t = d.target(window_id)?;
    let (target, named) = match element_id {
        Some(id) => (Some(d.element(&t, id)?), true),
        None => super::clicked_field::unnamed_target(d, &t),
    };
    let has_keys = text.contains(['\n', '\r', '\t']);
    // A secure field hides what it holds, so an agent that cannot tell its
    // text landed types it again and the password doubles. Typing into one
    // replaces its value instead (set_value: cleared, set once, read back by
    // its length), so the same call made twice leaves the same password.
    if let (Some(el), Some(id)) = (&target, element_id)
        && roles::secure_text_is_set(
            &el.string("AXRole").unwrap_or_default(),
            el.string("AXSubrole").as_deref(),
            has_keys,
            delivery == Delivery::Background,
        )
    {
        match set_value(d, window_id, id, text) {
            Ok(out) => return Ok(out),
            // Refused before anything was written: typed as before.
            Err(DesktopError::Unsupported(_)) => {}
            Err(e) => return Err(e),
        }
    }
    // Plain text typed into a text element shows in its value; into
    // anything else (a canvas, a calculator's keypad) it may not show.
    let shows_text = !has_keys && target.as_ref().is_some_and(is_text_element);
    // A WebKit web field typed into with keys: its caret is written again
    // after them (settle_web_caret).
    let mut web_keys_into: Option<Ax> = None;
    if let Some(el) = &target {
        // Web content (and a browser's fields) take an AX insert and ignore
        // it: posted keys go there directly, gated as always, read back at
        // the caret; nothing was written, so nothing can be typed twice.
        let route = roles::insert_route(
            !roles::native_route(in_web_area(el)),
            roles::is_browser(app_bundle(&t).as_deref()),
        );
        if delivery == Delivery::Background
            && !has_keys
            && route == roles::InsertRoute::Ax
            && let Some(mut out) = ax_insert(d, &t, el, text)?
        {
            if let Some(frame) = el.frame() {
                out = out.at(roles::center(&frame));
            }
            return Ok(out);
        }
        if delivery == Delivery::Background {
            // A space or newline typed into a focused pop-up opens its menu.
            if roles::text_opens_menu(text) {
                d.refuse_menu_keys(el)?;
            }
            // Focusing an element of the app the person is using moves their
            // caret, and keys sent after it would follow.
            if named && el.bool("AXFocused") != Some(true) && d.is_persons_app(&t) {
                return Err(DesktopError::Unsupported(
                    "this element is in the app the person is using; focusing it would move their caret. Use set_value, type_text without newlines or tabs (inserted through accessibility), or delivery foreground".into(),
                ));
            }
        }
        // Typed keys would type-select (and with a newline, run) an item of a
        // menu left open in this app, a hidden one too: refused before the
        // element is focused.
        if d.menu_open_in(t.window.pid) {
            return Err(DesktopError::Unsupported(menus::OPEN_MENU_KEYS_REFUSAL.into()));
        }
        if delivery == Delivery::Foreground {
            d.refuse_other_menus(&t)?;
        }
        // Keys go to the focused element: focus it first (inside the app, not which app is in front).
        if named {
            // The route first (a refusal must not move focus); a web field of a non-key window: its value.
            if let Some(out) = super::clicked_field::route_or_value(d, &t, el, text, delivery)? {
                return Ok(out);
            }
            // Web content in a background app: the field is given its
            // page's focus without the app activating itself, and keys go
            // only where the web keys guard proves they land. When it
            // refuses, a plain input's value takes the text instead
            // (eligibility read before anything moves), else the reasons.
            if delivery == Delivery::Background && in_web_area(el) == roles::Web::In {
                let eligible = web_value_eligible(&t, el, text);
                let ready = web_keys_ready(d, &t, el)?;
                let decided =
                    roles::web_typing(ready.is_ok(), eligible.as_ref().map(|_| ()).map_err(|w| *w));
                match (decided, &eligible, ready) {
                    (roles::WebTyping::Keys, _, _) => {
                        if roles::settles_caret_after_keys(roles::web_engine(
                            app_bundle(&t).as_deref(),
                        )) {
                            web_keys_into = Some(el.clone());
                        }
                    }
                    (roles::WebTyping::Value, Ok(field), _) => {
                        return web_value_write(d, &t, el, text, field);
                    }
                    (_, _, ready) => {
                        let (why, written) = ready.err().unwrap_or_default();
                        let moved = if written {
                            "; the field was given focus in its page through accessibility before this was decided"
                        } else {
                            ""
                        };
                        let value_why = eligible.err().unwrap_or_default();
                        return Err(DesktopError::Unsupported(format!(
                            "no keys were sent to this web field in the background: {why}. {value_why}{moved}"
                        )));
                    }
                }
            } else {
                // What focus looked like before the write (read strictly).
                let before = FocusBefore::read(el);
                // Through the gate (a focus write is never made in the person's
                // app); an element already focused needs none, and keys into the
                // person's focused field follow their own policy.
                let already = before.as_ref().is_some_and(|b| b.own == Some(true));
                let written = already
                    || match persons_caret_write(d, &t, el, true, || {
                        Cf::boolean(true).is_some_and(|yes| el.set("AXFocused", &yes).is_ok())
                    })? {
                        CaretWrite::Wrote { value, .. } => value,
                        CaretWrite::Refused => false,
                    };
                // Keys go only once focus is on the target, by the guard's rules:
                // a write the app ignored would send them to whatever has focus.
                let focused = written && before.is_some_and(|b| wait_focused(d, &t, el, &b));
                if !focused {
                    let mut out = ActionOutcome::delivered("ax_focus");
                    out.note = format!(
                        "the element did not take keyboard focus through accessibility within {} ms (or focus could not be told apart from another field), so no keys were posted",
                        FOCUS_WAIT.as_millis()
                    );
                    return Ok(out);
                }
            }
        }
    }
    if d.menu_open_in(t.window.pid) {
        return Err(DesktopError::Unsupported(menus::OPEN_MENU_KEYS_REFUSAL.into()));
    }
    // Foreground keys go where the keyboard is: a menu left open in another app may hold it.
    if delivery == Delivery::Foreground {
        d.refuse_other_menus(&t)?;
    }
    let route = d.key_route(&t, delivery)?;
    // Read back after the settle: the value before the keys.
    let check =
        target.as_ref().filter(|_| shows_text).and_then(|el| readback::Check::text(el, text));
    // Typed into a focused list: type-to-select picks a row by its name.
    // A row starting with the text already selected is done already (the
    // read-back states no change); an unreadable selection, no read-back.
    let check = check.or_else(|| {
        let list = target.as_ref().filter(|el| {
            matches!(el.string("AXRole").as_deref(), Some("AXTable" | "AXOutline" | "AXList"))
        })?;
        if has_keys || text.trim().is_empty() {
            return None;
        }
        readback::Check::type_select(list, text)
    });
    // Never into a primed app (another session's scope): each chunk is posted
    // under the lock entering a scope takes, so a scope can open between
    // chunks but no key lands inside one.
    // A WebKit field's correction bubble is new against the app's windows now.
    let windows_before = web_keys_into.as_ref().map(|_| app_window_ids(t.window.pid));
    if matches!(route, Route::Pid { .. }) {
        let chunks = roles::text_chunks(text, TYPE_CHUNK);
        let mut sent = 0usize;
        for chunk in &chunks {
            match super::activation::post_unprimed(route, |p| input::type_text(p, chunk)) {
                Some(res) => res?,
                None => {
                    return Err(DesktopError::Unsupported(roles::partial_typing_refusal(
                        sent,
                        text.chars().count(),
                        super::activation::PRIMED_KEYS_REFUSAL,
                    )));
                }
            }
            sent += chunk.chars().count();
        }
        let corrected = match (&web_keys_into, &windows_before) {
            (Some(el), Some(before)) => settle_web_caret(d, &t, el, text, before)?,
            _ => roles::Autocorrection::NoneOffered,
        };
        return Ok(web_typed_outcome(route.name(), shows_text, || d.keep_check(check), corrected));
    }
    unprimed(route, |p| input::type_text(p, text))?;
    let corrected = match (&web_keys_into, &windows_before) {
        (Some(el), Some(before)) => settle_web_caret(d, &t, el, text, before)?,
        _ => roles::Autocorrection::NoneOffered,
    };
    Ok(web_typed_outcome(route.name(), shows_text, || d.keep_check(check), corrected))
}

/// [`typed_outcome`], and when WebKit still offers to correct the typed
/// text, never confirmed: no read-back (it reads as typed now and may not
/// stay), and the note says why.
fn web_typed_outcome(
    route: &str,
    shows_text: bool,
    keep: impl FnOnce() -> Option<Expect>,
    corrected: roles::Autocorrection,
) -> ActionOutcome {
    if corrected != roles::Autocorrection::StillOffered {
        return typed_outcome(route, shows_text, keep());
    }
    let mut out = typed_outcome(route, shows_text, None);
    out.note = roles::AUTOCORRECTION_PENDING.into();
    out
}

/// Whether `el` is a text element whose value shows what is typed into it.
fn is_text_element(el: &Ax) -> bool {
    roles::is_text_input(&el.string("AXRole").unwrap_or_default())
}

fn typed_outcome(route: &str, shows_text: bool, expect: Option<Expect>) -> ActionOutcome {
    let mut out = ActionOutcome::delivered(route);
    out.expect = expect;
    if shows_text { out.showing("text") } else { out }
}

pub(super) fn press_keys(
    d: &MacDesktop,
    window_id: &str,
    combo: &KeyCombo,
    delivery: Delivery,
) -> DResult<ActionOutcome> {
    reporting_hand_back(|| press_keys_inner(d, window_id, combo, delivery))
}

fn press_keys_inner(
    d: &MacDesktop,
    window_id: &str,
    combo: &KeyCombo,
    delivery: Delivery,
) -> DResult<ActionOutcome> {
    let t = d.target(window_id)?;
    let (code, shift) = keymap::key_code(&combo.key).ok_or_else(|| {
        DesktopError::Unsupported(format!(
            "{:?} has no key on the macOS keyboard; type it with type_text",
            combo.key
        ))
    })?;
    let mut flags = keymap::flags(&combo.modifiers);
    if shift {
        flags |= keymap::FLAG_SHIFT;
    }
    // Foreground keys go where the keyboard is: a menu left open in another
    // app may hold it (always on the fallback path).
    if delivery == Delivery::Foreground {
        d.refuse_other_menus(&t)?;
    }
    // While a menu this desktop left open shows, every key posted to its
    // app reaches the menu, whichever window it is aimed at: Return or Space
    // runs the highlighted item and letters type-select one, either may be
    // an item hidden from the tree (a denied app's). Only Escape (it closes
    // the menu, through accessibility: a posted Escape does not reach every
    // app's menu) and the bare arrows (they only move the highlight) are
    // taken, in either delivery.
    if d.menu_open_in(t.window.pid) {
        match roles::key_with_open_menu(combo) {
            roles::OpenMenuKey::Close => {
                if d.close_opened() {
                    return Ok(ActionOutcome::confirmed("ax_cancel_menu"));
                }
                return Err(DesktopError::Failed(menus::MENU_DID_NOT_CLOSE.into()));
            }
            // Arrows could park the highlight on a hidden item.
            roles::OpenMenuKey::Post
                if d.open_menu_hides_items(t.window.pid) || d.held_menu_guards_keys() =>
            {
                return Err(DesktopError::Unsupported(menus::OPEN_MENU_KEYS_REFUSAL.into()));
            }
            roles::OpenMenuKey::Post => {}
            roles::OpenMenuKey::Refuse => {
                return Err(DesktopError::Unsupported(menus::OPEN_MENU_KEYS_REFUSAL.into()));
            }
        }
    }
    // A chord a menu item or a Service can own (Command, Control or Option,
    // or a function key), in either delivery: the app's menus are searched
    // in AppKit's order. An enabled, unblocked first match is pressed through
    // accessibility instead of posting the key, so no Service, other item or
    // key-time revalidation can take it. A posted chord keeps its Shift on
    // every route (checked on macOS 26.6 with TextEdit and Terminal, the app
    // active or not: pid with or without the window fields, and the HID
    // tap); Shift is lost only when the event carries a character string,
    // which a chord with Command, Control or Option never does (carries_text).
    // The key route first: a menu item acts on the app's key window, so it
    // is pressed only when keys would reach the target window.
    // Not covered: a plain key with no modifier (only an app that registers
    // bare keys gives it a menu item) and items an app builds only when its
    // menu opens or hides from AX.
    // Background keys for a window that is not its app's key window (one of
    // the app's other windows is over it): the window is raised inside its
    // app, the app not activated, so it takes the app's keys; the window
    // order comes back after the keys ([`super::uncover`]).
    // Not when the key window is another agent's ([`crate::leases`]): then
    // the keys are refused below, except the new-window chord.
    let why = if crate::leases::is_new_window(combo) {
        super::uncover::Why::NewWindow
    } else {
        super::uncover::Why::Keys
    };
    let _raised = if delivery == Delivery::Background {
        d.ax_window(&t).ok().and_then(|(_, w)| super::uncover::uncover(&t, &w, why))
    } else {
        None
    };
    let route = d.key_route(&t, delivery)?;
    use crate::keys::{Key, Modifier};
    let mut disabled_item: Option<String> = None;
    let mut notes = String::new();
    let menu_chord = combo
        .modifiers
        .iter()
        .any(|m| matches!(m, Modifier::Meta | Modifier::Control | Modifier::Alt))
        || matches!(combo.key, Key::F(_));
    let denies_any = d.denies_any();
    // Command-A in a text element: read back as all of it selected, after
    // the settle; whether it already was, before the press.
    // A list or table: all of its rows selected.
    let select_all = if roles::is_select_all(combo) {
        d.focused_in(&t).and_then(|el| {
            if is_text_element(&el) {
                readback::Check::select_all(&el)
            } else if matches!(
                el.string("AXRole").as_deref(),
                Some("AXTable" | "AXOutline" | "AXList")
            ) {
                readback::Check::all_rows(&el)
            } else {
                None
            }
        })
    } else {
        None
    };
    if menu_chord {
        // In the background the walk stops at the first enabled match (it is
        // pressed or refused); a foreground chord may be posted, which needs
        // every match.
        let background = delivery == Delivery::Background;
        // A background app has no key window, so its menu items that act on
        // one validate as disabled, and posted keys never reach its menu key
        // equivalents. When every match is disabled, the target window is
        // made the app's key window (to the app only) just until the matches
        // validate; then the background rule runs on what validated, and the
        // only thing done in the scope is pressing that item through
        // accessibility. Nothing is posted into the scope, a Services
        // shortcut is never primed, and a chord with no match keeps the
        // background rule.
        let mut primed: Option<super::activation::KeyInApp<'static>> = None;
        // The first walk, reused when nothing is primed.
        let mut first_walk: Option<(Vec<(Ax, roles::ShortcutMatch)>, bool)> = None;
        if background && !d.is_persons_app(&t) {
            let (first, first_complete) = shortcut_matches(d, t.window.pid, combo, true);
            let first_matches: Vec<roles::ShortcutMatch> =
                first.iter().map(|(_, m)| m.clone()).collect();
            if roles::needs_menu_validation(&first_matches) && !chord_is_service(code, flags) {
                // Never made available: launch-list items and items that
                // open or reveal documents or apps; a posted chord would not
                // reach them either, so the chord is refused.
                if let Some(why) = first.iter().find_map(|(el, _)| prime_block_of(el, None)) {
                    return Err(DesktopError::Unsupported(why.into()));
                }
                // Each match's place in the menus, read before any scope:
                // a title its app changes while validating is held to the
                // deny list again inside the scope without reading AX.
                let places: Vec<Option<super::ax::MenuContext>> =
                    first.iter().map(|(el, _)| super::ax::menu_context(el)).collect();
                if let Some(key) = key_in_app(d, &t) {
                    // Every AX read inside the scope is short; restored on
                    // every exit.
                    let _short: Vec<_> = first
                        .iter()
                        .map(|(el, _)| {
                            el.timeout_until_drop(
                                super::activation::AX_TIMEOUT_IN_SCOPE,
                                super::ax::MESSAGE_TIMEOUT_SECONDS,
                            )
                        })
                        .collect();
                    // Only an AXEnabled read as true counts (unreadable: no).
                    if key.wait_until(super::activation::VALIDATE_WAIT, &|| {
                        first.iter().any(|(el, _)| el.bool("AXEnabled") == Some(true))
                    }) {
                        // Only the first pass's matches are read again, not
                        // the whole menu bar; the bound is checked between
                        // reads.
                        // Inside the scope only each match's own title and
                        // enabled state are read again (short timeout, the
                        // bound checked between reads); the deny list and
                        // the protected apps were checked in the first walk,
                        // outside it. A changed title is checked again (with
                        // the place read before the scope); an unreadable one
                        // fails closed.
                        let mut again = Vec::new();
                        for ((el, m0), place) in first.into_iter().zip(places) {
                            if !key.live() {
                                return Err(scope_refusal(
                                    Some(key),
                                    roles::primed_press(false, true, false).unwrap_err(),
                                ));
                            }
                            let title =
                                el.attr("AXTitle").ok().flatten().and_then(|v| v.as_string());
                            // A retitled item (TextEdit's "Make Rich Text"
                            // reads "Make Plain Text" once validated) is held
                            // to the deny list again with the place read
                            // before the scope: no AX read here.
                            let mut m = roles::retitled_match(&m0, title.as_deref(), |now| {
                                d.menu_item_check_in(place.as_ref(), now, &workspace::apps_named)
                            });
                            m.enabled = el.bool("AXEnabled") == Some(true);
                            again.push((el, m));
                        }
                        primed = Some(key);
                        first_walk = Some((again, first_complete));
                    } else if key.end() == super::activation::Ended::HandBackFailed {
                        super::activation::append_note(
                            &mut notes,
                            super::activation::HAND_BACK_FAILED,
                        );
                    }
                } else {
                    first_walk = Some((first, first_complete));
                }
            } else {
                first_walk = Some((first, first_complete));
            }
        }
        let (items, complete) = match first_walk.take() {
            Some(walk) => walk,
            None => shortcut_matches(d, t.window.pid, combo, background),
        };
        let matches: Vec<roles::ShortcutMatch> = items.iter().map(|(_, m)| m.clone()).collect();
        // The layout and Services are read only when the rule needs them.
        let checks = roles::needs_key_checks(&matches, denies_any, background) && complete;
        let shift = flags & keymap::FLAG_SHIFT != 0;
        let layout_known =
            !checks || roles::layout_places(&combo.key, shift, workspace::keyboard_layout());
        let is_service = if checks && layout_known {
            match workspace::service_shortcuts() {
                None => roles::ServiceCheck::Unread,
                Some(list) if keymap::is_service_shortcut(code, flags, &list) => {
                    roles::ServiceCheck::Match
                }
                Some(_) => roles::ServiceCheck::NoMatch,
            }
        } else {
            roles::ServiceCheck::NoMatch
        };
        let facts = roles::ChordFacts {
            matches: &matches,
            complete,
            background,
            denies_any,
            layout_known,
            is_service,
        };
        match roles::decide_chord(&facts) {
            roles::ChordAction::PressItem(i) => {
                let el = &items[i].0;
                let _short = primed.as_ref().map(|_| {
                    el.timeout_until_drop(
                        super::activation::AX_TIMEOUT_IN_SCOPE,
                        super::ax::MESSAGE_TIMEOUT_SECONDS,
                    )
                });
                // Focus still on the target, then live last, right before the
                // press (the item's place was checked before the scope).
                if let Some(key) = primed.as_ref()
                    && let Err(why) = roles::primed_press(true, focused_on_target(&t), false)
                        .and_then(|()| roles::primed_press(key.live(), true, false))
                {
                    return Err(scope_refusal(primed.take(), why));
                }
                // A toggle's title and mark before (not read inside a scope).
                let item_checks = if primed.is_none() {
                    let title = el.try_string("AXTitle").ok().flatten();
                    menu_checks(
                        readback::Check::menu_item(el),
                        item_effect(d, &t, title.as_deref()),
                    )
                } else {
                    None
                };
                let mut out = match press_outcome(el.perform("AXPress"), "ax_menu_shortcut") {
                    Ok(out) => out,
                    Err(e) => return Err(with_hand_back(e, primed.take())),
                };
                if let Some(key) = primed.take()
                    && key.end() == super::activation::Ended::HandBackFailed
                {
                    super::activation::append_note(&mut notes, super::activation::HAND_BACK_FAILED);
                }
                if !notes.is_empty() {
                    super::activation::append_note(&mut out.note, &notes);
                }
                // Command-A in a text element selects all of it: read back after the settle.
                if let Some(check) = select_all {
                    out = out.showing("selection");
                    out.expect = d.keep_check(Some(check));
                } else if item_checks.is_some() {
                    out.expect = d.keep_check(item_checks);
                }
                return Ok(out);
            }
            roles::ChordAction::Refuse(why) => {
                if let Some(key) = primed.take()
                    && key.end() == super::activation::Ended::HandBackFailed
                {
                    super::activation::append_note(&mut notes, super::activation::HAND_BACK_FAILED);
                }
                // A block that only stands because names are still loading
                // says so, not "the deny list".
                let blocking = matches.iter().find(|m| m.blocked);
                if let Some(loading) =
                    roles::loading_instead(why, blocking.is_some_and(|m| m.unknown))
                {
                    return Err(DesktopError::Unsupported(with_notes(loading.into(), &notes)));
                }
                // Blocked because an item above it cannot be read: say so.
                if why == roles::REFUSE_BLOCKED && blocking.is_some_and(|m| m.unplaced) {
                    return Err(DesktopError::Unsupported(with_notes(
                        menus::UNREADABLE_ITEM_REFUSAL.into(),
                        &notes,
                    )));
                }
                // Name the menu item only when it is the reason.
                let item = (why == roles::REFUSE_BLOCKED)
                    .then(|| matches.iter().find(|m| m.blocked))
                    .flatten()
                    .filter(|m| !m.title.is_empty())
                    .map(|m| format!(" (menu item {:?})", m.title))
                    .unwrap_or_default();
                return Err(DesktopError::Unsupported(with_notes(format!("{why}{item}"), &notes)));
            }
            roles::ChordAction::Post => {
                // Never post into a primed app: the scope ends first.
                if let Some(key) = primed.take()
                    && key.end() == super::activation::Ended::HandBackFailed
                {
                    super::activation::append_note(&mut notes, super::activation::HAND_BACK_FAILED);
                }
                if background && roles::needs_menu_validation(&matches) {
                    disabled_item = matches.first().map(|m| m.title.clone());
                }
            }
        }
    }
    // Space, Return and the arrows open a focused pop-up's menu.
    // (Not while that menu is open: its arrows only move the highlight.)
    if delivery == Delivery::Background
        && roles::key_opens_menu(&combo.key)
        && !d.menu_open_in(t.window.pid)
        && let Some(focused) = d.focused_in(&t)
    {
        d.refuse_menu_keys(&focused)?;
    }
    // A foreground key at the HID tap reaches every app's global hotkeys
    // (a denied password manager's cmd+\\): while something is denied, post
    // it to the raised target's process instead.
    let route = match route {
        Route::Hid if denies_any => Route::Pid { pid: t.window.pid, window: t.window.id },
        other => other,
    };
    // Never into a primed app (its own or another session's scope): posted
    // under the lock entering a scope takes, waiting at most the bound.
    let carries = keymap::carries_text(&combo.key, flags);
    // A character key into a focused text element shows in its value.
    let focused = carries.and_then(|_| d.focused_in(&t)).filter(is_text_element);
    let shows_text = focused.is_some();
    let check =
        focused.as_ref().zip(carries).and_then(|(el, c)| readback::Check::text(el, &c.to_string()));
    // A digit into an app with no text element focused (a calculator):
    // the one text that changed ends with it.
    let check = check.or_else(|| {
        let ch = carries.filter(|c| c.is_ascii_digit())?;
        if focused.is_some() {
            return None;
        }
        let (_, win) = d.ax_window(&t).ok()?;
        readback::Check::digit(&win, ch)
    });
    unprimed(route, |p| input::key(p, code, flags, carries))?;
    let mut out = typed_outcome(route.name(), shows_text, d.keep_check(check));
    if let Some(title) = disabled_item {
        out.note = format!(
            "the chord is the key equivalent of menu item {title:?}, which stays disabled in this background app, so the key was posted to the window; posted keys never run a background app's menu commands"
        );
    }
    if !notes.is_empty() {
        super::activation::append_note(&mut out.note, &notes);
    }
    Ok(out)
}

pub(super) fn scroll(
    d: &MacDesktop,
    target: &PointerTarget,
    dx: f64,
    dy: f64,
) -> DResult<ActionOutcome> {
    let t = d.target(target.window_id())?;
    let at = match target {
        PointerTarget::Point { point, .. } => d.point_in(&t, *point)?,
        PointerTarget::Element { element_id, .. } => d.element_center(&t, element_id)?,
    };
    // A window off screen keeps refusing (pointer_route).
    if roles::hit_usable(t.window.on_screen, true)
        && let Some(out) = ax_scroll(d, &t, at, dx, dy)?
    {
        return Ok(out);
    }
    let route = d.pointer_route(&t, Delivery::Background)?;
    // The scroll bars' positions before, read back after the settle.
    let check = readback::Check::scroll(t.window.pid, at.x, at.y, dx, dy);
    unprimed(route, |p| input::scroll(p, at, dx, dy))?;
    let mut out = ActionOutcome::delivered(route.name()).at(at).showing("scroll");
    out.expect = d.keep_check(check);
    Ok(out)
}

pub(super) fn move_pointer(
    d: &MacDesktop,
    target: &PointerTarget,
    delivery: Delivery,
) -> DResult<ActionOutcome> {
    let t = d.target(target.window_id())?;
    let at = match target {
        PointerTarget::Point { point, .. } => d.point_in(&t, *point)?,
        PointerTarget::Element { element_id, .. } => d.element_center(&t, element_id)?,
    };
    let route = d.pointer_route(&t, delivery)?;
    unprimed(route, |p| input::move_to(p, at))?;
    Ok(ActionOutcome::delivered(route.name()).at(at))
}

pub(super) fn drag(
    d: &MacDesktop,
    window_id: &str,
    from: Point,
    to: Point,
    button: Button,
    delivery: Delivery,
) -> DResult<ActionOutcome> {
    let t = d.target(window_id)?;
    // A drag that starts or ends on a menu left open runs the item under
    // its end (a hidden one too): refused while one shows in this app.
    if d.menu_open_in(t.window.pid) {
        return Err(DesktopError::Unsupported(menus::OPEN_MENU_DRAG_REFUSAL.into()));
    }
    let from = d.point_in(&t, from)?;
    let to = d.point_in(&t, to)?;
    if delivery != Delivery::Background {
        d.close_other_menus(&t);
        // A menu in another app that would not close floats over the screen.
        if d.recorded_menu().is_some() {
            return Err(DesktopError::Unsupported(menus::OPEN_MENU_DRAG_REFUSAL.into()));
        }
    }
    if delivery == Delivery::Background
        && button == Button::Left
        && roles::hit_usable(t.window.on_screen, true)
    {
        if let Some(out) = select_drag(d, &t, from, to)? {
            return Ok(out);
        }
        if let Some(out) = slider_drag(d, &t, from, to)? {
            return Ok(out);
        }
    }
    let route = d.pointer_route(&t, delivery)?;
    let pid = t.window.pid;
    unprimed(route, |p| input::drag(p, from, to, button, super::aimed(pid)?))?;
    Ok(ActionOutcome::delivered(route.name()).at(to))
}
