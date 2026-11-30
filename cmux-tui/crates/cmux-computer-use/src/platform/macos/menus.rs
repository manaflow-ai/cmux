//! Background app menus ([`crate::menus`]): pop-up/menu buttons, context menus; never
//! the menu bar.
//!
//! - A closed pop-up exposing its `AXMenu`: press the item; no menu shows.
//! - Else, with `computerUse.menus` `open`, `AXPress`/`AXShowMenu` on a helper thread
//!   (the app answers only when the menu closes) while we wait for the layer-101 window.
//! - An open background menu takes key focus (guest test: TextEdit typing was lost), so
//!   `set_value` presses and closes at once (`menu.open_ms`, ~0.5 s). Click/press leave
//!   it open, items listed, as Codex Computer Use does.
//! - Item not found: `AXCancel`, else Escape while shown; items listed.
//!
//! cua-driver (MIT, reference) does the same.

use std::sync::mpsc;
use std::time::{Duration, Instant};

use super::ax::{Ax, ax_error};
use super::input::{self, Route};
use super::sys::{AX_CANNOT_COMPLETE, AXError, Cf};
use super::{MacDesktop, Target, cgwindows, key_focus, roles, workspace};
use crate::desktop::*;
use crate::menus::{self, ItemMatch, MenuItemInfo, MenuReport};

/// `NSPopUpMenuWindowLevel`: pop-up and context menus show at this layer.
const MENU_LAYER: i64 = 101;
/// How long the press that opens a menu may block before it returns.
const PRESS_TIMEOUT_SECONDS: f32 = 0.5;
/// How long a menu may take to show, and to close after a pick.
const OPEN_WAIT: Duration = Duration::from_millis(1500);
const CLOSE_WAIT: Duration = Duration::from_millis(1000);
/// How long `AXCancel` gets before Escape.
const CANCEL_WAIT: Duration = Duration::from_millis(300);
const STEP: Duration = Duration::from_millis(10);
const ESCAPE: u16 = 53;
/// Why a press or right click showed no menu.
const MENU_DID_NOT_OPEN: &str = "the menu did not open (the app showed no menu)";

/// Wait for key focus back after a menu shows.
const RELEASE_WAIT: Duration = Duration::from_millis(300);

/// Key-focus guard per menu-opening call: armed only when another app is front
/// (else nothing to give back); disarms on drop.
pub(super) struct KeyGuard(Option<(u64, u64)>);

impl KeyGuard {
    fn arm(t: &Target, guard: Option<std::sync::Arc<dyn MenuGuard>>) -> Self {
        let armed = super::frontmost_pid().is_some_and(|front| {
            front != t.window.pid && key_focus::arm(front, t.window.pid, t.window.frame, guard)
        });
        KeyGuard(armed.then(key_focus::counts))
    }

    fn armed(&self) -> bool {
        self.0.is_some()
    }

    /// `person` if key focus returned since arming, else `menu`.
    fn report(&self) -> String {
        let given_back =
            self.0.is_some_and(|before| key_focus::released_since(before, RELEASE_WAIT));
        if given_back { "person".into() } else { "menu".into() }
    }
}

impl Drop for KeyGuard {
    fn drop(&mut self) {
        if self.armed() {
            key_focus::disarm();
        }
    }
}

/// Element, windows, asked-at, key guard.
type OpenedMenu = (Ax, Vec<u32>, Instant, KeyGuard);

/// A menu left open by this desktop.
pub(super) struct Opened {
    pub window_id: String,
    /// Keys posted to this pid reach the open menu, any window.
    pub pid: i32,
    /// None if unreadable; kept to refuse input until the next call closes it.
    pub menu: Option<Ax>,
    pub windows: Vec<u32>,
    /// Escape's target: the menu window owner (may be a helper).
    pub escape_to: Route,
    /// Has deny-listed items, so arrows are refused too.
    pub has_hidden: bool,
    /// Holds the keyboard (no handoff, or won't close).
    pub keyboard_held: bool,
    /// A level may hide an item or be unreadable; with `keyboard_held`, arrows and
    /// submenus are refused (Return could run it).
    pub nested_hidden: bool,
}

/// The menu windows on screen now, any owner.
fn menu_windows() -> Vec<cgwindows::CgWindow> {
    cgwindows::on_screen().into_iter().filter(|w| w.layer == MENU_LAYER).collect()
}

fn menu_window_ids() -> Vec<u32> {
    menu_windows().into_iter().map(|w| w.id).collect()
}

/// `AXCancel`, then Escape only while shown (else it hits the key window).
fn cancel(menu: &Ax, windows: &[u32], escape_to: Route) {
    let _ = menu.perform("AXCancel");
    if wait_for(CANCEL_WAIT, || !showing(windows)) {
        return;
    }
    escape_while_showing(escape_to, windows);
    // Last: AXCancel the owner's shown menu (maybe a submenu).
    if showing(windows)
        && let Route::Pid { pid, .. } = escape_to
        && let Some(shown) = Ax::application(pid).and_then(|a| a.element("AXShownMenuUIElement"))
    {
        let _ = shown.perform("AXCancel");
        wait_for(CANCEL_WAIT, || !showing(windows));
    }
}

/// Escape only while `windows` show (checked just before), else it hits the key
/// window. Closes person's-app menus AXCancel left too.
fn escape_while_showing(escape_to: Route, windows: &[u32]) {
    if !showing(windows) {
        return;
    }
    // Unprimed, under the app lock; a refusal leaves it shown for callers.
    let _ = super::activation::post_unprimed(escape_to, |p| {
        if showing(windows) {
            let _ = input::key(p, ESCAPE, 0, None);
        }
    });
    wait_for(CANCEL_WAIT, || !showing(windows));
}

