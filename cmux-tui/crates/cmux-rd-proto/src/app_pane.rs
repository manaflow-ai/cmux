//! The app pane's rules (Leo, 2026-12-14: "im just saying we could try embedding apps"): which windows
//! a Mac offers to show alone in a pane, and which one an `app-pane open --app NAME | --window ID`
//! names. Pure: the host (`cmux-rd-host` `mac/window.rs`), the app (`cmux-rd-ffi` `appPane.*`) and the
//! CLI (`cmux app-pane list`) read the window server themselves and ask here.

use std::fmt;

/// Bundle identifiers of cmux's own apps; their windows are not offered, except a DEV build's.
pub const OWN_BUNDLE_PREFIX: &str = "com.cmuxterm.";
/// A cmux NEXT DEV build's bundle identifier (`com.cmuxterm.app.next.dev`, or it with a tag after a dot):
/// its windows are offered, so a DEV build runs in an app pane of the app that is being worked on (Leo,
/// 2026-12-15: "kinda cmuxception for dev iterations"). It is another process, so no pane shows itself.
pub const DEV_BUNDLE: &str = "com.cmuxterm.app.next.dev";

/// Whether `bundle` is a cmux DEV build's.
pub fn is_dev_build(bundle: &str) -> bool {
    bundle == DEV_BUNDLE
        || bundle.strip_prefix(DEV_BUNDLE).is_some_and(|rest| rest.starts_with('.'))
}

/// Whether a window may be offered: on screen, the normal layer (0, not the menu bar, Dock or
/// overlays), titled, and not one of `own_pids`' (the process asking and the app that ran it) or of
/// a cmux app's other than a DEV build's ([`is_dev_build`]).
pub fn offered(
    on_screen: bool,
    layer: i64,
    title: Option<&str>,
    pid: i32,
    bundle: Option<&str>,
    own_pids: &[i32],
) -> bool {
    on_screen
        && layer == 0
        && title.is_some_and(|t| !t.trim().is_empty())
        && !own_pids.contains(&pid)
        && !bundle.is_some_and(|b| b.starts_with(OWN_BUNDLE_PREFIX) && !is_dev_build(b))
}

/// One window a Mac offers, front to back as the window server lists them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct OfferedWindow {
    /// Its CGWindowID.
    pub id: u32,
    /// The owning app's name ("TextEdit"), when known.
    pub app: Option<String>,
    /// The owning app's bundle identifier ("com.apple.TextEdit"), when known.
    pub bundle: Option<String>,
    pub title: String,
    pub width: u32,
    pub height: u32,
}

/// What `app-pane open` names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Query<'a> {
    /// A CGWindowID, exactly.
    Window(u32),
    /// An app by name or bundle identifier, else a window by title.
    App(&'a str),
}

/// Why a query names no window.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ResolveError {
    /// The Mac offers no window at all (nothing open, or no Screen Recording grant to read titles).
    NoWindows,
    /// No offered window has this id.
    NoSuchWindow(u32),
    /// No offered window's app or title matches this text.
    NoMatch(String),
}

impl ResolveError {
    /// The string key the app localizes (`appPane.error.*`).
    pub fn key(&self) -> &'static str {
        match self {
            Self::NoWindows => "appPane.error.noWindows",
            Self::NoSuchWindow(_) => "appPane.error.noSuchWindow",
            Self::NoMatch(_) => "appPane.error.noMatch",
        }
    }

    /// The value the key's text names (the id or the text), empty for `NoWindows`.
    pub fn value(&self) -> String {
        match self {
            Self::NoWindows => String::new(),
            Self::NoSuchWindow(id) => id.to_string(),
            Self::NoMatch(text) => text.clone(),
        }
    }
}

impl fmt::Display for ResolveError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NoWindows => write!(
                f,
                "no app window on this Mac can be shown (none is open, or cmux has no Screen Recording permission)"
            ),
            Self::NoSuchWindow(id) => {
                write!(f, "no window {id} is offered; `cmux app-pane list` lists them")
            }
            Self::NoMatch(text) => {
                write!(f, "no open window matches \"{text}\"; `cmux app-pane list` lists them")
            }
        }
    }
}

/// `text` for matching: lowercase, `-` and `_` as spaces, runs of spaces as one, trimmed.
pub fn fold(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut need_space = false;
    if text.is_ascii() {
        for byte in text.bytes() {
            if byte == b'-' || byte == b'_' || byte.is_ascii_whitespace() {
                need_space = !out.is_empty();
            } else {
                if need_space {
                    out.push(' ');
                    need_space = false;
                }
                out.push(char::from(byte.to_ascii_lowercase()));
            }
        }
        return out;
    }
    let lowered = text.to_lowercase();
    for ch in lowered.chars() {
        if ch == '-' || ch == '_' || ch.is_whitespace() {
            need_space = !out.is_empty();
        } else {
            if need_space {
                out.push(' ');
                need_space = false;
            }
            out.push(ch);
        }
    }
    out
}

/// The window `query` names among `windows` (front to back). An app query takes, in order, the
/// frontmost window whose app name or bundle identifier is the text, whose bundle identifier's last
/// part is ("textedit" for com.apple.TextEdit), whose title is, then whose app name or title holds it.
pub fn resolve<'w>(
    windows: &'w [OfferedWindow],
    query: Query<'_>,
) -> Result<&'w OfferedWindow, ResolveError> {
    if windows.is_empty() {
        return Err(ResolveError::NoWindows);
    }
    match query {
        Query::Window(id) => {
            windows.iter().find(|w| w.id == id).ok_or(ResolveError::NoSuchWindow(id))
        }
        Query::App(text) => {
            let q = fold(text);
            if q.is_empty() {
                return Err(ResolveError::NoMatch(text.to_string()));
            }
            let mut tier_tail: Option<&'w OfferedWindow> = None;
            let mut tier_title: Option<&'w OfferedWindow> = None;
            let mut tier_holds: Option<&'w OfferedWindow> = None;
            for w in windows {
                let app = w.app.as_deref().map(fold);
                if app.as_deref() == Some(q.as_str()) {
                    return Ok(w);
                }
                if let Some(b) = w.bundle.as_deref() {
                    if fold(b) == q {
                        return Ok(w);
                    }
                    if tier_tail.is_none()
                        && b.rsplit('.').next().is_some_and(|tail| fold(tail) == q)
                    {
                        tier_tail = Some(w);
                    }
                }
                if tier_title.is_none() || tier_holds.is_none() {
                    let title_folded = fold(&w.title);
                    if tier_title.is_none() && title_folded == q {
                        tier_title = Some(w);
                    }
                    if tier_holds.is_none()
                        && (app.as_deref().is_some_and(|a| a.contains(q.as_str()))
                            || title_folded.contains(q.as_str()))
                    {
                        tier_holds = Some(w);
                    }
                }
            }
            tier_tail
                .or(tier_title)
                .or(tier_holds)
                .ok_or_else(|| ResolveError::NoMatch(text.to_string()))
        }
    }
}

#[cfg(test)]
#[path = "app_pane_tests.rs"]
mod tests;
