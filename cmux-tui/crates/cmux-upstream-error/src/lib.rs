//! One reading of an upstream model error, for every layer that waits one out.
//!
//! Before this crate, the same provider refusal was read four ways: acpmux's turn classifier
//! (`turn_errors.rs`), OptChat's compactor (`optchat_host::capacity_wait`, which found a status
//! only after "API Error: " or "HTTP "), and Chief's turn retry
//! (`optchat_chief::turn::capacity_retry_after`, which knew only "api error: 529" and
//! "retry after N"). So "HTTP 529 overloaded_error; retry-after: 30" was waited out by acpmux,
//! waited out by the compactor, and failed by a Chief turn (ask-616b73f6bc, "fix 529s properly
//! with better designs"). Each layer keeps its own policy (how long, how often, what it shows);
//! what an error *says* is decided here once.

use std::time::Duration;

/// Whether `code` (three digits) is in `message` as a number of its own: "HTTP 503", not
/// "2503s".
pub fn has_status(message: &str, code: &str) -> bool {
    let bytes = message.as_bytes();
    message.match_indices(code).any(|(at, _)| {
        let before = at.checked_sub(1).and_then(|i| bytes.get(i).copied());
        let after = at.checked_add(code.len()).and_then(|i| bytes.get(i).copied());
        !before.is_some_and(|b| b.is_ascii_alphanumeric())
            && !after.is_some_and(|b| b.is_ascii_alphanumeric())
    })
}

/// Whether the provider or the gateway had no capacity for the request a moment ago, whichever
/// account asked: HTTP 503 or 529, `overloaded_error`, "at capacity" (Codex), the SR2 gateway's
/// "no non-exhausted ... accounts", the worker gateway's "at its call limit". An account's own
/// usage or rate limit (429) is not: it is [`is_account_limit`], waited on the account's reset,
/// not the provider's.
pub fn is_capacity(message: &str) -> bool {
    let m = message.to_lowercase();
    has_status(&m, "503")
        || has_status(&m, "529")
        || m.contains("overloaded")
        || m.contains("at capacity")
        || m.contains("no non-exhausted")
        // SR2 gateway background-budget refusal (429): pool-level pacing to protect interactive
        // reserve, not an individual account's rate limit.
        || m.contains("background budget spent")
        // The cmux-platform worker gateway's own ceiling (2026-11-23): "502 the gateway is at
        // its call limit; retry". Capacity, not a dropped connection.
        || m.contains("at its call limit")
}

/// Whether an account's own rate limit refused the request (HTTP 429, "rate limit",
/// "too many requests").
pub fn is_account_limit(message: &str) -> bool {
    let m = message.to_lowercase();
    has_status(&m, "429")
        || m.contains("rate limit")
        || m.contains("rate_limit")
        || m.contains("too many requests")
}

/// The wait an error's text names, in any of the forms our upstreams print: "retry after 3596s"
/// (the subrouter), "retry-after: 30" (a header copied into the message), "retry-after 30",
/// `"retry_after":30` or `"retry-after":"30"` (a JSON body).
pub fn retry_after(message: &str) -> Option<Duration> {
    let lower = message.to_ascii_lowercase();
    // retry-prompt-ok: upstream Retry-After keys this parser reads, not a prompt
    // retry-prompt-ok: needles this parser looks for in an upstream's error text; nothing here is shown to a person
    [
        // retry-prompt-ok: these are the upstream's own header and message forms this function parses, not text a person reads.
        "retry after ",
        // retry-prompt-ok: header and body keys the parser reads, not a prompt
        "retry-after: ",
        "retry-after ", // retry-prompt-ok: a parse needle, as above
        "\"retry_after\":",
        "\"retry-after\":",
        "\"retry_after_s\":",
    ]
    .iter()
    .find_map(|lead| {
        let (_, after) = lower.split_once(lead)?;
        let rest = after.trim_start_matches([' ', '"']);
        let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
        digits.parse().ok().map(Duration::from_secs)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The matrix every consumer is held to (OptChat's turn and compactor test against it too). Its
    /// rows live in `cases.tsv`, which the TypeScript port (web/services/upstreamError.ts) reads as
    /// well, so a row added here holds every surface to it.
    #[test]
    fn capacity_account_limit_and_retry_after_matrix() {
        let mut rows = 0;
        for line in include_str!("../cases.tsv").lines() {
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let cols: Vec<&str> = line.split('\t').collect();
            let [message, capacity, limit, wait] = cols[..] else {
                panic!("cases.tsv row needs four tab-separated columns: {line:?}");
            };
            let wait = (wait != "-").then(|| Duration::from_secs(wait.parse().expect("seconds")));
            assert_eq!(is_capacity(message), capacity == "true", "is_capacity({message})");
            assert_eq!(is_account_limit(message), limit == "true", "is_account_limit({message})");
            assert_eq!(retry_after(message), wait, "retry_after({message})");
            rows += 1;
        }
        assert_eq!(rows, 13, "cases.tsv rows");
    }

    #[test]
    fn a_status_is_a_number_of_its_own() {
        assert!(has_status("http 503 unavailable", "503"));
        assert!(!has_status("took 2503s", "503"));
        assert!(!has_status("id 5290", "529"));
    }
}