/// Window owner (a System Settings helper), else the target.
fn escape_route(t: &Target, windows: &[u32]) -> Route {
    cgwindows::on_screen()
        .into_iter()
        .find(|w| windows.contains(&w.id))
        .filter(|w| w.pid != t.window.pid)
        .map_or(Route::Pid { pid: t.window.pid, window: t.window.id }, |w| Route::Pid {
            pid: w.pid,
            window: w.id,
        })
}

/// Whether `owner`'s menu window may be this call's: the target's, or a helper
/// (not an app) the deny list skips.
pub(super) fn may_be_targets_menu(owner: i32, target: i32, guard: Option<&dyn MenuGuard>) -> bool {
    if owner == target {
        return true;
    }
    match workspace::app_for_pid(owner) {
        Some(app) => {
            !app.is_regular() && !guard.is_some_and(|g| g.app_blocked(&app.id(), &app.name))
        }
        // An owner that cannot be named: a helper only while nothing is denied.
        None => !guard.is_some_and(|g| g.denies_any()),
    }
}

/// Of `new` menu windows: the target's own, else only the menu's window (no stray
/// status menu).
fn menu_windows_of(menu: &Ax, new: &[cgwindows::CgWindow], target: i32) -> Vec<u32> {
    let own: Vec<u32> = new.iter().filter(|w| w.pid == target).map(|w| w.id).collect();
    if !own.is_empty() {
        return own;
    }
    let at = menu.frame().map(|f| roles::center(&f));
    let holding: Vec<u32> = new
        .iter()
        .filter(|w| at.is_some_and(|p| roles::contains(&w.frame, p)))
        .map(|w| w.id)
        .collect();
    if holding.is_empty() { new.iter().take(1).map(|w| w.id).collect() } else { holding }
}

/// Whether two rects share any area.
pub(super) fn overlaps(a: &Rect, b: &Rect) -> bool {
    a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height
}

/// Whether any of `windows` still shows.
fn showing(windows: &[u32]) -> bool {
    menu_window_ids().iter().any(|w| windows.contains(w))
}

/// Hit-tests the window's center up to its `AXMenu` (e.g. Finder's context menu).
fn menu_in_window(w: &cgwindows::CgWindow) -> Option<Ax> {
    let app = Ax::application(w.pid)?;
    let x = w.frame.x + w.frame.width / 2.0;
    // A few points down from the top: past the menu's rounded top edge.
    let y = w.frame.y + (w.frame.height / 2.0).min(12.0);
    let mut el = app.element_at(x, y);
    for _ in 0..4 {
        let current = el?;
        if is_menu(&current) {
            return Some(current);
        }
        el = current.element("AXParent");
    }
    None
}

/// Polls `done` every [`STEP`] up to `limit`: the menu's process posts nothing to wait on.
pub(super) fn wait_for(limit: Duration, mut done: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    loop {
        if done() {
            return true;
        }
        if start.elapsed() >= limit {
            return false;
        }
        std::thread::sleep(STEP);
    }
}

fn is_menu(el: &Ax) -> bool {
    el.string("AXRole").as_deref() == Some("AXMenu")
}

/// `el`'s `AXMenu` child, else the app's shown or child menu.
fn shown_menu(el: &Ax, app: &Ax) -> Option<Ax> {
    if let Some(m) = el.elements("AXChildren").into_iter().find(is_menu) {
        return Some(m);
    }
    if let Some(m) = app.element("AXShownMenuUIElement").filter(is_menu) {
        return Some(m);
    }
    app.elements("AXChildren").into_iter().find(is_menu)
}

/// One item of a menu, its element and how a result lists it.
pub(super) struct Item {
    pub el: Ax,
    pub info: MenuItemInfo,
    /// It leads to a denied or protected app (hidden and refused).
    pub denied: bool,
}

/// Titled items, deny-checked: one round trip each, the place once (font pop-ups
/// have thousands). [`Item::detail`] is read lazily.
pub(super) fn items(d: &MacDesktop, menu: &Ax) -> Vec<Item> {
    let text = |v: &Result<Option<Cf>, AXError>| -> Result<Option<String>, AXError> {
        v.as_ref().map(|v| v.as_ref().and_then(Cf::as_string)).map_err(|e| *e)
    };
    // One round trip per item: its role, title and children (a submenu).
    let read: Vec<(Ax, Result<Option<String>, AXError>, bool)> = menu
        .elements("AXChildren")
        .into_iter()
        .filter_map(|el| {
            let (role, title, submenu) = match el.attrs(&["AXRole", "AXTitle", "AXChildren"]) {
                Ok(v) => {
                    // Children that cannot be read count as a submenu.
                    let submenu = v[2]
                        .as_ref()
                        .map_or(true, |c| c.as_ref().is_some_and(|c| !c.items().is_empty()));
                    (text(&v[0]), text(&v[1]), submenu)
                }
                Err(e) => (Err(e), Err(e), true),
            };
            match role {
                Ok(r) if r.as_deref() != Some("AXMenuItem") => None,
                // A role that cannot be read is checked like an item.
                _ => Some((el, title, submenu)),
            }
        })
        .collect();
    let (depth, path) = menu_place(menu);
    // Names checked once per menu, like the press.
    let names = workspace::NameSource::now();
    // Launch list? Once; unreadable title: siblings unknown.
    let launch = d.opened_needs_siblings(depth) && {
        let titles: Option<Vec<String>> =
            read.iter().map(|(_, t, _)| t.clone().map(Option::unwrap_or_default).ok()).collect();
        roles::launch_by_items(titles.as_deref(), d.denies_any(), &|n| names.resolve(n))
    };
    read.into_iter()
        .filter_map(|(el, title, submenu)| {
            let (title, title_failed) = match title {
                Ok(t) => (t.unwrap_or_default(), false),
                Err(_) => (String::new(), true),
            };
            let it = super::ax::OpenedItem {
                title: &title,
                title_failed,
                depth,
                path: path.as_deref(),
                launch,
            };
            let row = listed_row(&title, title_failed, d.opened_item_known(&it, &names));
            if row == Row::Separator {
                return None;
            }
            let denied = row == Row::Hidden;
            Some(Item {
                el,
                info: MenuItemInfo { title, submenu, ..MenuItemInfo::default() },
                denied,
            })
        })
        .collect()
}

