//! The automation lease of an agent's page input from the CLI
//! (plans/cmux-next/automation-lease.md). `cmux browser <tab|page> click|fill|
//! navigate|eval|…` by an agent (`--agent NAME`, or Claude or Codex from the
//! environment) leases the tab to that agent's browser host session before
//! the app runs the input, as `browser_repl_eval` does: the page shows the
//! agent's border and name, the person's input stays off it, and after the
//! person's Take over the agent's next input waits for Hand back.
//!
//! The session ends [`SESSION_IDLE`] after the agent's last input (the app's
//! own claim on a tab for an agent's write verbs lasts as long), and its lease
//! with it. An input that waited through a Hand back fails once with
//! `stale_after_hand_back`, so the agent looks at the page again; a Hand back
//! while no input waited is not reported, because the agent's own reads
//! (`snapshot`, `screenshot`) go to the app, not the host.
//!
//! A person's own command (no agent) takes no lease. Without a browser host
//! (an older app, a shell outside cmux) or on a tab the host does not know,
//! the input runs as before: only the lease's own refusal stops it.

use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{Value, json};

use super::super::mcp::browser_host_at;

/// The page methods that lease their tab: the agent's writes that carry its
/// name (`page::AGENT_METHODS`) but a passkey, which waits on the person's
/// own sheet.
const LEASED_METHODS: &[&str] = &[
    "browser.page.navigate",
    "browser.page.back",
    "browser.page.forward",
    "browser.page.reload",
    "browser.page.eval",
    "browser.page.click",
    "browser.page.focus",
    "browser.page.fill",
    "browser.page.type",
    "browser.page.hover",
    "browser.page.check",
    "browser.page.uncheck",
    "browser.page.select",
    "browser.page.press",
    "browser.page.scroll",
    "browser.page.drag",
    "browser.page.upload",
];

/// How long the agent's session, and its lease, outlive its last input: the
/// app's own claim time for an agent's write verbs (`verbLeaseTTL`).
pub(super) const SESSION_IDLE: Duration = Duration::from_secs(90);
/// The lease step's own limit. Its act waits for the person to hand a
/// taken-over tab back for the host's default call time (30 s), then refuses;
/// the agent calls again to keep waiting (one call per wait, no retry loop).
const STEP_TIMEOUT: Duration = Duration::from_secs(60);
/// An open that attaches to the session, or makes it.
const OPEN_TIMEOUT: Duration = Duration::from_secs(15);
/// The host's lease refusals (`LeaseError::code`) that keep an input off the
/// page; the lease step's script names each one `lease.<code>`.
const REFUSALS: &[&str] =
    &["lease_held", "paused_by_user", "user_driving", "stale_after_hand_back", "stopped_by_user"];

/// The browser host's socket. A unit test has none unless it names one
/// ([`TEST_HOST`]), so no test reaches a host running on its machine.
pub(super) fn host_socket() -> PathBuf {
    #[cfg(test)]
    return TEST_HOST.with(|host| host.borrow().clone()).unwrap_or_else(|| "/nonexistent".into());
    #[cfg(not(test))]
    super::super::mcp::browser_host_socket()
}

#[cfg(test)]
thread_local! {
    /// The fake browser host of the test on this thread.
    pub(super) static TEST_HOST: std::cell::RefCell<Option<PathBuf>> = const { std::cell::RefCell::new(None) };
}

/// The tab as given (nil: the browser nearest the caller) and the agent of
/// an input that leases its tab; nil for any other call.
pub(super) fn leased_input<'a>(
    method: &str,
    params: &'a Value,
) -> Option<(Option<&'a str>, &'a str)> {
    if !LEASED_METHODS.contains(&method) {
        return None;
    }
    let agent = params.get("agent").and_then(Value::as_str).filter(|agent| !agent.is_empty())?;
    Some((params.get("tab").and_then(Value::as_str), agent))
}

