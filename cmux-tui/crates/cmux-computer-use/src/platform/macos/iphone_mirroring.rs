//! iPhone Mirroring on this Mac for iPhone Use's `mirroring` driver ([`crate::iphone_mirroring`]):
//! the app through NSRunningApplication, its window through the window server and accessibility,
//! its pixels through the worker's own capture (the Screen Sharing helper's ScreenCaptureKit, which
//! sees a hidden or covered window), its input as events posted to its process from a private
//! source (`input::mirroring_event`), and its Home / App Switcher / Spotlight commands as menu items
//! pressed through accessibility. Nothing activates the app or moves the person's pointer.

use std::sync::Arc;
use std::time::Duration;

use super::ax::{self, Ax};
use super::input::Route;
use super::{activation, cgwindows, input, workspace};
use crate::desktop::{CaptureTarget, Desktop, Grant, RawFrame};
use crate::iphone_mirroring::{
    AxWindow, BUNDLE_ID, Backend, Event, Failure, MAIN_WINDOW_IDENTIFIER, WindowEntry,
};

/// How long `open -g -j` may take to hand iPhone Mirroring to LaunchServices.
const LAUNCH_TIMEOUT: Duration = Duration::from_secs(10);
/// How deep the prompt and menu walks go.
const PROMPT_DEPTH: usize = 8;
const MENU_DEPTH: usize = 6;

/// The Mac's iPhone Mirroring, captured through `desktop` (the worker's desktop, whose host is the
/// helper's ScreenCaptureKit capture).
pub struct MacMirroring {
    desktop: Arc<dyn Desktop>,
}

impl MacMirroring {
    pub fn new(desktop: Arc<dyn Desktop>) -> Self {
        Self { desktop }
    }
}

/// The text and buttons of a prompt inside `element`.
fn walk_prompt(element: &Ax, depth: usize, found: &mut AxWindow) {
    if depth >= PROMPT_DEPTH {
        return;
    }
    match element.string("AXRole").as_deref() {
        Some("AXStaticText") => {
            if let Some(text) = element.string("AXValue").filter(|text| !text.is_empty()) {
                found.texts.push(text);
            }
        }
        Some("AXButton") => found.has_button = true,
        _ => {}
    }
    for child in element.elements("AXChildren") {
        walk_prompt(&child, depth.saturating_add(1), found);
    }
}

/// kAXMenuItemModifiers bits (0 to 15) as a float for the attribute's comparison.
fn modifiers_bits(modifiers: i64) -> u8 {
    u8::try_from(modifiers).unwrap_or(u8::MAX)
}

/// The menu item under `element` whose shortcut is `key` with `modifiers`.
fn find_menu_item(element: &Ax, key: &str, modifiers: i64, depth: usize) -> Option<Ax> {
    if depth >= MENU_DEPTH {
        return None;
    }
    if element.string("AXRole").as_deref() == Some("AXMenuItem")
        && element.string("AXMenuItemCmdChar").is_some_and(|c| c.eq_ignore_ascii_case(key))
        && (element.number("AXMenuItemCmdModifiers").unwrap_or(0.0)
            - f64::from(modifiers_bits(modifiers)))
        .abs()
            < 0.5
    {
        return Some(element.clone());
    }
    element
        .elements("AXChildren")
        .iter()
        .find_map(|child| find_menu_item(child, key, modifiers, depth.saturating_add(1)))
}

impl Backend for MacMirroring {
    fn running_pid(&self) -> Option<i32> {
        workspace::running(BUNDLE_ID).map(|app| app.pid)
    }

    fn windows(&self) -> Vec<WindowEntry> {
        cgwindows::all()
            .into_iter()
            .map(|w| WindowEntry {
                id: w.id,
                pid: w.pid,
                layer: w.layer,
                frame: w.frame,
                on_screen: w.on_screen,
            })
            .collect()
    }

    fn ax_main_window(&self, pid: i32) -> Option<AxWindow> {
        if !ax::trusted() {
            return None;
        }
        let app = Ax::application(pid)?;
        app.set_timeout(1.0);
        let windows = app.windows();
        let main = windows
            .iter()
            .find(|w| w.string("AXIdentifier").as_deref() == Some(MAIN_WINDOW_IDENTIFIER))
            .or_else(|| windows.first())?;
        let mut found = AxWindow { frame: main.frame().unwrap_or_default(), ..AxWindow::default() };
        walk_prompt(main, 0, &mut found);
        Some(found)
    }

    fn screen_capture_granted(&self) -> bool {
        self.desktop.permissions().screen_capture == Grant::Granted
    }

    fn accessibility_granted(&self) -> bool {
        ax::trusted()
    }

    fn capture(&self, window: u32) -> Result<RawFrame, String> {
        self.desktop.capture(&CaptureTarget::Window(window.to_string())).map_err(|e| e.to_string())
    }

    fn post(&self, pid: i32, window: u32, event: &Event) -> Result<(), Failure> {
        activation::post_unprimed(Route::Pid { pid, window }, |posting| {
            input::mirroring_event(posting, event)
        })
        // post_unprimed already waited out the other input's scope, up to its bound.
        .ok_or_else(|| Failure::Failed("iPhone Mirroring stayed busy with other input".into()))?
        .map_err(|e| Failure::Failed(e.to_string()))
    }

    fn press_menu(&self, pid: i32, key: &str, modifiers: i64) -> Result<(), Failure> {
        let app = Ax::application(pid)
            .ok_or_else(|| Failure::Failed("iPhone Mirroring is gone".into()))?;
        app.set_timeout(2.0);
        let bar = app
            .element("AXMenuBar")
            .ok_or_else(|| Failure::Failed("iPhone Mirroring has no menu bar".into()))?;
        let item = find_menu_item(&bar, key, modifiers, 0).ok_or_else(|| {
            Failure::Failed("iPhone Mirroring has no menu item for that shortcut".into())
        })?;
        if item.bool("AXEnabled") == Some(false) {
            return Err(Failure::Failed(
                "that iPhone Mirroring command is unavailable now (is the phone connected?)".into(),
            ));
        }
        item.perform("AXPress")
            .map_err(|code| Failure::Failed(format!("pressing the menu item failed ({code})")))
    }

    fn launch(&self) -> Result<(), String> {
        match workspace::run_bounded_within(
            "/usr/bin/open",
            &["-g", "-j", "-b", BUNDLE_ID],
            LAUNCH_TIMEOUT,
        ) {
            Some((_, true)) => Ok(()),
            Some((_, false)) => Err(format!("open -b {BUNDLE_ID} failed")),
            None => Err(format!("open -b {BUNDLE_ID} did not finish")),
        }
    }
}