/// How a menu listing takes one item.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Row {
    /// An untitled item: a separator, left out.
    Separator,
    /// Denied, protected or unreadable (never a separator); counted.
    Hidden,
    Visible,
}

/// Pure, for tests.
pub(super) fn listed_row(title: &str, title_failed: bool, denied: bool) -> Row {
    if title_failed || denied {
        Row::Hidden
    } else if title.trim().is_empty() {
        Row::Separator
    } else {
        Row::Visible
    }
}

/// Items stay hidden while app names load. Pure, for tests.
pub(super) fn loading_note(names_ready: bool) -> Option<&'static str> {
    (!names_ready).then_some(menus::APP_NAMES_LOADING)
}

/// No pick until the app names load. Pure, for tests.
pub(super) fn pick_gate(names_ready: bool) -> Result<(), &'static str> {
    if names_ready { Ok(()) } else { Err(menus::APP_NAMES_LOADING) }
}

/// Pick of `wanted` behind [`pick_gate`]: nothing while names load. Pure, for tests.
pub(super) fn gated_pick(
    names_ready: bool,
    titles: &[String],
    hidden: &[bool],
    wanted: &str,
) -> Result<menus::Pick, &'static str> {
    pick_gate(names_ready)?;
    Ok(menus::pick(titles, hidden, wanted))
}

impl Item {
    /// Reads enabled and checked (one trip) for listed or pressed items.
    pub(super) fn detail(&mut self) {
        if let Ok(v) = self.el.attrs(&["AXEnabled", "AXMenuItemMarkChar"]) {
            let get = |i: usize| v[i].as_ref().ok().and_then(|x| x.as_ref());
            self.info.disabled = get(0).and_then(Cf::as_bool) == Some(false);
            self.info.checked =
                get(1).and_then(Cf::as_string).is_some_and(|m| !m.trim().is_empty());
        }
    }
}

/// How long a submenu gets to open and fill after its parent is pressed.
const SUBMENU_WAIT: Duration = Duration::from_millis(1000);

/// The titles of a menu's items, as a cheap snapshot (one read each).
fn item_titles(menu: &Ax) -> Vec<String> {
    menu.elements("AXChildren").iter().map(|c| c.string("AXTitle").unwrap_or_default()).collect()
}

/// Submenu opened and filled: new menu window, or items changed. Pure, for tests.
pub(super) fn submenu_opened(
    windows_before: &[u32],
    windows_now: &[u32],
    titles_before: &[String],
    titles_now: &[String],
) -> bool {
    let titled = titles_now.iter().any(|t| !t.trim().is_empty());
    let new_window = windows_now.iter().any(|w| !windows_before.contains(w));
    titled && (new_window || titles_now != titles_before)
}

/// Opens `parent`'s submenu (press, else select) within SUBMENU_WAIT; None if none.
fn open_submenu(parent: &Ax) -> Option<Ax> {
    let sub_now = || parent.elements("AXChildren").into_iter().find(is_menu);
    let closed = sub_now()?;
    let titles_before = item_titles(&closed);
    let windows_before = menu_window_ids();
    if parent.perform("AXPress").is_err()
        && let Some(yes) = Cf::boolean(true)
    {
        let _ = parent.set("AXSelected", &yes); // caret-gate: not a field write (a menu item)
    }
    let mut opened = None;
    wait_for(SUBMENU_WAIT, || {
        let Some(sub) = sub_now() else { return false };
        let titles = item_titles(&sub);
        let done = submenu_opened(&windows_before, &menu_window_ids(), &titles_before, &titles);
        if done {
            opened = Some(sub);
        }
        done
    });
    // A submenu that read the same (not filled on open) is used as it is.
    opened.or_else(sub_now)
}

/// Nesting depth and titles above `menu` (None if unreadable).
fn menu_place(menu: &Ax) -> (usize, Option<Vec<String>>) {
    let text = |n: &Ax, a: &str| n.attr(a).map(|v| v.and_then(|v| v.as_string()));
    let mut depth = 1;
    let mut path = Some(Vec::new());
    let mut current = menu.attr("AXParent").ok().flatten().and_then(Ax::from_cf);
    for _ in 0..16 {
        let Some(node) = current else { break };
        match text(&node, "AXRole") {
            Ok(r) => match r.as_deref() {
                Some("AXMenu") => depth += 1,
                Some("AXMenuItem") | Some("AXMenuBarItem") => match text(&node, "AXTitle") {
                    Ok(t) => {
                        if let Some(p) = path.as_mut() {
                            p.push(t.unwrap_or_default());
                        }
                    }
                    Err(_) => path = None,
                },
                _ => break,
            },
            Err(_) => {
                path = None;
                break;
            }
        }
        current = node.attr("AXParent").ok().flatten().and_then(Ax::from_cf);
    }
    if let Some(p) = path.as_mut() {
        p.reverse();
    }
    (depth, path)
}

