//! The macOS desktop: the Accessibility API for trees and semantic actions,
//! CGEvents posted to the target process for pointer and key input, the
//! window server's list for windows, NSWorkspace for apps, and pixels from
//! the hosting worker (ScreenCaptureKit) with a CoreGraphics fallback.
//!
//! Background-first (see [`crate::desktop`]): no app is activated and the
//! person's pointer never moves unless the call asked for
//! [`Delivery::Foreground`].

mod actions;
mod activation;
mod alerts;
mod ax;
mod capture;
mod cgwindows;
mod displays;
mod idle;
mod input;
mod key_focus;
mod keymap;
mod locked_keys;
mod menus;
pub mod overlay;
mod readback;
mod roles;
mod sys;
#[cfg(test)]
mod tests;
mod uncover;
mod watch;
mod workspace;

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};

use crate::desktop::*;
use crate::keys::KeyCombo;
use ax::{Ax, ElementCache};
use cgwindows::CgWindow;

pub use idle::person_activity;
pub use overlay::{cursor_overlay, run_with_app};

pub struct MacDesktop {
    host: Option<Arc<dyn HostServices>>,
    elements: ElementCache,
    menu_guard: std::sync::RwLock<Option<Arc<dyn MenuGuard>>>,
    /// The engine's menu policy for the current call ([`crate::menus`]).
    menu_policy: Mutex<crate::menus::MenuPolicy>,
    /// The menu a call opened and left open, and its window.
    opened: Mutex<Option<menus::Opened>>,
    /// Read-backs the engine asks for after an action settled.
    checks: Mutex<readback::Checks>,
}

impl MacDesktop {
    pub fn new(host: Option<Arc<dyn HostServices>>) -> Self {
        Self {
            host,
            elements: ElementCache::default(),
            menu_guard: std::sync::RwLock::new(None),
            menu_policy: Mutex::new(crate::menus::MenuPolicy::default()),
            opened: Mutex::new(None),
            checks: Mutex::new(readback::Checks::default()),
        }
    }

    /// Keeps `check` for the engine's read-back after the settle (its
    /// intended change goes with it; see [`readback`]): the [`Expect`] an
    /// action's outcome carries.
    fn keep_check(&self, check: Option<readback::Check>) -> Option<Expect> {
        let check = check?;
        Some(self.checks.lock().unwrap_or_else(std::sync::PoisonError::into_inner).add(check))
    }

