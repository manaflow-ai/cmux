//! `cmux browser <tab_…|page|right> passkey [SELECTOR] --wait`: an agent asks
//! the person for a passkey (`browser.page.passkey`: a banner whose click
//! brings the tab forward and starts the ceremony) and waits for their click
//! instead of stopping to ask in chat (Leo, 2026-11-30: "you should be able to
//! just request that"). It reads `browser.page.passkey_status` until the
//! request is no longer `pending`, or the limit (default: the app's 5 minute
//! request lifetime) passes. Exit 0 when the ceremony started (`triggered`),
//! 1 otherwise; the printed object says which.

use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{GlobalArgs, READ_TIMEOUT};

/// The app drops a request after 5 minutes (`BrowserPasskeyRequests.ttl`).
pub(super) const DEFAULT_WAIT: Duration = Duration::from_secs(300);
const POLL_EVERY: Duration = Duration::from_secs(1);

pub(super) fn run(
    global: &GlobalArgs,
    stream: &mut UnixStream,
    params: &Value,
    limit: Duration,
) -> i32 {
    let started = Instant::now();
    let raised = match ask(global, stream, "browser.page.passkey", params) {
        Ok(raised) => raised,
        Err(code) => return code,
    };
    let Some(request) = raised.get("request").and_then(Value::as_str).map(str::to_owned) else {
        return super::super::wire::print_local_success(&raised, global.output);
    };
    let mut status = status_of(&raised);
    while status == "pending" && started.elapsed() < limit {
        std::thread::sleep(POLL_EVERY.min(limit.saturating_sub(started.elapsed())));
        match ask(global, stream, "browser.page.passkey_status", &json!({ "request": request })) {
            Ok(read) => status = status_of(&read),
            Err(code) => return code,
        }
    }
    let mut result = raised;
    if let Some(object) = result.as_object_mut() {
        object.insert("status".into(), json!(status));
        object.insert("waited_ms".into(), json!(started.elapsed().as_millis() as u64));
    }
    let code = super::super::wire::print_local_success(&result, global.output);
    if status == "triggered" { code } else { 1 }
}

/// One app call; Err is the exit code after the error is printed.
fn ask(
    global: &GlobalArgs,
    stream: &mut UnixStream,
    method: &str,
    params: &Value,
) -> Result<Value, i32> {
    match super::wait::request(global, stream, method, params, Some(READ_TIMEOUT)) {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(error)) => Err(super::super::wire::print_local_error(&error, global.output, 1)),
        Err(error) => Err(super::super::wire::print_local_error(&error, global.output, 3)),
    }
}

fn status_of(value: &Value) -> String {
    value.get("status").and_then(Value::as_str).unwrap_or("unknown").to_owned()
}