/// Titles above `el`, outermost first; None if unreadable (caller fails closed).
pub(super) fn item_path_checked(el: &Ax) -> Option<Vec<String>> {
    let text = |n: &Ax, a: &str| n.attr(a).map(|v| v.and_then(|v| v.as_string()));
    let mut path = Vec::new();
    let mut current = el.attr("AXParent").ok()?.and_then(Ax::from_cf);
    for _ in 0..16 {
        let Some(node) = current else { break };
        match text(&node, "AXRole").ok()?.as_deref() {
            Some("AXMenuItem") | Some("AXMenuBarItem") => {
                path.push(text(&node, "AXTitle").ok()?.unwrap_or_default());
            }
            Some("AXMenu") => {}
            _ => break,
        }
        current = node.attr("AXParent").ok()?.and_then(Ax::from_cf);
    }
    path.reverse();
    Some(path)
}

/// What becomes of a menu that just opened.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum HeldMenu {
    /// Left open with its items for the next call.
    LeaveOpen,
    /// Closed and listed (`menu.state` `listed`).
    List,
    /// Closed: names loading (APP_NAMES_LOADING).
    Loading,
}

/// Held-keyboard menu (handoff unarmed or `kept`): the person's keys reach every
/// level and AX can't see app-filled submenus, so it stays open only if it hides
/// nothing (deny list, protected apps) and has no submenu; else listed and closed.
/// Also closed while app names load, or when `kept` (their window looks active).
/// Unheld menus stay open. Pure, for tests.
pub(super) fn held_menu_decision(
    held: bool,
    kept: bool,
    any_hidden: bool,
    any_submenu: bool,
    names_ready: bool,
) -> HeldMenu {
    if !held {
        return HeldMenu::LeaveOpen;
    }
    if !names_ready {
        return HeldMenu::Loading;
    }
    if kept || any_hidden || any_submenu { HeldMenu::List } else { HeldMenu::LeaveOpen }
}

impl MacDesktop {
    /// No menu left open in the person's app (it'd grab their input).
    pub(super) fn refuse_left_open_in_persons_app(&self, t: &Target) -> DResult<()> {
        // Either reading of the front app (unreadable: the person's).
        if self.is_persons_app(t) {
            return Err(DesktopError::Unsupported(menus::PERSONS_APP_REFUSAL.into()));
        }
        Ok(())
    }

    /// Refuses pressing a menu item that leads to a denied app.
    pub(super) fn refuse_denied_item(&self, el: &Ax) -> DResult<()> {
        // A role that cannot be read is checked like an item.
        if el
            .attr("AXRole")
            .is_ok_and(|r| r.and_then(|r| r.as_string()).as_deref() != Some("AXMenuItem"))
        {
            return Ok(());
        }
        if let Some(reason) = self.opened_item_reason(el) {
            return Err(DesktopError::Unsupported(menus::block_message(reason, None)));
        }
        Ok(())
    }

    /// The menu this desktop left open for `window_id`, while it shows.
    pub(super) fn opened_menu_for(&self, window_id: &str) -> Option<Ax> {
        let mut opened = self.opened.lock().unwrap_or_else(|e| e.into_inner());
        let o = opened.as_ref().filter(|o| o.window_id == window_id)?;
        if !showing(&o.windows) {
            *opened = None;
            return None;
        }
        o.menu.clone()
    }

    /// Whether a menu this desktop left open for an app of `pid` still shows.
    pub(super) fn menu_open_in(&self, pid: i32) -> bool {
        let mut opened = self.opened.lock().unwrap_or_else(|e| e.into_inner());
        let Some(o) = opened.as_ref().filter(|o| o.pid == pid) else { return false };
        if !showing(&o.windows) {
            *opened = None;
            return false;
        }
        true
    }

    /// Waits [`OPEN_WAIT`] for a new menu window, then `find` or its inner menu.
    fn await_menu(
        &self,
        t: &Target,
        before: &[u32],
        armed: bool,
        mut press_failed: impl FnMut() -> Option<DesktopError>,
        mut find: impl FnMut() -> Option<Ax>,
    ) -> DResult<(Ax, Vec<u32>)> {
        let mut failed = None;
        let mut found = None;
        let mut unread: Vec<u32> = Vec::new();
        wait_for(OPEN_WAIT, || {
            if let Some(e) = press_failed() {
                failed = Some(e);
                return true;
            }
            // Only the target's or a helper's menus (System Settings), never the person's.
            let guard = self.guard();
            let mut new: Vec<cgwindows::CgWindow> = menu_windows()
                .into_iter()
                .filter(|w| {
                    !before.contains(&w.id)
                        && may_be_targets_menu(w.pid, t.window.pid, guard.as_deref())
                        // A helper's menu must overlap the target window.
                        && (w.pid == t.window.pid || overlaps(&w.frame, &t.window.frame))
                })
                .collect();
            // The target's own menu windows first.
            new.sort_by_key(|w| w.pid != t.window.pid);
            if !new.is_empty() {
                unread = new.iter().map(|w| w.id).collect();
                let menu = find().or_else(|| new.iter().find_map(menu_in_window));
                found = menu.map(|m| {
                    let windows = menu_windows_of(&m, &new, t.window.pid);
                    (m, windows)
                });
            }
            found.is_some()
        });
        if let Some(e) = failed {
            return Err(e);
        }
        if let Some(found) = found {
            // Menu up: give back a pending theft if armed.
            if armed {
                key_focus::menu_opened();
            }
            return Ok(found);
        }
        // Window but no element: close it, never leave it unrecorded.
        if !unread.is_empty() {
            let escape_to = escape_route(t, &unread);
            escape_while_showing(escape_to, &unread);
            // Escape-proof (Finder's context menu): recorded until next call closes it.
            if showing(&unread) {
                *self.opened.lock().unwrap_or_else(|e| e.into_inner()) = Some(Opened {
                    window_id: t.id(),
                    pid: t.window.pid,
                    menu: None,
                    windows: unread,
                    escape_to,
                    // Unread: its items cannot be told apart.
                    has_hidden: true,
                    keyboard_held: true,
                    nested_hidden: true,
                });
                return Err(DesktopError::Failed(menus::MENU_UNREAD_OPEN.into()));
            }
            return Err(DesktopError::Failed(menus::MENU_UNREAD.into()));
        }
        Err(DesktopError::Failed(MENU_DID_NOT_OPEN.into()))
    }