/// A whole tab id (`tab_` and 32 hex digits), the host's target id; a prefix
/// of one, or none, is resolved by the app first.
pub(super) fn is_whole_tab_id(tab: &str) -> bool {
    tab.strip_prefix("tab_")
        .is_some_and(|hex| hex.len() == 32 && hex.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// The host session an agent's CLI input holds its tabs under: one per agent
/// name and caller terminal (`CMUX_TUI_TERMINAL_ID`, its last 20 characters),
/// in the host's session name alphabet (letters, digits, `_`, `.`, `-`; at
/// most 64).
pub(super) fn session_name(agent: &str, terminal: Option<&str>) -> String {
    let clean = |text: &str| -> String {
        text.chars()
            .map(|c| if c.is_ascii_alphanumeric() || "_.-".contains(c) { c } else { '-' })
            .collect()
    };
    let mut name = format!("cli-{}", clean(agent));
    name.truncate(28);
    if let Some(terminal) = terminal.filter(|terminal| !terminal.is_empty()) {
        let terminal = clean(terminal);
        name.push('.');
        name.push_str(&terminal[terminal.len().saturating_sub(20)..]);
    }
    name
}

/// Leases `tab` (a whole id) to `agent`'s session on the host at `socket`
/// before its input runs. `Err` is the lease's refusal (another agent holds
/// the tab, the person still holds it after the wait, or handed it back while
/// the input waited): the input must not run. Every other outcome lets it run.
pub(super) fn take(socket: &Path, tab: &str, agent: &str) -> Result<(), Value> {
    let terminal = std::env::var("CMUX_TUI_TERMINAL_ID").ok();
    let session = session_name(agent, terminal.as_deref());
    let idle_ms = u64::try_from(SESSION_IDLE.as_millis()).unwrap_or(u64::MAX);
    let open =
        json!({"session": session, "engine": "cef", "label": agent, "idleTimeoutMs": idle_ms});
    if browser_host_at(socket, "browser.repl.open", open, OPEN_TIMEOUT, false).is_err() {
        return Ok(());
    }
    // `tabs.use` reads the tab (a fresh observe); the evaluate is the act that
    // takes the lease, or waits while the person holds the tab.
    let code = format!(
        "const p = await tabs.use({tab}); try {{ await p.evaluate(() => 0); }} catch (e) {{ \
         if (!{codes}.includes(e.errorName)) throw e; \
         const r = new Error(e.message); r.name = \"lease.\" + e.errorName; throw r; }}",
        tab = json!(tab),
        codes = json!(REFUSALS),
    );
    let step_ms = u64::try_from(STEP_TIMEOUT.as_millis()).unwrap_or(u64::MAX);
    let eval = json!({"session": session, "code": code, "timeoutMs": step_ms});
    match browser_host_at(socket, "browser.repl.eval", eval, STEP_TIMEOUT + OPEN_TIMEOUT, true) {
        Ok(result) => match result.get("error").and_then(Value::as_str) {
            Some(error) => refusal(error).map_or(Ok(()), Err),
            None => Ok(()),
        },
        Err(_) => Ok(()),
    }
}

/// A lease refusal from the lease step's error text (`lease.<code>: <host
/// message>`), as the CLI's error; nil for any other error (no such tab, an
/// engine error).
fn refusal(error: &str) -> Option<Value> {
    let (name, message) = error.strip_prefix("lease.")?.split_once(": ")?;
    REFUSALS.contains(&name).then_some(())?;
    let message = message.strip_prefix("frame.evaluate: ").unwrap_or(message);
    let message = match name {
        "stale_after_hand_back" => {
            "the person handed the tab back; look at the page again (snapshot or screenshot), then repeat the input"
        }
        "paused_by_user" | "user_driving" => {
            "the person took over this tab and has not handed it back; call again to keep waiting"
        }
        _ => message,
    };
    Some(json!({
        "code": format!("lease.{name}"),
        "message": message,
        "retryable": matches!(name, "paused_by_user" | "user_driving" | "stale_after_hand_back"),
    }))
}

#[cfg(test)]
#[path = "page_lease_tests.rs"]
mod tests;
