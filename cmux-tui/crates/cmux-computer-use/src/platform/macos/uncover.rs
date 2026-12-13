//! A window hidden under other windows of its own app, read or typed into
//! in the background.
//!
//! Chromium (Edge, Chrome, apps that embed it) neither paints a window that
//! other windows cover nor builds its page's accessibility tree, so a covered
//! tab read back as an empty tree and a blank screenshot. And keys posted to
//! an app in the background go to its key window, so a window under another
//! one of the same app was refused keys. Raising the window inside its own
//! app (AXRaise on that window, the app not activated) fixes both: the front
//! app stays the person's (checked on macOS 26.6 with Edge in the
//! background: the page painted and its tree filled within about 1.5 s,
//! the frontmost app unchanged). The app's windows that were in front of it
//! are raised back, back to front, when the guard drops, so the app's window
//! order (and its main window) is what it was.
//!
//! Not covered: a window hidden by another app's window (raising it inside
//! its app does not put it over the other app's), and the app the person is
//! using (its windows are what they look at, so they are not reordered).
//!
//! Two agents in one app: each raise and each raise back reorders the app's
//! windows, so two agents reading their own overlapping windows of one app
//! swapped them on screen on every call (Edge flickered under two agents,
//! 2026-12-04). So a window is never raised over, or put back under, a window
//! another agent session holds ([`crate::leases`]), and one app's raises run
//! one at a time ([`PidSlot`]): a second agent's raise never lands between
//! the first one's raise and its raise back. Every raise here goes through
//! [`background_raise_allowed`], which refuses the person's front app and
//! logs the refusal.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Condvar, Mutex, OnceLock, PoisonError};
use std::thread::ThreadId;
use std::time::{Duration, Instant};

use super::Target;
use super::ax::Ax;
use super::cgwindows::{self, CgWindow};
use super::sys::Cf;

/// How long the target stays raised after keys were posted to it, so the
/// app takes them before its key window changes back.
const KEY_LINGER: Duration = Duration::from_millis(250);

/// Why a window is raised inside its app.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Why {
    /// To be painted and read: only when a window of its app covers it.
    Covered,
    /// To take keys posted in the background: only when it is not the
    /// app's key window.
    Keys,
    /// As [`Why::Keys`], for the new-window chord: let through when the key
    /// window is another agent's (the chord opens a window and changes no
    /// page).
    NewWindow,
}

/// The app windows of `target`'s process in front of it in `stack` (the
/// window server's on-screen list, front to back), front to back, and
/// whether any of them overlaps it. None when `target` is not in `stack`.
pub(super) fn in_front(stack: &[CgWindow], target: u32) -> Option<(Vec<u32>, bool)> {
    let pos = stack.iter().position(|w| w.id == target)?;
    let t = &stack[pos];
    let front: Vec<&CgWindow> =
        stack[..pos].iter().filter(|w| w.pid == t.pid && w.is_app_window()).collect();
    let covered = front.iter().any(|w| w.frame.intersects(&t.frame));
    Some((front.iter().map(|w| w.id).collect(), covered))
}

/// The order the windows that were in front (front to back) are raised in
/// to put them back: back to front, so the front one ends in front.
pub(super) fn restore_order(front: &[u32]) -> Vec<u32> {
    front.iter().rev().copied().collect()
}

/// A window raised inside its app; dropping it puts the app's window order
/// back.
pub(super) struct Uncovered {
    restore: Vec<Ax>,
    main: Option<Ax>,
    linger: Duration,
    pid: i32,
    /// Held until the raise back is done (dropped after [`Drop::drop`]).
    _slot: PidSlot,
}

impl Drop for Uncovered {
    fn drop(&mut self) {
        if !self.linger.is_zero() {
            std::thread::sleep(self.linger);
        }
        // The person switched to the app meanwhile: its windows are theirs
        // now, so they are not reordered.
        if !background_raise_allowed(self.pid, "raising the app's windows back") {
            return;
        }
        for w in &self.restore {
            let _ = w.perform("AXRaise");
        }
        if let (Some(main), Some(yes)) = (&self.main, Cf::boolean(true))
            && main.try_bool("AXMain").ok().flatten() != Some(true)
        {
            let _ = main.set("AXMain", &yes);
        }
    }
}