    /// Opens `el`'s menu with `action` and waits until it shows.
    fn open_menu(&self, t: &Target, el: &Ax, action: &str) -> DResult<OpenedMenu> {
        let app = Ax::application(t.window.pid).ok_or_else(|| {
            DesktopError::TargetNotFound(format!("the app of window {}", t.window.id))
        })?;
        self.close_before_opening()?;
        let guard = KeyGuard::arm(t, self.guard());
        let before = menu_window_ids();
        let start = Instant::now();
        let (tx, rx) = mpsc::channel();
        let presser = el.clone();
        let action = action.to_string();
        presser.set_timeout(PRESS_TIMEOUT_SECONDS);
        let pressing = std::thread::Builder::new().name("cu-menu-press".into()).spawn(move || {
            let _ = tx.send(presser.perform(&action));
        });
        if let Err(e) = pressing {
            el.set_timeout(super::ax::MESSAGE_TIMEOUT_SECONDS);
            return Err(DesktopError::Failed(format!("opening the menu: start the press: {e}")));
        }
        let opened = self.await_menu(
            t,
            &before,
            guard.armed(),
            || match rx.try_recv() {
                Ok(Err(e)) if e != AX_CANNOT_COMPLETE => Some(ax_error(e, "opening the menu")),
                _ => None,
            },
            || shown_menu(el, &app),
        );
        el.set_timeout(super::ax::MESSAGE_TIMEOUT_SECONDS);
        let (menu, windows) = opened?;
        Ok((menu, windows, start, guard))
    }

    /// Closes without choosing: `AXCancel`, then Escape only while shown.
    pub(super) fn cancel_menu(&self, t: &Target, menu: &Ax, windows: &[u32]) {
        cancel(menu, windows, escape_route(t, windows));
    }

    /// [`Self::cancel_menu`]; records a menu still showing. True when closed.
    fn cancel_or_record(&self, t: &Target, menu: &Ax, windows: &[u32]) -> bool {
        self.cancel_menu(t, menu, windows);
        if !showing(windows) {
            return true;
        }
        *self.opened.lock().unwrap_or_else(|e| e.into_inner()) = Some(Opened {
            window_id: t.id(),
            pid: t.window.pid,
            menu: Some(menu.clone()),
            windows: windows.to_vec(),
            escape_to: escape_route(t, windows),
            // Kept only because it would not close: arrows stay refused.
            has_hidden: true,
            keyboard_held: true,
            nested_hidden: true,
        });
        false
    }

    /// Fails `err`, or MENU_DID_NOT_CLOSE if it stays.
    fn close_and_fail(
        &self,
        t: &Target,
        menu: &Ax,
        windows: &[u32],
        err: DesktopError,
    ) -> DesktopError {
        if self.cancel_or_record(t, menu, windows) {
            err
        } else {
            DesktopError::Failed(format!("{} ({err})", menus::MENU_DID_NOT_CLOSE))
        }
    }

    /// Closes the left-open menu; one still shown refuses the new one (one record).
    fn close_before_opening(&self) -> DResult<()> {
        self.close_opened();
        let still = self.opened.lock().unwrap_or_else(|e| e.into_inner()).is_some();
        if still && self.any_recorded_menu_showing() {
            return Err(DesktopError::Failed(menus::MENU_DID_NOT_CLOSE.into()));
        }
        Ok(())
    }

    /// Whether the recorded menu (any app) still shows.
    fn any_recorded_menu_showing(&self) -> bool {
        let opened = self.opened.lock().unwrap_or_else(|e| e.into_inner());
        opened.as_ref().is_some_and(|o| showing(&o.windows))
    }

    /// Before foreground keys to `t`: close other apps' menus (they'd eat the keys);
    /// refuse if one stays.
    pub(super) fn refuse_other_menus(&self, t: &Target) -> DResult<()> {
        self.close_other_menus(t);
        let other = {
            let opened = self.opened.lock().unwrap_or_else(|e| e.into_inner());
            opened.as_ref().is_some_and(|o| o.pid != t.window.pid && showing(&o.windows))
        };
        if other {
            return Err(DesktopError::Unsupported(menus::OTHER_MENU_KEYS_REFUSAL.into()));
        }
        Ok(())
    }

