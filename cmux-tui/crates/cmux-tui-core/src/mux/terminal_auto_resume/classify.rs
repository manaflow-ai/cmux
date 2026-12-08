//! Retryable-error classification, reset-hint parsing, and screen/input heuristics for
//! [`super::TerminalAutoResume`].

use serde_json::Value;

const SETTING_ENABLED: &str = "agents.autoRetry.enabled";
const SETTING_INTERVAL: &str = "agents.autoRetry.intervalSeconds";
const SETTING_ATTEMPTS: &str = "agents.autoRetry.attempts";
pub(super) const DEFAULT_DELAYS_MS: [u64; 4] = [10_000, 60_000, 300_000, 1_200_000];
pub(super) const MIN_DELAY_MS: u64 = 1_000;
const MAX_DELAY_MS: u64 = 3_600_000;
const MAX_ATTEMPTS: usize = 12;
pub(super) const QUOTA_BUFFER_MS: u64 = 2_000;
const MAX_QUOTA_WAIT_MS: u64 = 24 * 60 * 60 * 1_000;
const FOOTER_LINES: usize = 14;
const DIALOG_SCAN_LINES: usize = 12;
const TAIL_BLOCK_MAX_LINES: usize = 4;
const TAIL_BLOCK_MAX_CHARS: usize = 600;

/// Classification of a retryable error at the end of a turn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Retryable {
    Transient,
    Quota { wait_ms: Option<u64>, allow_backoff: bool },
}

#[allow(clippy::cast_possible_truncation, reason = "value is finite and clamped to [min, max]")]
fn clamped_u64(value: f64, min: u64, max: u64) -> u64 {
    value.floor().clamp(min as f64, max as f64) as u64
}

/// Retry waits from `agents.autoRetry.*` settings; empty when disabled.
pub(super) fn delays_from_settings(root: &Value) -> Vec<u64> {
    let get = |key: &str| {
        root.get(key)
            .cloned()
            .or_else(|| root.pointer(&format!("/{}", key.replace('.', "/"))).cloned())
    };
    if get(SETTING_ENABLED).and_then(|v| v.as_bool()) == Some(false) {
        return Vec::new();
    }
    let number = |key: &str| get(key).and_then(|v| v.as_f64()).filter(|n| n.is_finite());
    let attempts = number(SETTING_ATTEMPTS).map_or(DEFAULT_DELAYS_MS.len(), |n| {
        usize::try_from(clamped_u64(n, 1, MAX_ATTEMPTS as u64)).unwrap_or(MAX_ATTEMPTS)
    });
    let interval_secs =
        number(SETTING_INTERVAL).map_or(0, |n| clamped_u64(n, 0, MAX_DELAY_MS / 1_000));
    let interval_ms = interval_secs.saturating_mul(1_000);
    (0..attempts)
        .map(|n| match interval_ms {
            0 => DEFAULT_DELAYS_MS
                .get(n)
                .or(DEFAULT_DELAYS_MS.last())
                .copied()
                .unwrap_or(MIN_DELAY_MS),
            ms => ms.max(MIN_DELAY_MS),
        })
        .collect()
}

fn has_status(text: &str, code: &str) -> bool {
    let bytes = text.as_bytes();
    text.match_indices(code).any(|(at, _)| {
        let before = at.checked_sub(1).and_then(|i| bytes.get(i).copied());
        let after = at.checked_add(code.len()).and_then(|i| bytes.get(i).copied());
        !before.is_some_and(|b| b.is_ascii_alphanumeric())
            && !after.is_some_and(|b| b.is_ascii_alphanumeric())
    })
}