/// Raises `win` (of `t`) inside its app, the app not activated, when `why`
/// needs it; None when it does not, or when it cannot be done without
/// moving what the person looks at (the target's app is the active one,
/// or which app is active is unknown) or a window another agent holds.
pub(super) fn uncover(t: &Target, win: &Ax, why: Why) -> Option<Uncovered> {
    let pid = t.window.pid;
    if !background_raise_allowed(pid, "raising a window inside its app") {
        return None;
    }
    let slot = PidSlot::take(pid, SLOT_WAIT)?;
    let (front, covered) = in_front(&cgwindows::on_screen(), t.window.id)?;
    let app = Ax::application(pid)?;
    let focused = app.try_element("AXFocusedWindow").ok().flatten();
    match why {
        Why::Covered if !covered => return None,
        Why::Keys | Why::NewWindow if focused.as_ref().is_some_and(|f| f.same(win)) => {
            return None;
        }
        _ => {}
    }
    // Windows that would be reordered: the ones in front of the target, and
    // for keys the key window that loses the keys for a moment.
    let mut touched: Vec<u32> = front.clone();
    if why != Why::Covered
        && let Some(id) = focused.as_ref().and_then(Ax::window_id)
    {
        touched.push(id);
    }
    // The new-window chord takes the keys for 250 ms and changes no page,
    // so it is let through; anything else leaves another agent's windows be.
    if why != Why::NewWindow
        && let Some((id, label)) = touched
            .iter()
            .find_map(|id| crate::leases::held_by_other(&id.to_string()).map(|l| (*id, l)))
    {
        record_skip(t.window.id, id, &label);
        return None;
    }
    let windows = app.windows();
    let restore: Vec<Ax> = restore_order(&front)
        .into_iter()
        .filter_map(|id| windows.iter().find(|w| w.window_id() == Some(id)).cloned())
        .collect();
    let main = app.try_element("AXMainWindow").ok().flatten().filter(|m| !m.same(win));
    win.perform("AXRaise").ok()?;
    let linger = if why == Why::Covered { Duration::ZERO } else { KEY_LINGER };
    Some(Uncovered { restore, main, linger, pid, _slot: slot })
}

/// Raises this module skipped because another agent holds a window they
/// would reorder, and raises refused because the app is the person's.
static SKIPPED: AtomicU64 = AtomicU64::new(0);
static REFUSED: AtomicU64 = AtomicU64::new(0);

/// (skipped for another agent's window, refused as the person's app).
#[allow(dead_code)] // read by tests and the live check
pub(super) fn counts() -> (u64, u64) {
    (SKIPPED.load(Ordering::Relaxed), REFUSED.load(Ordering::Relaxed))
}

fn record_skip(target: u32, other: u32, label: &str) {
    SKIPPED.fetch_add(1, Ordering::Relaxed);
    eprintln!(
        "cmux computer use: window {target} not raised inside its app: window {other} is another agent's ({label})"
    );
}

/// The one gate for a background raise inside an app: never the app the
/// person is using (the active app or the one with the keyboard; either
/// unreadable counts as theirs). A refusal is counted and logged.
pub(super) fn background_raise_allowed(pid: i32, what: &str) -> bool {
    let persons = super::active_pid().is_none_or(|p| p == pid)
        || super::frontmost_pid().is_none_or(|p| p == pid);
    if persons {
        REFUSED.fetch_add(1, Ordering::Relaxed);
        eprintln!(
            "cmux computer use: refused {what} for pid {pid}: it is the person's front app (or the front app is unreadable)"
        );
    }
    !persons
}

/// How long a raise waits for another raise in the same app to end (a
/// key raise lingers 250 ms; a covered Chromium page paints in about 1.5 s).
const SLOT_WAIT: Duration = Duration::from_millis(3000);

/// One app's raise slot: held from a raise to its raise back. Reentrant on
/// its thread (a read inside a key raise of the same app).
pub(super) struct PidSlot {
    pid: i32,
}

type Slots = (Mutex<HashMap<i32, (ThreadId, usize)>>, Condvar);

fn slots() -> &'static Slots {
    static S: OnceLock<Slots> = OnceLock::new();
    S.get_or_init(|| (Mutex::new(HashMap::new()), Condvar::new()))
}

impl PidSlot {
    /// Takes `pid`'s slot, waiting at most `wait`; None when another
    /// thread kept it (then nothing is raised).
    pub(super) fn take(pid: i32, wait: Duration) -> Option<PidSlot> {
        let (lock, cv) = slots();
        let me = std::thread::current().id();
        let deadline = Instant::now() + wait;
        let mut map = lock.lock().unwrap_or_else(PoisonError::into_inner);
        loop {
            match map.get_mut(&pid) {
                None => {
                    map.insert(pid, (me, 1));
                    return Some(PidSlot { pid });
                }
                Some((owner, n)) if *owner == me => {
                    *n += 1;
                    return Some(PidSlot { pid });
                }
                Some(_) => {
                    let left = deadline.saturating_duration_since(Instant::now());
                    if left.is_zero() {
                        return None;
                    }
                    map = cv.wait_timeout(map, left).unwrap_or_else(PoisonError::into_inner).0;
                }
            }
        }
    }
}