    /// `pid`'s open menu has deny-listed items (arrows refused).
    pub(super) fn open_menu_hides_items(&self, pid: i32) -> bool {
        let opened = self.opened.lock().unwrap_or_else(|e| e.into_inner());
        opened.as_ref().is_some_and(|o| o.pid == pid && o.has_hidden && showing(&o.windows))
    }

    /// A left-open menu holds the keyboard and may hide an item: arrows and submenus
    /// are refused (protected items count). list_opened's menus hide nothing, so pass.
    pub(super) fn held_menu_guards_keys(&self) -> bool {
        let held = {
            let opened = self.opened.lock().unwrap_or_else(|e| e.into_inner());
            opened
                .as_ref()
                .is_some_and(|o| o.keyboard_held && o.nested_hidden && showing(&o.windows))
        };
        // Whether or not anything is denied: a protected app's item counts.
        held
    }

    /// No submenu opens while a held menu may hide items: one could get the highlight
    /// and Return run it. `click` with `menu_item` picks in one call.
    pub(super) fn refuse_submenu_open(&self, el: &Ax) -> DResult<()> {
        if !self.held_menu_guards_keys() {
            return Ok(());
        }
        let role = el.attr("AXRole").map(|r| r.and_then(|r| r.as_string()));
        let item = match role {
            Ok(r) => r.as_deref() == Some("AXMenuItem"),
            Err(_) => true,
        };
        if item && el.attr("AXChildren").map_or(true, |c| c.is_some_and(|c| !c.items().is_empty()))
        {
            return Err(DesktopError::Unsupported(menus::SUBMENU_HELD_REFUSAL.into()));
        }
        Ok(())
    }

    /// The pid and windows of the recorded menu, while it shows.
    pub(super) fn recorded_menu(&self) -> Option<(i32, Vec<u32>)> {
        let opened = self.opened.lock().unwrap_or_else(|e| e.into_inner());
        opened.as_ref().filter(|o| showing(&o.windows)).map(|o| (o.pid, o.windows.clone()))
    }

    /// Closes the left-open menu (Escape to its window: an app-wide Escape misses
    /// Finder's context menu). True if closed; one still showing stays recorded.
    pub(super) fn close_opened(&self) -> bool {
        let opened = self.opened.lock().unwrap_or_else(|e| e.into_inner()).take();
        match opened {
            Some(o) if showing(&o.windows) => {
                match &o.menu {
                    Some(menu) => cancel(menu, &o.windows, o.escape_to),
                    None => escape_while_showing(o.escape_to, &o.windows),
                }
                if showing(&o.windows) {
                    let mut slot = self.opened.lock().unwrap_or_else(|e| e.into_inner());
                    if slot.is_none() {
                        *slot = Some(o);
                    }
                    return false;
                }
                true
            }
            _ => false,
        }
    }

    /// Before pointer actions on `t`: close menus of other apps or windows; `t`'s app's
    /// stays (the caller's hit test refuses hidden items).
    pub(super) fn close_other_menus(&self, t: &Target) {
        if !self.menu_open_in(t.window.pid) {
            self.close_opened();
        }
    }

    /// Records the menu left open for `t`'s window and reports its items.
    fn leave_open(
        &self,
        t: &Target,
        menu: Ax,
        windows: Vec<u32>,
        all: Vec<Item>,
        (keyboard_held, nested_hidden, names_ready): (bool, bool, bool),
        route: &str,
    ) -> ActionOutcome {
        let hidden = all.iter().filter(|i| i.denied).count();
        // Read again after the settle: the menu is still shown.
        let shown_check = super::readback::Check::shown(&menu);
        *self.opened.lock().unwrap_or_else(|e| e.into_inner()) = Some(Opened {
            window_id: t.id(),
            pid: t.window.pid,
            menu: Some(menu),
            escape_to: escape_route(t, &windows),
            windows,
            has_hidden: hidden > 0,
            keyboard_held,
            nested_hidden: nested_hidden || hidden > 0,
        });
        let visible: Vec<Item> = all.into_iter().filter(|i| !i.denied).collect();
        let more = visible.len().saturating_sub(menus::LISTED_ITEMS_MAX);
        let shown = visible
            .into_iter()
            .take(menus::LISTED_ITEMS_MAX)
            .map(|mut i| {
                i.detail();
                i.info
            })
            .collect();
        // The menu was read from accessibility: it opened.
        let mut out = ActionOutcome::confirmed(route);
        out.expect = self.keep_check(Some(shown_check));
        if let Some(note) = loading_note(names_ready) {
            out.note = note.into();
        }
        let mut report = MenuReport::open(shown, hidden);
        report.more = more;
        out.menu = Some(report);
        out
    }

