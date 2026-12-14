//! Top-level windows from the window server (`CGWindowListCopyWindowInfo`).

use super::sys::*;
use crate::desktop::Rect;

const LIST_ON_SCREEN_ONLY: u32 = 1 << 0;
const LIST_INCLUDING_WINDOW: u32 = 1 << 3;
const LIST_EXCLUDE_DESKTOP: u32 = 1 << 4;

/// One window server entry.
#[derive(Clone, Debug)]
pub struct CgWindow {
    pub id: u32,
    pub pid: i32,
    pub layer: i64,
    pub frame: Rect,
    pub title: String,
    pub on_screen: bool,
    pub alpha: f64,
}

impl CgWindow {
    /// A normal app window an agent can use: layer 0, visible size, not
    /// fully transparent.
    pub fn is_app_window(&self) -> bool {
        self.layer == 0 && self.frame.width >= 2.0 && self.frame.height >= 2.0 && self.alpha > 0.0
    }
}

fn window_id(d: &Cf) -> Option<u32> {
    Some(d.get("kCGWindowNumber")?.as_i64()? as u32)
}

fn parse(d: &Cf) -> Option<CgWindow> {
    parse_with_id(d, window_id(d)?)
}

fn parse_with_id(d: &Cf, id: u32) -> Option<CgWindow> {
    let num = |k: &str| d.get(k).and_then(|v| v.as_f64());
    let pid = d.get("kCGWindowOwnerPID")?.as_i64()? as i32;
    let bounds = d.get("kCGWindowBounds")?;
    let b = |k: &str| bounds.get(k).and_then(|v| v.as_f64()).unwrap_or(0.0);
    Some(CgWindow {
        id,
        pid,
        layer: d.get("kCGWindowLayer").and_then(|v| v.as_i64()).unwrap_or(0),
        frame: Rect { x: b("X"), y: b("Y"), width: b("Width"), height: b("Height") },
        title: d.get("kCGWindowName").and_then(|v| v.as_string()).unwrap_or_default(),
        on_screen: num("kCGWindowIsOnscreen").is_some_and(|v| v != 0.0),
        alpha: num("kCGWindowAlpha").unwrap_or(1.0),
    })
}

fn query(option: u32, relative_to: u32) -> Option<Cf> {
    // SAFETY: returns a +1 CFArray of CFDictionaries (or null).
    Cf::created(unsafe { CGWindowListCopyWindowInfo(option, relative_to) })
}

fn list(option: u32, relative_to: u32) -> Vec<CgWindow> {
    let Some(array) = query(option, relative_to) else {
        return Vec::new();
    };
    array.items().iter().filter_map(parse).collect()
}

/// Decode only matching entries. In particular, a full-list fallback need
/// not allocate titles or decode bounds for unrelated windows.
fn find_window(array: &Cf, id: u32) -> Option<CgWindow> {
    array.items().iter().find_map(|d| {
        let candidate = window_id(d)?;
        if candidate != id {
            return None;
        }
        parse_with_id(d, candidate)
    })
}

/// On-screen windows, front to back.
pub fn on_screen() -> Vec<CgWindow> {
    list(LIST_ON_SCREEN_ONLY | LIST_EXCLUDE_DESKTOP, 0)
}

/// Every window the window server knows (on-screen first, front to back,
/// then the rest).
pub fn all() -> Vec<CgWindow> {
    // kCGWindowListOptionAll is 0: no on-screen filter.
    list(LIST_EXCLUDE_DESKTOP, 0)
}

