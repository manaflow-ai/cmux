//! A navigation answers once its page has loaded. `browser.page.navigate` (and
//! `browser right navigate`, which may open a new tab at the URL) returned as
//! soon as the load started, so a read right after it ran on the old or the
//! empty page: `browser right text h1` straight after `navigate` answered
//! "Element not found: h1" (2026-12-15). The CLI now waits for the page's
//! `complete` load state, bounded by [`LOAD_WAIT`], and says in the answer
//! (`loaded`) whether it got there; a page still loading is reported, never
//! an error, since the navigation itself ran.

use std::os::unix::net::UnixStream;
use std::time::Duration;

use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode};

/// How long a navigation waits for its page to load.
// timeout: a page that never finishes loading must not hang the command; past it the
// answer says `loaded: false` and names `cmux browser <tab> wait` to wait longer.
const LOAD_WAIT: Duration = Duration::from_secs(15);
/// The CLI's own bound on that wait: the app's plus a margin.
// timeout: the socket read bound, so the app's own 15 s answer always arrives first.
const LOAD_WAIT_MARGIN: Duration = Duration::from_secs(5);

/// Whether `method` loads a URL in the tab it names, so its answer waits for
/// the load. A new tab with a URL opened through `browser right` waits too
/// (`right.rs`), on the tab the app opened.
pub(super) fn navigates(method: &str) -> bool {
    method == "browser.page.navigate"
}

/// Waits for `tab`'s page to load and records the outcome in `value` (`loaded`).
/// A result without a tab is left as it is. The wait names no agent: the app
/// leases no tab for a read (`browser.page.wait` is lease-free).
pub(super) fn settle(
    global: &GlobalArgs,
    stream: &mut UnixStream,
    tab: Option<&str>,
    value: &mut Value,
) {
    let Some(tab) = tab.filter(|tab| !tab.is_empty()) else { return };
    let Some(object) = value.as_object_mut() else { return };
    let params = json!({
        "tab": tab,
        "load_state": "complete",
        "timeout_ms": LOAD_WAIT.as_millis() as u64,
    });
    let loaded = matches!(
        super::wait::request(
            global,
            stream,
            "browser.page.wait",
            &params,
            Some(LOAD_WAIT + LOAD_WAIT_MARGIN),
        ),
        Ok(Ok(_))
    );
    object.insert("loaded".into(), Value::Bool(loaded));
    if !loaded && global.output == OutputMode::Human {
        eprintln!("{}", note(tab));
    }
}

/// What a person reads when the page had not loaded in time.
pub(super) fn note(tab: &str) -> String {
    format!(
        "The page had not finished loading after {} s; `cmux browser {tab} wait` waits longer.",
        LOAD_WAIT.as_secs()
    )
}
