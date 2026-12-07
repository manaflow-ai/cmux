//! A start's bounded placement with named fallbacks (design doc `autocloud-lane-start.md`,
//! "`--on auto`: placement, bounded, every attempt named"): `--fallback TARGET[,TARGET…]` names
//! where the chat goes when its own target (`--on`, else `CMUX_ON`, `chat.on` or Auto) cannot
//! take it, and `--place-timeout DURATION` (default 120 s) bounds every attempt together.
//!
//! Each attempt is this binary's own `cmux chat new … --on TARGET --json` in a child, ended at
//! the deadline, so its answer and refusal are read whole. A start that comes back
//! `cloud.start_pending` (its machine still coming up) is asked again on that same machine, and
//! `chat.settings_refused` (cmux#65940: the chat is up, its effort or mode exec failed) is asked
//! again where it was: a retry of that step, never a failed placement, at most
//! [`TRIES_PER_STEP`] tries. Anything else moves on to the next target. The answer names where
//! the chat landed and every attempt; exit 0 placed anywhere, 1 when every target failed
//! (`chat.unplaced`), 3 past `--place-timeout` (`chat.place_timeout`). Never 255.
//!
//! Neither flag given: the start runs as before, in this process.

use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::super::UsageError;
use super::super::cloud_cli_helpers::Ran;

/// `--place-timeout`'s default (design doc: "default 120 s").
pub(super) const DEFAULT_PLACE_TIMEOUT: Duration = Duration::from_secs(120);

/// How often one step is tried when it answers pending or `chat.settings_refused`.
pub(super) const TRIES_PER_STEP: usize = 3;

/// The pause before a step is asked again (bounded by what is left of the deadline).
const RETRY_PAUSE: Duration = Duration::from_secs(3);

/// The codes that are a retry of the same step, not a failed placement.
const RETRY_CODES: &[&str] = &["cloud.start_pending", "chat.settings_refused"];

/// The placement a start with `--fallback` or `--place-timeout` asks for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Ladder {
    /// Each `--fallback` target, in order (anything `--on` takes).
    pub fallbacks: Vec<String>,
    pub timeout: Duration,
}

/// The start's words without `--fallback` and `--place-timeout`, and the ladder they ask for
/// (None: neither was given). `takes_value` is the start's own flags that take a value, whose
/// values are never read as these flags.
pub(super) fn take(
    words: &[String],
    takes_value: &[&str],
) -> Result<(Vec<String>, Option<Ladder>), UsageError> {
    let mut rest = Vec::with_capacity(words.len());
    let mut fallbacks = Vec::new();
    let mut timeout = None;
    let mut asked = false;
    let mut index = 0;
    while let Some(word) = words.get(index) {
        if word == "--" {
            rest.extend(words.iter().skip(index).cloned());
            break;
        }
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word.as_str(), None),
        };
        match flag {
            "--fallback" | "--place-timeout" => {
                asked = true;
                let value = match inline {
                    Some(value) => value,
                    None => {
                        index += 1;
                        words
                            .get(index)
                            .cloned()
                            .ok_or_else(|| UsageError::new(format!("{flag} needs a value")))?
                    }
                };
                if flag == "--fallback" {
                    let named: Vec<String> = value
                        .split(',')
                        .map(str::trim)
                        .filter(|target| !target.is_empty())
                        .map(str::to_owned)
                        .collect();
                    if named.is_empty() {
                        return Err(UsageError::new(
                            "--fallback needs a target: here, vm:new, vm:NAME, a device or a machine",
                        ));
                    }
                    fallbacks.extend(named);
                } else {
                    if timeout.is_some() {
                        return Err(UsageError::new("give --place-timeout once"));
                    }
                    timeout = Some(place_timeout(&value)?);
                }
            }
            _ => {
                rest.push(word.clone());
                if inline.is_none() && takes_value.contains(&flag) {
                    index += 1;
                    if let Some(value) = words.get(index) {
                        rest.push(value.clone());
                    }
                }
            }
        }
        index += 1;
    }
    let ladder =
        asked.then(|| Ladder { fallbacks, timeout: timeout.unwrap_or(DEFAULT_PLACE_TIMEOUT) });
    Ok((rest, ladder))
}

fn place_timeout(text: &str) -> Result<Duration, UsageError> {
    super::super::status::duration(text).ok().filter(|timeout| !timeout.is_zero()).ok_or_else(|| {
        UsageError::new(format!(
            "--place-timeout takes a duration such as 120s or 5m (a bare number is seconds), not {text:?}"
        ))
    })
}