impl Drop for PidSlot {
    fn drop(&mut self) {
        let (lock, cv) = slots();
        let mut map = lock.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((_, n)) = map.get_mut(&self.pid) {
            *n -= 1;
            if *n == 0 {
                map.remove(&self.pid);
            }
        }
        drop(map);
        cv.notify_all();
    }
}

#[cfg(test)]
#[path = "uncover_tests.rs"]
mod tests;
#[cfg(test)]
mod inline_tests {
    use super::*;
    use crate::desktop::Rect;

    fn w(id: u32, pid: i32, x: f64) -> CgWindow {
        CgWindow {
            id,
            pid,
            layer: 0,
            frame: Rect { x, y: 0.0, width: 100.0, height: 100.0 },
            title: String::new(),
            on_screen: true,
            alpha: 1.0,
        }
    }

    #[test]
    fn same_app_window_on_top_covers() {
        let stack = [w(1, 7, 0.0), w(2, 9, 0.0), w(3, 7, 0.0)];
        assert_eq!(in_front(&stack, 3), Some((vec![1], true)));
    }

    #[test]
    fn other_app_window_alone_does_not_count() {
        let stack = [w(2, 9, 0.0), w(3, 7, 0.0)];
        assert_eq!(in_front(&stack, 3), Some((vec![], false)));
    }

    #[test]
    fn side_by_side_is_in_front_not_covering() {
        let stack = [w(1, 7, 500.0), w(3, 7, 0.0)];
        assert_eq!(in_front(&stack, 3), Some((vec![1], false)));
    }

    #[test]
    fn helper_windows_are_skipped() {
        let mut tiny = w(1, 7, 0.0);
        tiny.frame.width = 1.0;
        let mut menu = w(2, 7, 0.0);
        menu.layer = 101;
        let stack = [tiny, menu, w(3, 7, 0.0)];
        assert_eq!(in_front(&stack, 3), Some((vec![], false)));
    }

    #[test]
    fn missing_target_is_none() {
        assert_eq!(in_front(&[w(1, 7, 0.0)], 3), None);
    }

    #[test]
    fn one_raise_per_app_at_a_time_and_reentrant_on_its_thread() {
        let pid = -4242;
        let first = PidSlot::take(pid, Duration::ZERO).expect("free");
        let again = PidSlot::take(pid, Duration::ZERO).expect("same thread");
        let other =
            std::thread::spawn(move || PidSlot::take(pid, Duration::from_millis(50)).is_some());
        assert!(!other.join().unwrap(), "another thread waits, then gives up");
        drop(again);
        drop(first);
        let other = std::thread::spawn(move || PidSlot::take(pid, Duration::ZERO).is_some());
        assert!(other.join().unwrap(), "free again once both drop");
    }

    /// The detector for this class: a window raised or an app brought
    /// forward anywhere else in the macOS desktop bypasses the person's-app
    /// gate and the agents' leases. Each place that raises on purpose is
    /// listed with its count; a new one fails here until it goes through
    /// [`background_raise_allowed`] (background) or is a foreground path.
    #[test]
    fn every_raise_is_a_known_one() {
        let raise = concat!("\"AX", "Raise\"");
        let front = concat!("\"AX", "Frontmost\"");
        // file -> (AXRaise, AXFrontmost) uses.
        let known: &[(&str, usize, usize)] = &[
            // Foreground delivery (the person allowed it), named so.
            ("actions.rs", 1, 1),
            // raise_window (the person's own view) and handing focus back.
            ("mod.rs", 2, 1),
            // The gated background raise and its raise back.
            ("uncover.rs", 2, 0),
            // An action name matched, not performed.
            ("roles.rs", 1, 0),
        ];
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src/platform/macos");
        for entry in std::fs::read_dir(&dir).expect("macos sources") {
            let path = entry.unwrap().path();
            if path.extension().and_then(|e| e.to_str()) != Some("rs") {
                continue;
            }
            let name = path.file_name().unwrap().to_str().unwrap().to_string();
            // Test files name the actions they fake; they raise nothing.
            if name.ends_with("tests.rs") {
                continue;
            }
            let src = std::fs::read_to_string(&path).unwrap();
            let got = (src.matches(raise).count(), src.matches(front).count());
            let want = known.iter().find(|(n, ..)| *n == name).map_or((0, 0), |(_, r, f)| (*r, *f));
            assert_eq!(
                got, want,
                "{name}: (AXRaise, AXFrontmost) uses changed; route a background raise through background_raise_allowed"
            );
        }
    }

    #[test]
    fn restore_raises_back_to_front() {
        assert_eq!(restore_order(&[1, 4, 5]), vec![5, 4, 1]);
    }
}