fn normalize_ws(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Parses a compound duration like `"11m24s"`, `"5m"`, `"1.5h"`, `"4h25m5s"`, `"30 seconds"`.
/// Returns `Ok(Some(ms))` if within [`MAX_QUOTA_WAIT_MS`], `Ok(None)` if not a duration, or
/// `Err(())` if a valid duration explicitly exceeds [`MAX_QUOTA_WAIT_MS`] (e.g. `"3d"`).
fn parse_compound_duration_ms(mut rest: &str, allow_bare_seconds: bool) -> Result<Option<u64>, ()> {
    rest = rest.trim_start();
    let mut total: u64 = 0;
    let mut any = false;
    loop {
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        if digits == 0 {
            break;
        }
        let Some((int_part, mut after)) = rest.split_at_checked(digits) else {
            return Ok(None);
        };
        let mut frac_ms_factor: Option<(u64, u64)> = None;
        if let Some(after_dot) = after.strip_prefix('.') {
            let frac_digits = after_dot.bytes().take_while(u8::is_ascii_digit).count();
            if frac_digits == 0 {
                return Ok(None);
            }
            let Some((frac_str, tail)) = after_dot.split_at_checked(frac_digits) else {
                return Ok(None);
            };
            let used = frac_str.len().min(3);
            let Some((kept, _)) = frac_str.split_at_checked(used) else {
                return Ok(None);
            };
            let denom: u64 = match used {
                1 => 10,
                2 => 100,
                _ => 1_000,
            };
            let Ok(frac_val) = kept.parse::<u64>() else {
                return Ok(None);
            };
            frac_ms_factor = Some((frac_val, denom));
            after = tail;
        } else if after.starts_with([':', ',']) {
            // Clock-like `2:30` or comma-grouped number: do not misparse as seconds.
            return Ok(None);
        }
        let after = after.trim_start();
        let letters = after.bytes().take_while(u8::is_ascii_alphabetic).count();
        let Some((unit, next)) = after.split_at_checked(letters) else {
            return Ok(None);
        };
        let unit_ms: u64 = match unit {
            "ms" => 1,
            "s" | "sec" | "secs" | "second" | "seconds" => 1_000,
            "m" | "min" | "mins" | "minute" | "minutes" => 60_000,
            "h" | "hr" | "hrs" | "hour" | "hours" => 3_600_000,
            "d" | "day" | "days" => 86_400_000,
            "" if !any && allow_bare_seconds && frac_ms_factor.is_none() => 1_000,
            _ => break,
        };
        let Ok(int_val) = int_part.parse::<u64>() else {
            return Err(());
        };
        let Some(base_ms) = int_val.checked_mul(unit_ms) else {
            return Err(());
        };
        let extra_ms = match frac_ms_factor {
            Some((num, denom)) => num.saturating_mul(unit_ms).checked_div(denom).unwrap_or(0),
            None => 0,
        };
        let Some(next_total) = total.checked_add(base_ms).and_then(|t| t.checked_add(extra_ms))
        else {
            return Err(());
        };
        total = next_total;
        any = true;
        rest = next.trim_start_matches([' ', ',']);
        rest = rest.strip_prefix("and ").unwrap_or(rest);
    }
    if !any || total == 0 {
        return Ok(None);
    }
    if total > MAX_QUOTA_WAIT_MS {
        return Err(());
    }
    Ok(Some(total))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ResetHint {
    WithinCap(u64),
    ExceedsCap,
    Missing,
}

/// Extracts a stated reset/retry wait from a quota or rate-limit error (in ms, buffered).
fn parse_reset_hint(text: &str) -> ResetHint {
    let lower = normalize_ws(text).to_ascii_lowercase();
    if let Some((_, tail)) = lower.split_once("resets in ") {
        match parse_compound_duration_ms(tail, false) {
            Ok(Some(raw)) => {
                return ResetHint::WithinCap(
                    raw.saturating_add(QUOTA_BUFFER_MS).min(MAX_QUOTA_WAIT_MS),
                );
            }
            Err(()) => return ResetHint::ExceedsCap,
            Ok(None) => {}
        }
    }
    // retry-prompt-ok: upstream Retry-After parse needles, not shown to a person
    for lead in ["retry after ", "retry-after:", "retry-after ", "retry_after:"] {
        let Some((_, tail)) = lower.split_once(lead) else { continue };
        let tail = tail.trim_start_matches([' ', '"', '=']);
        match parse_compound_duration_ms(tail, true) {
            Ok(Some(raw)) => {
                return ResetHint::WithinCap(
                    raw.saturating_add(QUOTA_BUFFER_MS).min(MAX_QUOTA_WAIT_MS),
                );
            }
            Err(()) => return ResetHint::ExceedsCap,
            Ok(None) => {}
        }
    }
    ResetHint::Missing
}

/// Classifies an error text as retryable (`Quota` or `Transient`) or non-retryable (`None`).
pub(super) fn classify_error(text: &str) -> Option<Retryable> {
    let lower = normalize_ws(text).to_ascii_lowercase().replace('\u{2019}', "'");
    let any = |needles: &[&str]| needles.iter().any(|n| lower.contains(n));
    if any(&["cancelled", "canceled", "interrupted", "aborted by user", "user aborted"]) {
        return None;
    }
    if any(&[
        "not logged in",
        "/login",
        "unauthorized",
        "unauthenticated",
        "authentication_error",
        "authentication failed",
        "failed to authenticate",
        "invalid api key",
        "invalid x-api-key",
        "sign in again",
        "log in again",
        "token expired",
        "expired token",
    ]) || has_status(&lower, "401")
    {
        return None;
    }
    if any(&[
        "invalid_request_error",
        "invalid_argument",
        "bad request",
        "permission_error",
        "permission denied",
        "prompt is too long",
        "context_length_exceeded",
        "context length",
        "context window",
        "maximum context",
        "request_too_large",
        "not_found_error",
        "model_not_found",
        "model not found",
    ]) || ["400", "403", "404", "413", "422"].iter().any(|c| has_status(&lower, c))
    {
        return None;
    }
    if any(&[
        "individual quota reached",
        "third-party quota reached",
        "quota reached",
        "quota exceeded",
        "resource_exhausted",
        "rate limit",
        "rate_limit",
        "too many requests",
        "usage limit",
        "hit your limit",
        "hit your usage limit",
        "hit your session limit",
        "hit your weekly limit",
        "weekly limit reached",
    ]) || has_status(&lower, "429")
    {
        let weekly = any(&["weekly limit", "hit your weekly limit"]);
        return match parse_reset_hint(&lower) {
            ResetHint::WithinCap(ms) => {
                Some(Retryable::Quota { wait_ms: Some(ms), allow_backoff: false })
            }
            ResetHint::ExceedsCap => None,
            ResetHint::Missing if weekly => None,
            ResetHint::Missing => Some(Retryable::Quota { wait_ms: None, allow_backoff: true }),
        };
    }
    if any(&[
        "network issue connecting to the server",
        "failed to create pty",
        "connection error",
        "connection lost",
        "connection reset",
        "connection refused",
        "connection closed",
        "connection aborted",
        "stream disconnected",
        "socket hang up",
        "fetch failed",
        "network error",
        "error sending request",
        "unable to connect",
        "econnreset",
        "econnrefused",
        "etimedout",
        "enotfound",
        "eai_again",
        "unexpected eof",
        "early eof",
        "premature close",
        "other side closed",
        "overloaded",
        "at capacity",
        "no non-exhausted",
        "at its call limit",
        "service unavailable",
        "bad gateway",
        "gateway timeout",
        "internal server error",
        "request timed out",
        "timed out",
    ]) || ["500", "502", "503", "504", "529"].iter().any(|c| has_status(&lower, c))
    {
        return Some(Retryable::Transient);
    }
    None
}

fn looks_like_error_block(block: &str) -> bool {
    if block.len() > TAIL_BLOCK_MAX_CHARS {
        return false;
    }
    let trimmed = block.trim_start();
    let lower = normalize_ws(trimmed).to_ascii_lowercase().replace('\u{2019}', "'");
    // Normal assistant prose bullets (e.g. "● Fixed 'network issue connecting to the server'")
    // are not harness error notices, except Claude's "⏺ API Error: ...".
    if trimmed.starts_with(['●', '•'])
        || (trimmed.starts_with('⏺') && !lower.starts_with("⏺ api error"))
    {
        return false;
    }
    let framed = trimmed.starts_with(['⚠', '✗', '✕', '×'])
        || [
            "error:",
            "api error",
            "(turn failed:",
            "(failed:",
            "⏺ api error",
            "failed to create pty",
            "there was a network issue",
            "individual quota reached",
            "third-party quota reached",
            "resource_exhausted",
            "unavailable",
            "deadline_exceeded",
            "you've hit your",
            "you have hit your",
        ]
        .iter()
        .any(|prefix| lower.starts_with(prefix));
    let unambiguous = [
        "network issue connecting to the server",
        "individual quota reached",
        "third-party quota reached",
        "failed to create pty",
        "api error:",
        "stream disconnected",
        "connection lost mid-response",
        "overloaded_error",
        "no non-exhausted",
        "resource_exhausted",
    ]
    .iter()
    .any(|phrase| lower.contains(phrase));
    framed || unambiguous
}

fn is_box_rule(line: &str) -> bool {
    let trimmed = line.trim().trim_start_matches(['╭', '╰', '┌', '└']);
    let count = trimmed.chars().filter(|c| matches!(c, '─' | '━' | '═')).count();
    trimmed.starts_with(['─', '━', '═']) && count >= 10
}

fn is_prompt_line(line: &str) -> bool {
    let trimmed = line.trim_start_matches(|c: char| c.is_whitespace() || matches!(c, '│' | '┃'));
    trimmed.starts_with(['❯', '>', '›'])
}

fn is_turn_summary(line: &str) -> bool {
    let mut words = line.split_whitespace();
    let sym = words.next().unwrap_or_default();
    sym.chars().count() == 1
        && sym.chars().all(|c| !c.is_alphanumeric())
        && words.next().is_some_and(|w| w.chars().all(char::is_alphabetic))
        && words.next() == Some("for")
        && words.next().is_some_and(|w| w.starts_with(|c: char| c.is_ascii_digit()))
}

/// Top and bottom rule line indices of the bottom-most prompt input box, if one exists in the
/// bottom [`FOOTER_LINES`] rows.
fn input_box_bounds(lines: &[&str]) -> Option<(usize, usize)> {
    let footer_start = lines.len().saturating_sub(FOOTER_LINES);
    let rules: Vec<usize> = (footer_start..lines.len())
        .filter(|&i| lines.get(i).is_some_and(|l| is_box_rule(l)))
        .collect();
    rules.windows(2).rev().find_map(|pair| match pair {
        [top, bottom] if *bottom > top.saturating_add(1) => {
            let inside = lines.get(top.saturating_add(1)..*bottom)?;
            let first = inside.first()?;
            is_prompt_line(first).then_some((*top, *bottom))
        }
        _ => None,
    })
}

/// Last non-empty paragraph above the terminal's input box and footer.
fn screen_tail_block(screen: &str) -> Option<String> {
    let lines: Vec<&str> = screen.lines().collect();
    let footer_start = lines.len().saturating_sub(FOOTER_LINES);
    let cut = input_box_bounds(&lines)
        .map(|(top, _)| top)
        .or_else(|| {
            (footer_start..lines.len()).rfind(|&i| lines.get(i).is_some_and(|l| is_prompt_line(l)))
        })
        .unwrap_or(lines.len());
    let mut body = lines.get(..cut)?;
    while let Some((last, rest)) = body.split_last() {
        if last.trim().is_empty() || is_turn_summary(last) {
            body = rest;
        } else {
            break;
        }
    }
    let mut block: Vec<&str> = Vec::new();
    for line in body.iter().rev() {
        let trimmed = line.trim();
        if trimmed.is_empty() || is_box_rule(trimmed) || is_prompt_line(trimmed) {
            break;
        }
        block.push(trimmed);
        if block.len() >= TAIL_BLOCK_MAX_LINES {
            break;
        }
    }
    block.reverse();
    (!block.is_empty()).then(|| block.join("\n"))
}

/// Detects a retryable error from a fresh hook reply, falling back to the terminal screen only
/// when the hook carried no reply text.
pub(super) fn detect_retryable(
    reply: Option<&str>,
    screen: Option<&str>,
    from_error_hook: bool,
) -> Option<Retryable> {
    if let Some(reply) = reply.map(str::trim).filter(|r| !r.is_empty()) {
        if from_error_hook {
            return classify_error(reply);
        }
        let tail: Vec<&str> = reply
            .lines()
            .rev()
            .map(str::trim)
            .skip_while(|l| l.is_empty())
            .take_while(|l| !l.is_empty())
            .take(TAIL_BLOCK_MAX_LINES)
            .collect();
        let block: String = tail.into_iter().rev().collect::<Vec<_>>().join("\n");
        return looks_like_error_block(&block).then(|| classify_error(&block)).flatten();
    }
    let block = screen.and_then(screen_tail_block)?;
    looks_like_error_block(&block).then(|| classify_error(&block)).flatten()
}

pub(super) fn screen_has_dialog(screen: &str) -> bool {
    let bottom: String = screen
        .lines()
        .rev()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .take(DIALOG_SCAN_LINES)
        .collect::<Vec<_>>()
        .join("\n")
        .to_ascii_lowercase();
    [
        "tab amend",
        "tab to amend",
        "esc skip",
        "esc to cancel",
        "enter confirm",
        "allow once",
        "do you trust the contents",
        "do you want to proceed?",
    ]
    .iter()
    .any(|needle| bottom.contains(needle))
}

fn strip_prompt_line(line: &str) -> Option<String> {
    let trimmed = line.trim_start_matches(|c: char| c.is_whitespace() || matches!(c, '│' | '┃'));
    let rest = trimmed.strip_prefix(['❯', '>', '›'])?;
    Some(
        rest.trim_end_matches(|c: char| c.is_whitespace() || matches!(c, '│' | '┃'))
            .trim()
            .to_owned(),
    )
}

pub(super) fn input_box_text(screen: &str) -> Option<String> {
    let lines: Vec<&str> = screen.lines().collect();
    if let Some((top, bottom)) = input_box_bounds(&lines) {
        let inside = lines.get(top.saturating_add(1)..bottom)?;
        let (first, rest) = inside.split_first()?;
        let mut text = strip_prompt_line(first)?;
        for line in rest {
            let line = line.trim_matches(|c: char| c.is_whitespace() || matches!(c, '│' | '┃'));
            if !line.is_empty() {
                if !text.is_empty() {
                    text.push(' ');
                }
                text.push_str(line);
            }
        }
        return Some(text);
    }
    // Boxless harnesses (e.g. Codex `› ...`): inspect the bottom-most prompt line.
    let footer_start = lines.len().saturating_sub(FOOTER_LINES);
    (footer_start..lines.len()).rev().find_map(|i| lines.get(i).and_then(|l| strip_prompt_line(l)))
}

pub(super) fn input_box_ready(screen: &str) -> bool {
    let Some(text) = input_box_text(screen) else { return true };
    if text.is_empty() {
        return true;
    }
    let lower = text.to_ascii_lowercase();
    ["type your message", "ask anything", "ask codex", "send a message", "write a prompt", "try \""]
        .iter()
        .any(|placeholder| lower.starts_with(placeholder))
}

/// Whether raw terminal input bytes represent a focus/mouse report (not typing).
pub(crate) fn is_non_typing_input(bytes: &[u8]) -> bool {
    bytes.is_empty()
        || bytes == b"\x1b[I"
        || bytes == b"\x1b[O"
        || bytes.starts_with(b"\x1b[<")
        || bytes.starts_with(b"\x1b[M")
}

/// Whether raw terminal input bytes contain a user stop/interrupt key (Ctrl-C or Escape).
pub(crate) fn contains_stop_key(bytes: &[u8]) -> bool {
    if bytes.contains(&0x03) || bytes == b"\x1b" {
        return true;
    }
    // Kitty CSI-u press/repeat only (exclude `:3u` release and xterm `modifyOtherKeys` `~`).
    bytes.ends_with(b"u")
        && !bytes.ends_with(b":3u")
        && (bytes == b"\x1b[27u"
            || bytes.starts_with(b"\x1b[27;")
            || bytes == b"\x1b[99;5u"
            || bytes.starts_with(b"\x1b[99;5:"))
}