/// `words` without its `--on` (and its value), and that value: the start's own target, None when
/// it names none (`CMUX_ON`, `chat.on` or Auto picks it in the child as in any start).
pub(super) fn split_on(words: &[String], takes_value: &[&str]) -> (Vec<String>, Option<String>) {
    let mut rest = Vec::with_capacity(words.len());
    let mut on = None;
    let mut index = 0;
    while let Some(word) = words.get(index) {
        if word == "--" {
            rest.extend(words.iter().skip(index).cloned());
            break;
        }
        if word == "--on" {
            index += 1;
            on = words.get(index).cloned();
        } else if let Some(value) = word.strip_prefix("--on=") {
            on = Some(value.to_owned());
        } else {
            rest.push(word.clone());
            if takes_value.contains(&word.as_str()) {
                index += 1;
                if let Some(value) = words.get(index) {
                    rest.push(value.clone());
                }
            }
        }
        index += 1;
    }
    (rest, on.map(|on| on.trim().to_owned()).filter(|on| !on.is_empty()))
}

/// `words` with a prompt of `-` (`--prompt -`, `-p -`, `--prompt=-` or a last `-`) replaced by
/// the text `read_stdin` gives, read once: every attempt's child gets the same prompt, and a
/// child's stdin is closed.
pub(super) fn with_stdin_prompt(
    words: &[String],
    takes_value: &[&str],
    read_stdin: impl FnOnce() -> Result<String, String>,
) -> Result<Vec<String>, UsageError> {
    let mut words = words.to_vec();
    let mut slot = None;
    let mut index = 0;
    while let Some(word) = words.get(index).map(String::as_str) {
        if word == "--" {
            if words.get(index + 1).map(String::as_str) == Some("-") {
                slot = Some(index + 1);
            }
            break;
        }
        if matches!(word, "--prompt" | "-p") {
            if words.get(index + 1).map(String::as_str) == Some("-") {
                slot = Some(index + 1);
            }
            index += 2;
            continue;
        }
        if word == "--prompt=-" {
            words.splice(index..=index, ["--prompt".to_owned(), "-".to_owned()]);
            slot = Some(index + 1);
            break;
        }
        if word == "-" && index + 1 == words.len() {
            slot = Some(index);
            break;
        }
        index += if takes_value.contains(&word) { 2 } else { 1 };
    }
    if let Some(at) = slot {
        let text = read_stdin().map_err(UsageError::new)?;
        // A positional `-` becomes `--prompt TEXT`, so a text that starts with `-` stays a prompt.
        let flagged = at
            .checked_sub(1)
            .and_then(|before| words.get(before))
            .is_some_and(|before| matches!(before.as_str(), "--prompt" | "-p" | "--"));
        let replaced = if flagged { vec![text] } else { vec!["--prompt".to_owned(), text] };
        words.splice(at..=at, replaced);
    }
    Ok(words)
}

/// One attempt's words: `chat new` with `words` (no `--on` of its own) on `target` (None: the
/// start's own pick), answering JSON.
pub(super) fn attempt_words(words: &[String], target: Option<&str>) -> Vec<String> {
    let mut args = vec!["chat".to_owned(), "new".to_owned(), "--json".to_owned()];
    if let Some(target) = target {
        args.extend(["--on".to_owned(), target.to_owned()]);
    }
    // After `--on`, so a `--` in `words` ends the flags after it as it did.
    args.extend(words.iter().cloned());
    args
}

/// How the ladder runs its attempts: this binary's child, ended at `until`, or a fake in tests.
pub(super) trait Steps {
    fn run(&mut self, args: &[String], until: Instant) -> Ran;
    fn now(&mut self) -> Instant;
    fn pause(&mut self, duration: Duration);
}

/// What the ladder answers: exit 0 with the placed chat's answer, else the refusal and its exit.
#[derive(Debug, PartialEq)]
pub(super) enum Placed {
    Done(Value),
    Failed { error: Value, exit: i32 },
}

/// The error a failed child printed (its JSON envelope on stderr), or one made from its exit.
fn child_error(ran: &Ran) -> Value {
    let parsed = ran
        .stderr
        .lines()
        .rev()
        .chain(ran.stdout.lines().rev())
        .filter_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
        .map(|value| match value.get("error") {
            Some(error) if error.is_object() => error.clone(),
            _ => value,
        })
        .find(|value| value.get("code").is_some_and(Value::is_string));
    parsed.unwrap_or_else(|| {
        let said = ran.stderr.lines().rev().find(|line| !line.trim().is_empty()).unwrap_or("");
        json!({"code": "chat.start_failed",
               "message": format!("the start exited {} {}", ran.code, said.trim()).trim().to_owned()})
    })
}

/// The answer a placed child printed: its last JSON object on stdout.
fn child_answer(ran: &Ran) -> Value {
    serde_json::from_str::<Value>(ran.stdout.trim())
        .ok()
        .or_else(|| {
            ran.stdout
                .lines()
                .rev()
                .find_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
        })
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({"output": ran.stdout.trim()}))
}