    /// Leaves a just-opened menu open with its items, unless unsafe: the guard armed
    /// but focus didn't return (window looks active), or it couldn't arm and
    /// [`held_menu_decision`] says close (hidden item, submenu, names loading: typing
    /// could select a hidden item for Return). One-call picks never leave it open.
    fn list_opened(&self, t: &Target, opened: OpenedMenu, route: &str) -> DResult<ActionOutcome> {
        let (menu, windows, _, guard) = opened;
        let keyboard = guard.report();
        // Armed but focus kept by the menu: list and close, as on the fallback.
        let kept = guard.armed() && keyboard == "menu";
        // `items` snapshots the names source for each denied flag: wait first,
        // then reuse this readiness for safety and `leave_open`'s loading note.
        let names_ready = workspace::app_names_ready_soon();
        let all = items(self, &menu);
        let held = !guard.armed() || kept;
        let decision = held_menu_decision(
            held,
            kept,
            all.iter().any(|i| i.denied),
            all.iter().any(|i| i.info.submenu),
            names_ready,
        );
        let nested_hidden = decision != HeldMenu::LeaveOpen;
        if nested_hidden {
            if decision == HeldMenu::Loading {
                let refused = DesktopError::Unsupported(menus::APP_NAMES_LOADING.into());
                return Err(self.close_and_fail(t, &menu, &windows, refused));
            }
            let hidden = all.iter().filter(|i| i.denied).count();
            let visible: Vec<Item> = all.into_iter().filter(|i| !i.denied).collect();
            let more = visible.len().saturating_sub(menus::LISTED_ITEMS_MAX);
            // A menu that kept the keyboard closes first: no detail reads.
            let shown: Vec<MenuItemInfo> = visible
                .into_iter()
                .take(menus::LISTED_ITEMS_MAX)
                .map(|mut i| {
                    if !kept {
                        i.detail();
                    }
                    i.info
                })
                .collect();
            if !self.cancel_or_record(t, &menu, &windows) {
                return Err(DesktopError::Failed(menus::MENU_DID_NOT_CLOSE.into()));
            }
            let mut out = ActionOutcome::delivered(route);
            if kept {
                out.note = format!("keyboard handoff: {}", key_focus::note());
            }
            let mut report = MenuReport::listed(shown, hidden);
            report.more = more;
            report.keyboard = keyboard;
            out.menu = Some(report);
            return Ok(out);
        }
        let mut out =
            self.leave_open(t, menu, windows, all, (held, nested_hidden, names_ready), route);
        if let Some(report) = out.menu.as_mut() {
            report.keyboard = keyboard;
        }
        Ok(out)
    }

    /// Opens `el`'s menu and leaves it open, with its items in the result.
    pub(super) fn open_and_list(
        &self,
        t: &Target,
        el: &Ax,
        action: &str,
    ) -> DResult<ActionOutcome> {
        let opened = self.open_menu(t, el, action)?;
        let route = format!("ax_{}_menu", roles::snake(action));
        let mut out = self.list_opened(t, opened, &route)?;
        if let Some(frame) = el.frame() {
            out = out.at(roles::center(&frame));
        }
        Ok(out)
    }

    /// Opens a pop-up's menu, presses item `value`, waits for it to close.
    pub(super) fn pick_by_opening(
        &self,
        t: &Target,
        el: &Ax,
        element_id: &str,
        value: &str,
    ) -> DResult<ActionOutcome> {
        let before = el.value_text();
        let opened = self.open_menu(t, el, "AXPress")?;
        self.pick_in(t, opened, value, Some((el, element_id, before)))
    }

    /// Presses item `value` of an open menu and waits for close: visible
    /// first, hidden match refused, full deny-list check. With `popup`, its
    /// new value confirms; else the close does.
    fn pick_in(
        &self,
        t: &Target,
        opened: OpenedMenu,
        value: &str,
        popup: Option<(&Ax, &str, Option<String>)>,
    ) -> DResult<ActionOutcome> {
        let (menu, windows, opened, guard) = opened;
        let refuse = |msg: String| -> DResult<ActionOutcome> {
            let refused =
                DesktopError::Unsupported(format!("{msg} (keyboard: {})", guard.report()));
            Err(self.close_and_fail(t, &menu, &windows, refused))
        };
        // A path ("Sort By > Name") walks submenus, each level checked.
        let path = menus::menu_path(value);
        let mut level = menu.clone();
        let mut chosen: Option<Item> = None;
        for (n, part) in path.iter().enumerate() {
            let last = n + 1 == path.len();
            // Wait for the app-name index before `items` snapshots policy flags,
            // else denied/protected items can show as visible.
            let names_ready = workspace::app_names_ready_soon();
            let mut all = items(self, &level);
            let titles: Vec<String> = all.iter().map(|i| i.info.title.clone()).collect();
            let hidden: Vec<bool> = all.iter().map(|i| i.denied).collect();
            // Nothing is chosen while app names load (protected apps always apply).
            let picked = match gated_pick(names_ready, &titles, &hidden, part) {
                Ok(p) => p,
                Err(why) => return refuse(why.into()),
            };
            let mut item = match picked {
                menus::Pick::Item(i) => all.swap_remove(i),
                menus::Pick::Hidden => return refuse(menus::denied_item_refusal(Some(part))),
                menus::Pick::Missing(found) => {
                    let shown: Vec<String> =
                        all.iter().filter(|i| !i.denied).map(|i| i.info.title.clone()).collect();
                    return refuse(menus::not_found(part, &found, &shown));
                }
            };
            item.detail();
            if item.info.disabled {
                return refuse(format!("the item {:?} is disabled", item.info.title));
            }
            // The full check (LaunchServices names too) on each item chosen.
            if let Some(reason) = self.opened_item_reason(&item.el) {
                return refuse(menus::block_message(reason, Some(part)));
            }
            if last {
                if item.info.submenu {
                    return refuse(format!(
                        "the item {:?} opens a submenu; give the path to an item in it (\"{} > …\")",
                        item.info.title, item.info.title
                    ));
                }
                chosen = Some(item);
                break;
            }
            // Apps fill Open With, Services etc. only when the submenu opens.
            let Some(sub) = open_submenu(&item.el) else {
                return refuse(format!("the item {:?} opens no submenu", item.info.title));
            };
            level = sub;
        }
        let Some(item) = chosen else {
            return refuse(menus::not_found(value, &ItemMatch::NotFound, &[]));
        };
        // Pop-up baseline: already showing the item, no change; unreadable, no read-back.
        let check = popup
            .as_ref()
            .and_then(|(el, _, _)| super::readback::Check::title(el, &item.info.title));
        if let Err(e) = item.el.perform("AXPress") {
            let failed = ax_error(e, &format!("the item {:?}", item.info.title));
            return Err(self.close_and_fail(t, &menu, &windows, failed));
        }
        let title = item.info.title;
        // A pop-up shows the item ~0.2 s after the press; a menu button
        // shows no value, so its close ends it.
        let before = popup.as_ref().and_then(|p| p.2.clone());
        let read = || popup.as_ref().and_then(|p| p.0.value_text());
        let shows_value = before.as_deref().is_some_and(|v| !v.trim().is_empty());
        let mut after = read();
        let closed = wait_for(CLOSE_WAIT, || {
            after = read();
            !showing(&windows) && (!shows_value || after != before)
        });
        let stays = showing(&windows) && !self.cancel_or_record(t, &menu, &windows);
        let open_ms = opened.elapsed().as_millis() as u64;
        // A pop-up confirms by showing the item after the settle. A context
        // menu closing means delivered, effect unread.
        let confirmed = match &popup {
            Some(_) => after.as_deref().is_some_and(|a| roles::same_title(a, &title)),
            None => false,
        };
        let route = if popup.is_some() { "ax_menu_open_pick" } else { "ax_context_menu_pick" };
        let mut out = if confirmed {
            ActionOutcome::confirmed(route)
        } else {
            ActionOutcome::delivered(route)
        };
        if let Some((_, element_id, _)) = &popup
            && !closed
            && after == before
        {
            out.note = format!(
                "pressed {title:?} in element {element_id}'s menu; the pop-up reads back its old value"
            );
        }
        if stays {
            out.note = format!("{} {}", out.note, menus::MENU_DID_NOT_CLOSE).trim().to_string();
        }
        if popup.is_some() {
            out.expect = self.keep_check(check);
        } else if closed && !stays {
            out.note = format!("{} pressed {title:?}; its effect is not read back", out.note)
                .trim()
                .to_string();
        }
        let mut report = MenuReport::picked(&title, Some(open_ms));
        report.keyboard = guard.report();
        out.menu = Some(report);
        if let Some(frame) = popup.as_ref().and_then(|p| p.0.frame()) {
            out = out.at(roles::center(&frame));
        }
        Ok(out)
    }