/// One window by id. The window server answers a one-window query only for
/// a window on screen now; a window on another Space, behind a full-screen
/// app or of a hidden app comes back empty there, so it is found in the full
/// list instead (the list `list_windows` reads).
pub fn by_id(id: u32) -> Option<CgWindow> {
    query(LIST_INCLUDING_WINDOW, id)
        .and_then(|array| find_window(&array, id))
        .or_else(|| query(LIST_EXCLUDE_DESKTOP, 0).and_then(|array| find_window(&array, id)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selective_lookup_matches_full_decode() {
        // Native CoreFoundation dictionaries, without requiring a logged-in
        // display, window-server timing, or screen recording permission.
        let fixture = Cf::property_list(
            br#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><array>
    <string>malformed entry</string>
    <dict>
        <key>kCGWindowNumber</key><integer>1</integer>
        <key>kCGWindowOwnerPID</key><integer>10</integer>
        <key>kCGWindowBounds</key><dict/>
        <key>kCGWindowName</key><string>unrelated</string>
    </dict>
    <dict><key>kCGWindowNumber</key><integer>2</integer></dict>
    <dict>
        <key>kCGWindowNumber</key><integer>2</integer>
        <key>kCGWindowOwnerPID</key><integer>20</integer>
        <key>kCGWindowLayer</key><integer>0</integer>
        <key>kCGWindowBounds</key><dict>
            <key>X</key><integer>-1280</integer>
            <key>Y</key><integer>25</integer>
            <key>Width</key><integer>800</integer>
            <key>Height</key><integer>600</integer>
        </dict>
        <key>kCGWindowName</key><string>matching window</string>
        <key>kCGWindowIsOnscreen</key><false/>
        <key>kCGWindowAlpha</key><real>0.75</real>
    </dict>
    <dict>
        <key>kCGWindowNumber</key><integer>2</integer>
        <key>kCGWindowOwnerPID</key><integer>30</integer>
        <key>kCGWindowBounds</key><dict/>
    </dict>
    <dict><key>kCGWindowNumber</key><integer>3</integer></dict>
</array></plist>"#,
        )
        .expect("valid window-list fixture");

        for id in [0, 1, 2, 3, 99] {
            let expected = fixture.items().iter().filter_map(parse).find(|w| w.id == id);
            let actual = find_window(&fixture, id);
            match (expected, actual) {
                (None, None) => {}
                (Some(expected), Some(actual)) => {
                    assert_eq!(actual.id, expected.id);
                    assert_eq!(actual.pid, expected.pid);
                    assert_eq!(actual.layer, expected.layer);
                    assert_eq!(actual.frame, expected.frame);
                    assert_eq!(actual.title, expected.title);
                    assert_eq!(actual.on_screen, expected.on_screen);
                    assert_eq!(actual.alpha, expected.alpha);
                }
                _ => panic!("different lookup result for {id}"),
            }
        }
        let target = find_window(&fixture, 2).unwrap();
        assert_eq!(target.pid, 20);
        assert_eq!(target.frame.x, -1280.0);
        assert_eq!(target.title, "matching window");
        assert!(!target.on_screen);
    }

    /// Compare both decoders over the same native CFArray, excluding the
    /// WindowServer request and fixture creation. No timing threshold in CI.
    #[test]
    #[ignore = "manual macOS decoder benchmark"]
    fn window_id_decode_benchmark() {
        use std::hint::black_box;
        use std::time::Instant;

        const ITERATIONS: u32 = 100;
        for count in [32u32, 128, 512] {
            let mut plist = String::from(
                r#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><array>"#,
            );
            for id in 1..=count {
                plist.push_str(&format!(
                    r#"<dict>
<key>kCGWindowNumber</key><integer>{id}</integer>
<key>kCGWindowOwnerPID</key><integer>100</integer>
<key>kCGWindowLayer</key><integer>0</integer>
<key>kCGWindowBounds</key><dict>
<key>X</key><integer>0</integer><key>Y</key><integer>0</integer>
<key>Width</key><integer>800</integer><key>Height</key><integer>600</integer>
</dict>
<key>kCGWindowName</key><string>Fixture {id}</string>
<key>kCGWindowIsOnscreen</key><true/>
<key>kCGWindowAlpha</key><real>1.0</real>
</dict>"#,
                ));
            }
            plist.push_str("</array></plist>");
            let fixture = Cf::property_list(plist.as_bytes()).expect("valid benchmark fixture");
            for id in [1, count / 2, count, count + 1] {
                let start = Instant::now();
                for _ in 0..ITERATIONS {
                    let windows: Vec<_> = fixture.items().iter().filter_map(parse).collect();
                    let _ = black_box(windows.into_iter().find(|w| w.id == black_box(id)));
                }
                let full = start.elapsed() / ITERATIONS;
                let start = Instant::now();
                for _ in 0..ITERATIONS {
                    let _ = black_box(find_window(black_box(&fixture), black_box(id)));
                }
                let selective = start.elapsed() / ITERATIONS;
                println!("windows={count} target={id} full={full:?} selective={selective:?}");
            }
        }
    }
}