/// The target a retry of a step that answered `error` asks: a pending start's own machine (so
/// no second one is made), else the same target.
fn retry_target(target: Option<&str>, error: &Value) -> Option<String> {
    if error["code"] == "cloud.start_pending" {
        let details = &error["details"];
        for key in ["machine_id", "machine_name"] {
            if let Some(machine) = details[key].as_str().filter(|machine| !machine.is_empty()) {
                return Some(format!("vm:{machine}"));
            }
        }
    }
    target.map(str::to_owned)
}

fn label(target: Option<&str>) -> String {
    target.unwrap_or("auto").to_owned()
}

/// Runs the start's own target, then each fallback, until one places the chat or the deadline
/// passes. `words` has no `--on`, `--fallback` or `--place-timeout` of its own; `on` is the
/// start's own `--on`.
pub(super) fn climb(
    words: &[String],
    on: Option<&str>,
    ladder: &Ladder,
    steps: &mut dyn Steps,
    say: &mut dyn FnMut(&str),
) -> Placed {
    let began = steps.now();
    let deadline = began + ladder.timeout;
    let mut attempts = Vec::new();
    let targets =
        std::iter::once(on.map(str::to_owned)).chain(ladder.fallbacks.iter().cloned().map(Some));
    for step in targets {
        let step_label = label(step.as_deref());
        let mut target = step;
        for try_number in 1..=TRIES_PER_STEP {
            let now = steps.now();
            if now >= deadline {
                return timed_out(ladder, attempts);
            }
            let ran = steps.run(&attempt_words(words, target.as_deref()), deadline);
            let ms = steps.now().saturating_duration_since(now).as_millis() as u64;
            if ran.code == 0 {
                attempts.push(json!({"step": step_label, "target": label(target.as_deref()),
                                     "try": try_number, "ok": true, "ms": ms}));
                let mut answer = child_answer(&ran);
                if let Some(object) = answer.as_object_mut() {
                    object.insert("placement".into(), Value::String(label(target.as_deref())));
                    object.insert("attempts".into(), Value::Array(attempts));
                }
                return Placed::Done(answer);
            }
            let error = child_error(&ran);
            let code = error.get("code").and_then(Value::as_str).unwrap_or("chat.start_failed");
            let message = error.get("message").cloned().unwrap_or(Value::Null);
            attempts.push(json!({"step": step_label, "target": label(target.as_deref()),
                                 "try": try_number, "ok": false, "ms": ms, "code": code,
                                 "exit": ran.code, "message": message}));
            if steps.now() >= deadline {
                return timed_out(ladder, attempts);
            }
            let again = RETRY_CODES.contains(&code) && try_number < TRIES_PER_STEP;
            say(&format!(
                "{step_label}: {code}{}",
                if again {
                    ", asking again"
                } else if ladder.fallbacks.is_empty() {
                    ""
                } else {
                    ", trying the next target"
                }
            ));
            if !again {
                break;
            }
            target = retry_target(target.as_deref(), &error);
            let left = deadline.saturating_duration_since(steps.now());
            steps.pause(RETRY_PAUSE.min(left));
        }
    }
    Placed::Failed {
        error: json!({
            "code": "chat.unplaced",
            "message": format!("no target took the chat ({} attempts): {}", attempts.len(),
                tried(&attempts)),
            "details": {"attempts": attempts},
        }),
        exit: 1,
    }
}

/// A placed chat's line for a person: where it landed and its session, then each attempt that
/// did not place it.
pub(super) fn placed_line(answer: &Value) -> String {
    let session = ["session_id", "sessionId", "chat_id", "name"]
        .iter()
        .find_map(|key| answer[*key].as_str())
        .unwrap_or("the chat");
    let placement = answer["placement"].as_str().unwrap_or("auto");
    let missed: Vec<String> = answer["attempts"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default()
        .iter()
        .filter(|attempt| attempt["ok"] != true)
        .map(|attempt| {
            format!(
                "{} {}",
                attempt["target"].as_str().unwrap_or("?"),
                attempt["code"].as_str().unwrap_or("?")
            )
        })
        .collect();
    if missed.is_empty() {
        format!("Started {session} on {placement}")
    } else {
        format!("Started {session} on {placement} (after: {})", missed.join(", "))
    }
}

fn tried(attempts: &[Value]) -> String {
    attempts
        .iter()
        .map(|attempt| {
            format!(
                "{} {}",
                attempt["target"].as_str().unwrap_or("?"),
                attempt["code"].as_str().unwrap_or("ok")
            )
        })
        .collect::<Vec<_>>()
        .join(", ")
}

fn timed_out(ladder: &Ladder, attempts: Vec<Value>) -> Placed {
    Placed::Failed {
        error: json!({
            "code": "chat.place_timeout",
            "message": format!(
                "no target took the chat within --place-timeout {} s{}",
                ladder.timeout.as_secs(),
                if attempts.is_empty() { String::new() } else { format!(": {}", tried(&attempts)) }
            ),
            "retryable": true,
            "details": {"attempts": attempts},
        }),
        exit: 3,
    }
}

#[cfg(test)]
#[path = "fallback_tests.rs"]
mod tests;