    /// Opens the context menu at a point: `AXShowMenu` on the element or an
    /// ancestor, else a right click. None if no menu.
    fn open_context(&self, t: &Target, at: Point) -> DResult<Option<OpenedMenu>> {
        let pid = t.window.pid;
        let app = Ax::application(pid)
            .ok_or_else(|| DesktopError::TargetNotFound(format!("the app of window {}", t.id())))?;
        let mut el = app.element_at(at.x, at.y);
        for _ in 0..8 {
            let Some(current) = el.take() else { break };
            if current.actions().iter().any(|a| a == "AXShowMenu") {
                return self.open_menu(t, &current, "AXShowMenu").map(Some);
            }
            el = current.element("AXParent");
        }
        self.close_before_opening()?;
        let guard = KeyGuard::arm(t, self.guard());
        let before = menu_window_ids();
        let start = Instant::now();
        let route = Route::Pid { pid, window: t.window.id };
        super::activation::post_unprimed(route, |p| {
            input::click(p, at, Button::Right, 1, 0, Duration::ZERO, super::aimed(pid)?)
        })
        .unwrap_or_else(|| {
            Err(DesktopError::Unsupported(super::activation::PRIMED_KEYS_REFUSAL.into()))
        })?;
        let find = || {
            app.element("AXShownMenuUIElement")
                .filter(is_menu)
                .or_else(|| app.elements("AXChildren").into_iter().find(is_menu))
        };
        match self.await_menu(t, &before, guard.armed(), || None, find) {
            Ok((menu, windows)) => Ok(Some((menu, windows, start, guard))),
            // The click was delivered and showed no menu (nothing there has one).
            Err(DesktopError::Failed(m)) if m == MENU_DID_NOT_OPEN => Ok(None),
            Err(e) => Err(e),
        }
    }

    /// A context menu at a point, left open (per [`Self::list_opened`]).
    pub(super) fn context_menu_at(&self, t: &Target, at: Point) -> DResult<ActionOutcome> {
        match self.open_context(t, at)? {
            Some(opened) => Ok(self.list_opened(t, opened, "context_menu")?.at(at)),
            None => Ok(ActionOutcome::delivered("pid_event").at(at)),
        }
    }

    /// Presses context-menu item `value` at a point; never left open.
    pub(super) fn context_pick_at(
        &self,
        t: &Target,
        at: Point,
        value: &str,
    ) -> DResult<ActionOutcome> {
        let Some(opened) = self.open_context(t, at)? else {
            return Err(DesktopError::Failed(MENU_DID_NOT_OPEN.into()));
        };
        Ok(self.pick_in(t, opened, value, None)?.at(at))
    }

    /// Presses item `value` of an element's `AXShowMenu` menu, then closes.
    pub(super) fn element_menu_pick(
        &self,
        t: &Target,
        el: &Ax,
        value: &str,
    ) -> DResult<ActionOutcome> {
        let opened = self.open_menu(t, el, "AXShowMenu")?;
        let mut out = self.pick_in(t, opened, value, None)?;
        if let Some(frame) = el.frame() {
            out = out.at(roles::center(&frame));
        }
        Ok(out)
    }
}