    fn guard(&self) -> Option<Arc<dyn MenuGuard>> {
        self.menu_guard.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Whether the deny list or the protected apps hide and refuse this menu
    /// item (Recent Items, Open With and Services entries that reach a
    /// denied or protected app), with its title already read (one read, so
    /// the name checked is the one the caller has), telling a real block
    /// from a name not resolved yet (for an honest refusal). Names come from
    /// LaunchServices-backed [`workspace::apps_named`] (the menu bar and
    /// shortcuts). A title that cannot be read is refused by the caller,
    /// whatever the deny list.
    fn menu_item_check_titled(&self, item: &Ax, title: &str) -> roles::ItemCheck {
        self.menu_item_check_with(item, title, &workspace::apps_named)
    }

    /// [`Self::menu_item_check_titled`] with the given names.
    fn menu_item_check_with(
        &self,
        item: &Ax,
        title: &str,
        resolve: &dyn Fn(&str) -> Option<Vec<String>>,
    ) -> roles::ItemCheck {
        if self.guard().is_none() {
            return roles::ItemCheck::Allowed;
        }
        self.menu_item_check_in(ax::menu_context(item).as_ref(), title, resolve)
    }

    /// [`Self::menu_item_check_with`] with the item's place in the menus
    /// already read (None: it could not be). No AX read: usable inside a
    /// key-in-app scope, to hold an item's new title to the deny list with
    /// the place read before the scope opened.
    fn menu_item_check_in(
        &self,
        place: Option<&ax::MenuContext>,
        title: &str,
        resolve: &dyn Fn(&str) -> Option<Vec<String>>,
    ) -> roles::ItemCheck {
        let Some(guard) = self.guard() else { return roles::ItemCheck::Allowed };
        // Without its place in the menus (its own chain could not be read)
        // the item is still checked by name (protected apps count with
        // nothing denied); while something is denied it is blocked: an item
        // above it cannot be read.
        let Some((top_index, depth, siblings)) = place else {
            if guard.denies_any() {
                return roles::ItemCheck::Unplaced;
            }
            let ctx = roles::MenuItemContext {
                title,
                top_index: None,
                depth: 0,
                siblings: &[],
                launch: None,
            };
            return roles::menu_item_check(&*guard, &ctx, resolve);
        };
        // Siblings whose titles could not be read are unknown: no launch-list
        // inference from them; the launch-list rule applies while something
        // is denied (fail closed).
        let launch = siblings.is_none().then(|| guard.denies_any());
        let siblings: &[String] = siblings.as_deref().unwrap_or_default();
        let ctx = roles::MenuItemContext {
            title,
            top_index: *top_index,
            depth: *depth,
            siblings,
            launch,
        };
        roles::menu_item_check(&*guard, &ctx, resolve)
    }

    fn denies_any(&self) -> bool {
        self.guard().is_some_and(|g| g.denies_any())
    }

    /// Why one element of an opened menu (a pop-up, a context menu) is
    /// hidden and refused, reading what it needs from AX (one element: a
    /// press or a click; a walk over many uses [`Self::opened_item_known`]);
    /// None when it is not. Names come from the same [`workspace::NameSource`]
    /// the listing uses, so the press refuses exactly what the listing hides.
    fn opened_item_reason(&self, item: &Ax) -> Option<crate::menus::BlockReason> {
        use crate::menus::BlockReason;
        let guard = self.guard()?;
        let title = match item.attr("AXTitle") {
            Ok(v) => v.and_then(|v| v.as_string()).unwrap_or_default(),
            // Unreadable: blocked, whatever the deny list.
            Err(_) => return Some(BlockReason::Unreadable),
        };
        let names = workspace::NameSource::now();
        let resolve = |n: &str| names.resolve(n);
        let check = self.menu_item_check_with(item, &title, &resolve);
        if check == roles::ItemCheck::Unplaced {
            return Some(BlockReason::Unreadable);
        }
        let path = menus::item_path_checked(item);
        press_reason(&*guard, check, &title, path.as_deref(), &|n| names.cold_answer(n), &resolve)
    }

    /// Whether a menu item a walk or a menu listing reached is hidden and
    /// refused, from what was already read: no AX reads of its own (a font
    /// pop-up holds thousands of items). Names come from `names`, fetched
    /// once for the walk (the index plus the blocked apps known before it).
    fn opened_item_known(&self, it: &ax::OpenedItem, names: &workspace::NameSource) -> bool {
        let Some(guard) = self.guard() else { return false };
        // Unreadable: blocked, whatever the deny list.
        if it.title_failed {
            return true;
        }
        let ctx = roles::MenuItemContext {
            title: it.title,
            top_index: None,
            depth: it.depth,
            siblings: &[],
            launch: Some(it.launch),
        };
        listing_blocked(&*guard, &ctx, it.path, &|n| names.resolve(n))
    }

    /// Whether items at this menu depth need their menu's titles: only a
    /// launch list (depth 2 and more) while anything is denied reads them.
    fn opened_needs_siblings(&self, depth: usize) -> bool {
        depth >= 2 && self.denies_any()
    }

    fn menu_policy(&self) -> crate::menus::MenuPolicy {
        self.menu_policy.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

/// The opened-menu rules past the menu bar's: an item under one that cannot
/// be read is blocked while anything is denied; under Services, Quick
/// Actions, Share, Open With or Recent Items (or a title above that cannot
/// be read), while anything is denied, only an item that names an allowed
/// installed app may run ("Services Settings…", "Make Sticky", "Customize…"
/// can open or hand data to any app); and any run of words in its title or
/// in the items above that names a denied or protected app blocks it.
fn opened_rules(
    guard: &dyn MenuGuard,
    title: &str,
    path: Option<&[String]>,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> bool {
    // An item above it cannot be read: while something is denied it is
    // hidden and refused (the listing and the press agree).
    if path.is_none() && guard.denies_any() {
        return true;
    }
    if guard.denies_any() && roles::in_opened_launch_list(path, workspace::launch_submenu_titles())
    {
        let name = roles::menu_app_name(title).0;
        let ids = resolve(name).unwrap_or_default();
        if ids.is_empty() || ids.iter().any(|id| guard.app_blocked(id, name)) {
            return true;
        }
    }
    std::iter::once(title)
        .chain(path.unwrap_or_default().iter().map(String::as_str))
        .any(|t| crate::menus::title_names_blocked_app(guard, t, resolve))
}

/// The rules of [`opened_rules`] that need no app names: a word run of the
/// title or the path above it that the guard blocks by name (a `name:`
/// entry, a protected app's name). A block here is real, loading or not.
pub(super) fn opened_rules_name_free(
    guard: &dyn MenuGuard,
    title: &str,
    path: Option<&[String]>,
) -> bool {
    let no_names = |_: &str| -> Option<Vec<String>> { Some(Vec::new()) };
    std::iter::once(title)
        .chain(path.unwrap_or_default().iter().map(String::as_str))
        .any(|t| crate::menus::title_names_blocked_app(guard, t, &no_names))
}

/// Why an opened-menu item past the menu-bar rule is hidden and refused,
/// and how to say it, in this order: an item above it that cannot be read
/// while something is denied is Unreadable; a name-free block, or a word
/// run that names a blocked app known before the index (`cold`), is
/// Denied; a name the menu-bar rule could not resolve yet (`menu_unknown`)
/// is Loading; the full rules on the index (`indexed`) block as Loading
/// when it left a name unanswered during this check, else as Denied.
/// Whether it blocks at all is exactly what [`opened_rules`] says with the
/// same index, which the listing uses. Pure, for tests.
pub(super) fn opened_reason(
    guard: &dyn MenuGuard,
    title: &str,
    path: Option<&[String]>,
    menu_unknown: bool,
    cold: &dyn Fn(&str) -> Option<Vec<String>>,
    indexed: &dyn Fn(&str) -> Option<Vec<String>>,
) -> Option<crate::menus::BlockReason> {
    use crate::menus::BlockReason;
    if path.is_none() && guard.denies_any() {
        return Some(BlockReason::Unreadable);
    }
    if opened_rules_name_free(guard, title, path) {
        return Some(BlockReason::Denied);
    }
    let cold_hit = std::iter::once(title)
        .chain(path.unwrap_or_default().iter().map(String::as_str))
        .any(|t| crate::menus::title_names_blocked_app(guard, t, cold));
    if cold_hit {
        return Some(BlockReason::Denied);
    }
    if menu_unknown {
        return Some(BlockReason::Loading);
    }
    let unanswered = std::cell::Cell::new(false);
    let tracked = |name: &str| {
        let ids = indexed(name);
        if ids.is_none() {
            unanswered.set(true);
        }
        ids
    };
    opened_rules(guard, title, path, &tracked)
        .then(|| if unanswered.get() { BlockReason::Loading } else { BlockReason::Denied })
}

/// Whether the listing hides an opened-menu item whose title was read: the
/// menu-bar rule or the opened-menu rules, on `resolve`. Pure, for tests.
pub(super) fn listing_blocked(
    guard: &dyn MenuGuard,
    ctx: &roles::MenuItemContext,
    path: Option<&[String]>,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> bool {
    roles::menu_item_blocked(guard, ctx, resolve) || opened_rules(guard, ctx.title, path, resolve)
}

/// Why the press refuses an opened-menu item whose title was read, given
/// the menu-bar rule's check on the same `resolve`: a block is Denied; else
/// [`opened_reason`]. It refuses exactly what [`listing_blocked`] hides for
/// the same context and names. Pure, for tests.
pub(super) fn press_reason(
    guard: &dyn MenuGuard,
    check: roles::ItemCheck,
    title: &str,
    path: Option<&[String]>,
    cold: &dyn Fn(&str) -> Option<Vec<String>>,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> Option<crate::menus::BlockReason> {
    use crate::menus::BlockReason;
    match check {
        roles::ItemCheck::Blocked => Some(BlockReason::Denied),
        roles::ItemCheck::Unplaced => Some(BlockReason::Unreadable),
        roles::ItemCheck::Unknown | roles::ItemCheck::Allowed => {
            opened_reason(guard, title, path, check == roles::ItemCheck::Unknown, cold, resolve)
        }
    }
}

/// A resolved window: the window server's entry and its app's identity.
struct Target {
    window: CgWindow,
}

impl Target {
    fn id(&self) -> String {
        self.window.id.to_string()
    }
}

/// The desktop's own lock check, under the engine's ([`crate::locked`]): a
/// screen that locked after the engine read it still gets nothing at the
/// system-wide input queue, no launch and no activation.
pub(super) fn refuse_if_locked(what: &str) -> DResult<()> {
    if crate::locked::session_screen_locked() {
        return Err(DesktopError::Locked(format!(
            "This Mac is locked, so {what} was not done: on a locked Mac it would reach the lock screen. Ask the person to unlock it."
        )));
    }
    Ok(())
}

fn grant(granted: bool) -> Grant {
    if granted { Grant::Granted } else { Grant::Denied }
}

/// The frontmost app's pid: the system-wide focused application as the
/// window server reports it (NSWorkspace's reading can lag in a process
/// whose main run loop is busy), else NSWorkspace's.
pub(super) fn frontmost_pid() -> Option<i32> {
    Ax::system_wide()
        .and_then(|s| s.element("AXFocusedApplication"))
        .and_then(|a| a.pid())
        .or_else(workspace::frontmost_pid)
}

/// Which app is "front", by what each caller needs:
/// - [`frontmost_pid`]: the app with keyboard focus (AX's focused
///   application, else NSWorkspace). A non-activating panel (Spotlight,
///   Raycast) has the keyboard while another app stays active.
/// - [`active_pid`]: the active app (NSWorkspace `frontmostApplication`),
///   whose windows AppKit treats as active; a non-activating panel does not
///   change it.
/// - [`press_aiming`]: a posted press names its window only when the
///   target is both the active app and the keyboard's, each read right
///   before the post; readings that disagree, or one unread, post nothing.
pub(super) fn active_pid() -> Option<i32> {
    workspace::frontmost_pid()
}

/// How a press posted to `pid` right now is aimed ([`locked_keys::press_aiming_now`]).
pub(super) fn press_aiming(pid: i32) -> roles::Aiming {
    locked_keys::press_aiming_now(locked_keys::locked(), active_pid(), frontmost_pid(), pid)
}

/// The press aiming as the posting function takes it: addressed or not,
/// or the refusal.
/// Readings that disagree (an app activating, a panel taking the keyboard
/// for a moment) are read again for up to [`crate::reread::REREAD_WAIT`]
/// before the press is refused; nothing is posted in between.
pub(super) fn aimed(pid: i32) -> DResult<bool> {
    let aiming = crate::reread::reread(crate::reread::REREAD_WAIT, || {
        Some(press_aiming(pid)).filter(|a| *a != roles::Aiming::Refuse)
    });
    match aiming {
        Some(roles::Aiming::Addressed) => Ok(true),
        Some(roles::Aiming::Unaddressed) => Ok(false),
        Some(roles::Aiming::Refuse) | None => {
            Err(DesktopError::Unsupported(roles::FRONT_UNSURE.into()))
        }
    }
}

fn post_event_granted() -> bool {
    // SAFETY: no arguments.
    unsafe { sys::CGPreflightPostEventAccess() }
}

impl MacDesktop {
    /// The window server's entry for `window_id`, a normal app window.
    fn target(&self, window_id: &str) -> DResult<Target> {
        let id: u32 = window_id
            .trim()
            .parse()
            .map_err(|_| DesktopError::TargetNotFound(format!("window {window_id}")))?;
        let window = cgwindows::by_id(id)
            .filter(|w| w.layer == 0)
            .ok_or_else(|| DesktopError::TargetNotFound(format!("window {window_id}")))?;
        Ok(Target { window })
    }

    /// The window's app and window accessibility elements.
    fn ax_window(&self, t: &Target) -> DResult<(Ax, Ax)> {
        ax::find_window(t.window.pid, t.window.id, &t.window.frame, &t.window.title)
    }

    fn element(&self, t: &Target, element_id: &str) -> DResult<Ax> {
        self.elements.lookup(&t.id(), element_id)
    }

    fn require_input(&self) -> DResult<()> {
        if post_event_granted() || ax::trusted() {
            Ok(())
        } else {
            Err(DesktopError::PermissionMissing("accessibility".into()))
        }
    }

    /// The apps that own the given windows, looked up fresh by pid
    /// (NSRunningApplication), so the answer never waits on a run loop.
    /// Computer Use works on windows, so the window server's window owners
    /// are the apps it can see: no process list is read.
    fn apps_of(&self, windows: &[CgWindow]) -> HashMap<i32, workspace::RunningApp> {
        let pids: HashSet<i32> =
            windows.iter().filter(|w| w.is_app_window()).map(|w| w.pid).collect();
        pids.into_iter().filter_map(|pid| workspace::app_for_pid(pid).map(|a| (pid, a))).collect()
    }

    fn request_direct(&self, which: &str) -> DResult<()> {
        match which {
            "accessibility" => {
                let key = sys::Cf::retained(
                    // SAFETY: an immortal CFString constant.
                    unsafe { sys::kAXTrustedCheckOptionPrompt },
                );
                let value = sys::Cf::boolean(true);
                let options = key.zip(value).and_then(|(k, v)| sys::Cf::dictionary(&k, &v));
                let ptr = options.as_ref().map_or(std::ptr::null(), sys::Cf::ptr);
                // SAFETY: ptr is null or a live dictionary.
                unsafe { sys::AXIsProcessTrustedWithOptions(ptr) };
                Ok(())
            }
            "screen_capture" => {
                // SAFETY: no arguments; shows the OS prompt once.
                unsafe { sys::CGRequestScreenCaptureAccess() };
                Ok(())
            }
            "input" => {
                // SAFETY: no arguments.
                unsafe { sys::CGRequestPostEventAccess() };
                Ok(())
            }
            other => Err(DesktopError::Unsupported(format!("no permission named {other}"))),
        }
    }

    /// Off-screen windows count only when Accessibility knows them as real
    /// windows (minimized or hidden); the window server also lists many
    /// invisible helper windows at layer 0.
    fn windows_from(
        &self,
        cg: Vec<CgWindow>,
        apps: &HashMap<i32, workspace::RunningApp>,
    ) -> Vec<Window> {
        let frontmost = apps.values().find(|a| a.active).map(|a| a.pid);
        let mut ax_states: HashMap<i32, HashMap<u32, (String, bool)>> = HashMap::new();
        let mut focused_done = false;
        let mut out = Vec::new();
        for w in cg.into_iter().filter(CgWindow::is_app_window) {
            // A window without a known app has no identity the policy can
            // match (deny list, approvals): leave it out rather than guess.
            let Some(app) = apps.get(&w.pid) else { continue };
            let needs_ax = !w.on_screen || w.title.is_empty();
            let state = if needs_ax {
                ax_states
                    .entry(w.pid)
                    .or_insert_with(|| ax::window_states(w.pid))
                    .get(&w.id)
                    .cloned()
            } else {
                None
            };
            if !w.on_screen && state.is_none() {
                continue;
            }
            let focused = !focused_done && w.on_screen && Some(w.pid) == frontmost;
            focused_done |= focused;
            let app_id = app.id();
            let (ax_title, minimized) = state.unwrap_or_default();
            out.push(Window {
                id: w.id.to_string(),
                app_id,
                pid: w.pid as u32,
                title: if w.title.is_empty() { ax_title } else { w.title },
                frame: w.frame,
                on_screen: w.on_screen,
                focused,
                minimized,
            });
        }
        out
    }

    /// A Chromium window covered by windows of its own background app,
    /// raised inside that app (the front app unchanged) until its page
    /// painted and shows to accessibility; the window order comes back when
    /// the guard drops ([`uncover`]).
    fn uncover_web(&self, t: &Target) -> Option<uncover::Uncovered> {
        if !actions::chromium(t) {
            return None;
        }
        let (_, window) = self.ax_window(t).ok()?;
        let raised = uncover::uncover(t, &window, uncover::Why::Covered)?;
        actions::show_web_content(t, &window);
        actions::wait_web_content(&window);
        Some(raised)
    }
}

impl Desktop for MacDesktop {
    fn info(&self) -> PlatformInfo {
        let version = sys::sysctl_string(c"kern.osproductversion").unwrap_or_default();
        let build = sys::sysctl_string(c"kern.osversion").unwrap_or_default();
        let detail = match (version.is_empty(), build.is_empty()) {
            (false, false) => format!("macOS {version} ({build})"),
            (false, true) => format!("macOS {version}"),
            _ => "macOS".into(),
        };
        PlatformInfo { os: "macos".into(), display_server: "quartz".into(), detail }
    }

    fn screen_locked(&self) -> bool {
        crate::locked::session_screen_locked()
    }

    fn raise_window(&self, window_id: &str) -> DResult<u32> {
        let t = self.target(window_id)?;
        let (_, win) = self.ax_window(&t)?;
        win.perform("AXRaise").map_err(|e| ax::ax_error(e, "raising the window"))?;
        u32::try_from(t.window.pid)
            .map_err(|_| DesktopError::TargetNotFound(format!("window {window_id}")))
    }

    fn permissions(&self) -> Permissions {
        Permissions {
            accessibility: grant(ax::trusted()),
            screen_capture: grant(
                self.host
                    .as_ref()
                    .and_then(|h| h.screen_capture_granted())
                    .unwrap_or_else(capture::screen_capture_granted),
            ),
            input: grant(post_event_granted()),
        }
    }

    fn list_apps(&self) -> DResult<Vec<App>> {
        let on_screen: HashSet<i32> = cgwindows::on_screen()
            .into_iter()
            .filter(CgWindow::is_app_window)
            .map(|w| w.pid)
            .collect();
        // Every window (hidden apps keep theirs off screen); an accessory
        // app (menu bar extra, agent) counts only with a window on screen.
        let mut apps: Vec<App> = self
            .apps_of(&cgwindows::all())
            .into_values()
            .filter(|a| a.is_regular() || (a.is_accessory() && on_screen.contains(&a.pid)))
            .map(|a| App {
                id: a.id(),
                name: a.name,
                pid: a.pid as u32,
                frontmost: a.active,
                hidden: a.hidden,
            })
            .collect();
        apps.sort_by(|a, b| b.frontmost.cmp(&a.frontmost).then_with(|| a.name.cmp(&b.name)));
        Ok(apps)
    }

    fn list_windows(&self) -> DResult<Vec<Window>> {
        let windows = cgwindows::all();
        let apps = self.apps_of(&windows);
        Ok(self.windows_from(windows, &apps))
    }

    /// The on-screen windows over `frame` from any process, at the levels
    /// of normal windows through menus (0..=101: sheets, panels, popovers, a
    /// Save panel served by another process), in one window server query.
    fn window_ids_over(&self, frame: &Rect) -> DResult<Vec<String>> {
        let mut ids: Vec<String> = cgwindows::on_screen()
            .into_iter()
            .filter(|w| {
                (0..=101).contains(&w.layer)
                    && w.frame.width >= 2.0
                    && w.alpha > 0.0
                    && w.frame.intersects(frame)
            })
            .map(|w| w.id.to_string())
            .collect();
        ids.sort();
        Ok(ids)
    }

    fn peek_back(&self, expect: &Expect) -> Option<bool> {
        let checks = self.checks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        checks.get(expect.token)?.holds()
    }

    fn read_back(&self, expect: &Expect) -> Option<bool> {
        let check = self
            .checks
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take(expect.token)?;
        check.holds()
    }

    /// One short AX round-trip to the window's app (its role).
    fn responsive(&self, window_id: &str) -> Option<bool> {
        let id = window_id.parse::<u32>().ok()?;
        let cg = cgwindows::by_id(id)?;
        let app = Ax::application(cg.pid)?;
        app.set_timeout(0.25);
        Some(app.string("AXRole").is_some())
    }

    /// The target window's app, watched for accessibility signals.
    fn watch(&self, window_id: &str) -> Option<Box<dyn Watch>> {
        let id = window_id.parse::<u32>().ok()?;
        let cg = cgwindows::by_id(id)?;
        Some(Box::new(watch::AxWatch::start(cg.pid, id)))
    }

    /// Every process's on-screen windows at the levels of normal windows
    /// through menus (not this process's own, such as the agent cursor), the
    /// pasteboard's change count and the front app.
    fn world(&self) -> Option<World> {
        let own = std::process::id() as i32;
        let mut windows: Vec<String> = cgwindows::on_screen()
            .into_iter()
            .filter(|w| {
                w.pid != own
                    && (0..=101).contains(&w.layer)
                    && w.frame.width >= 2.0
                    && w.alpha > 0.0
            })
            .map(|w| w.id.to_string())
            .collect();
        windows.sort();
        // The window server's front app, as everywhere else here; unread
        // pieces make the whole unknown.
        Some(World {
            windows,
            pasteboard: Some(workspace::pasteboard_change_count()?),
            front_pid: Some(active_pid()? as u32),
        })
    }

    fn draws_title_bars(&self) -> bool {
        true
    }

    /// One window from the window server and its app alone; the full list
    /// asks every app with a window (tens of ms).
    fn window(&self, id: &str) -> DResult<Option<Window>> {
        let Ok(number) = id.parse::<u32>() else { return Ok(None) };
        let Some(cg) = cgwindows::by_id(number) else { return Ok(None) };
        let Some(app) = workspace::app_for_pid(cg.pid) else { return Ok(None) };
        let (pid, active) = (cg.pid, app.active);
        let apps = HashMap::from([(pid, app)]);
        let Some(mut window) = self.windows_from(vec![cg], &apps).pop() else { return Ok(None) };
        // Focused: the front window of the frontmost app, as in the full list.
        if window.focused && active {
            window.focused = cgwindows::on_screen()
                .into_iter()
                .find(|w| w.pid == pid && w.is_app_window())
                .is_some_and(|w| w.id == number);
        }
        Ok(Some(window))
    }

    fn is_frontmost_app(&self, window: &Window) -> bool {
        workspace::app_for_pid(window.pid as i32).is_none_or(|a| a.active)
    }

    fn pointer(&self) -> Option<Point> {
        idle::pointer_location()
    }

    /// The window server's on-screen windows front to back at the pointer:
    /// the first of the target's app says over, the first normal window of
    /// another app says covered. Windows above normal ones (the menu bar,
    /// the Dock, this process's agent cursor, click-through overlays) are
    /// passed over: most let the pointer through or sit outside the frame.
    fn pointer_over(&self, window: &Window) -> bool {
        let Some(p) = self.pointer() else { return false };
        if !window.frame.contains(p) {
            return false;
        }
        cgwindows::on_screen()
            .into_iter()
            .filter(|w| w.alpha > 0.0 && w.frame.contains(p))
            .find(|w| w.pid == window.pid as i32 || w.is_app_window())
            .is_none_or(|w| w.pid == window.pid as i32)
    }

    /// The window server's on-screen windows front to back at the pointer:
    /// the first of the target's app says over, the first normal window of
    /// another app says covered. Windows above normal ones (the menu bar,
    /// the Dock, this process's agent cursor, click-through overlays) are
    /// passed over: most let the pointer through or sit outside the frame.
    fn pointer_over(&self, window: &Window) -> bool {
        let Some(p) = self.pointer() else { return false };
        if !window.frame.contains(p) {
            return false;
        }
        cgwindows::on_screen()
            .into_iter()
            .filter(|w| w.alpha > 0.0 && w.frame.contains(p))
            .find(|w| w.pid == window.pid as i32 || w.is_app_window())
            .is_none_or(|w| w.pid == window.pid as i32)
    }

    fn app_name(&self, window: &Window) -> Option<String> {
        workspace::app_for_pid(window.pid as i32).map(|a| a.name)
    }

    /// One window's own pixels (ScreenCaptureKit's window filter / PrintWindow), never a
    /// window drawn over it.
    fn window_capture_isolated(&self) -> bool {
        true
    }

    /// Through the worker's ScreenCaptureKit capture; the CoreGraphics fallback cannot.
    fn excludes_apps_from_display_capture(&self) -> bool {
        self.host.is_some()
    }

    fn capture_apps(&self) -> DResult<Vec<App>> {
        match &self.host {
            Some(host) => host.capture_apps(),
            None => Err(DesktopError::Unsupported("no capture host".into())),
        }
    }

    fn frame_encoder(
        &self,
        width: u32,
        height: u32,
        fps: u32,
    ) -> DResult<Box<dyn crate::record::FrameEncoder>> {
        match &self.host {
            Some(host) => host.frame_encoder(width, height, fps),
            None => Err(DesktopError::Unsupported("no capture host".into())),
        }
    }

    fn capture_display_excluding(
        &self,
        display: Option<&str>,
        exclude_pids: &[u32],
    ) -> DResult<RawFrame> {
        match &self.host {
            Some(host) => host.capture_display_excluding(display, exclude_pids),
            None => Err(DesktopError::Unsupported("no capture host".into())),
        }
    }

    fn capture(&self, target: &CaptureTarget) -> DResult<RawFrame> {
        if let Some(host) = &self.host {
            return host.capture(target);
        }
        match target {
            CaptureTarget::Window(id) => {
                let t = self.target(id)?;
                // Chromium paints no window its app's other windows cover:
                // raised inside its app for the capture (uncover).
                let _uncovered = self.uncover_web(&t);
                capture::window(t.window.id, &t.window.frame)
            }
            CaptureTarget::Display(id) => capture::display(id.as_deref()),
        }
    }

    fn ui_tree(&self, window_id: &str, options: TreeOptions) -> DResult<UiTree> {
        let t = self.target(window_id)?;
        // Chromium builds no page tree for a window its app's other windows
        // cover: raised inside its app for the read (uncover).
        let _uncovered = self.uncover_web(&t);
        let (_, window) = self.ax_window(&t)?;
        // A Chromium window shows its page only once asked.
        actions::show_web_content(&t, &window);
        let guard = self.guard();
        let blocked = |ctx: &roles::MenuItemContext| {
            guard
                .as_ref()
                .is_some_and(|g| roles::menu_item_blocked(&**g, ctx, &workspace::apps_named))
        };
        let extra = self.opened_menu_for(&t.id()).into_iter().collect();
        let names = workspace::NameSource::now();
        let denies = self.denies_any();
        let filter = ax::MenuFilter {
            blocked: &|_: &Ax, it: &ax::OpenedItem| self.opened_item_known(it, &names),
            needs_siblings: &|depth| self.opened_needs_siblings(depth),
            launch_list: &|titles| roles::launch_by_items(titles, denies, &|n| names.resolve(n)),
        };
        self.elements.tree(&t.id(), window, extra, options, &blocked, &filter)
    }

    fn set_menu_guard(&self, guard: Arc<dyn MenuGuard>) {
        let ids = guard.clone();
        workspace::set_blocked_ids_source(Box::new(move || ids.blocked_ids()));
        *self.menu_guard.write().unwrap_or_else(|e| e.into_inner()) = Some(guard);
        workspace::warm_app_names();
        workspace::warm_service_shortcuts();
    }

    fn click(&self, target: &PointerTarget, spec: &ClickSpec) -> DResult<ActionOutcome> {
        actions::click(self, target, spec)
    }

    fn type_text(
        &self,
        window_id: &str,
        element_id: Option<&str>,
        text: &str,
        delivery: Delivery,
    ) -> DResult<ActionOutcome> {
        actions::type_text(self, window_id, element_id, text, delivery)
    }

    fn press_keys(
        &self,
        window_id: &str,
        combo: &KeyCombo,
        delivery: Delivery,
    ) -> DResult<ActionOutcome> {
        actions::press_keys(self, window_id, combo, delivery)
    }

    fn scroll(&self, target: &PointerTarget, dx: f64, dy: f64) -> DResult<ActionOutcome> {
        actions::scroll(self, target, dx, dy)
    }

    fn move_pointer(&self, target: &PointerTarget, delivery: Delivery) -> DResult<ActionOutcome> {
        actions::move_pointer(self, target, delivery)
    }

    fn drag(
        &self,
        window_id: &str,
        from: Point,
        to: Point,
        button: Button,
        delivery: Delivery,
    ) -> DResult<ActionOutcome> {
        actions::drag(self, window_id, from, to, button, delivery)
    }

    fn set_value(&self, window_id: &str, element_id: &str, value: &str) -> DResult<ActionOutcome> {
        actions::set_value(self, window_id, element_id, value)
    }

    fn perform_action(
        &self,
        window_id: &str,
        element_id: &str,
        action: &str,
    ) -> DResult<ActionOutcome> {
        actions::perform_action(self, window_id, element_id, action)
    }

    fn launches_by_identity(&self) -> bool {
        true
    }

    fn launch_identities(&self, app_id: &str) -> DResult<Vec<String>> {
        let ids = workspace::launch_targets(app_id);
        if ids.is_empty() {
            return Err(DesktopError::TargetNotFound(format!(
                "no installed app has the bundle id or name {app_id:?}; list_apps shows the running ones"
            )));
        }
        Ok(ids)
    }

    /// Starts the app `app_id` names. The engine resolves a name first
    /// (launch_identities) and checks policy on the bundle id it got, then
    /// passes that one bundle id here, so it launches what policy saw; a
    /// name passed here is resolved the same way, and must name one app.
    fn launch_app(&self, app_id: &str) -> DResult<App> {
        refuse_if_locked("launching an app")?;
        let bundle_id = if workspace::bundle_installed(app_id) {
            app_id.to_string()
        } else {
            let ids = self.launch_identities(app_id)?;
            let [only] = ids.as_slice() else {
                return Err(DesktopError::Unsupported(format!(
                    "{app_id:?} names several apps ({}); launch one by its bundle id",
                    ids.join(", ")
                )));
            };
            only.clone()
        };
        let bundle_id = bundle_id.as_str();
        let a = workspace::launch(bundle_id)?;
        Ok(App {
            id: a.id(),
            name: a.name,
            pid: a.pid as u32,
            frontmost: a.active,
            hidden: a.hidden,
        })
    }

    // The person's focus is the active app (NSWorkspace): a non-activating
    // panel (Spotlight, Raycast) holding the keyboard does not change it,
    // and restoring "focus" to the panel's app would activate it.
    fn focus_snapshot(&self) -> Option<FocusSnapshot> {
        let pid = active_pid()?;
        let app_id =
            workspace::app_for_pid(pid).map(|a| a.id()).unwrap_or_else(|| format!("pid:{pid}"));
        let window_id = Ax::application(pid)
            .and_then(|a| a.element("AXFocusedWindow"))
            .and_then(|w| w.window_id())
            .map(|id| id.to_string());
        let top_pid =
            cgwindows::on_screen().into_iter().find(CgWindow::is_app_window).map(|w| w.pid as u32);
        Some(FocusSnapshot { pid: pid as u32, app_id, window_id, top_pid, pointer: self.pointer() })
    }

    /// The person's app frontmost again (its own AXFrontmost, which AppKit
    /// performs as an activation inside that app, else an activation
    /// request), then its key window main, key and above anything raised
    /// over it (AXRaise on the active app's own window activates nothing
    /// else). True when the requests were accepted; activation completes
    /// asynchronously, and the engine checks again after the settle wait.
    fn restore_focus(&self, prior: &FocusSnapshot) -> DResult<bool> {
        // No app is activated on a locked screen ([`crate::locked`]).
        refuse_if_locked("putting the person's app back in front")?;
        let pid = prior.pid as i32;
        let app = Ax::application(pid)
            .ok_or_else(|| DesktopError::TargetNotFound(format!("app {}", prior.app_id)))?;
        let yes =
            sys::Cf::boolean(true).ok_or_else(|| DesktopError::Failed("no boolean".into()))?;
        let mut accepted = true;
        if active_pid() != Some(pid) {
            accepted = app.set("AXFrontmost", &yes).is_ok() || workspace::activate(pid);
        }
        let window = match prior.window_id.as_deref().and_then(|w| w.parse::<u32>().ok()) {
            Some(id) => app.windows().into_iter().find(|w| w.window_id() == Some(id)),
            None => app.element("AXFocusedWindow"),
        };
        if let Some(window) = window {
            // caret-gate: not a field write (the person's own window, put
            // back as it was)
            let _ = window.set("AXMain", &yes);
            let _ = window.set("AXFocused", &yes); // caret-gate: restoring the person's window
            accepted &= window.perform("AXRaise").is_ok();
        }
        Ok(accepted)
    }

    fn picks_menu_items(&self) -> bool {
        true
    }

    fn set_menu_policy(&self, policy: crate::menus::MenuPolicy) {
        *self.menu_policy.lock().unwrap_or_else(|e| e.into_inner()) = policy;
    }

    fn request_permission(&self, which: &str) -> DResult<()> {
        if let Some(host) = &self.host {
            match host.request_permission(which) {
                Err(DesktopError::Unsupported(_)) => {}
                other => return other,
            }
        }
        self.request_direct(which)
    }

    fn system_alerts(&self) -> DResult<Vec<crate::alerts::RawAlert>> {
        Ok(alerts::list())
    }

    fn press_alert_button(&self, alert: &crate::alerts::RawAlert, title: &str) -> DResult<()> {
        alerts::press(alert, title)
    }

    fn displays(&self) -> DResult<Vec<crate::displays::Display>> {
        displays::list()
    }
}
