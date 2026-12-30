//! An acpmux permission prompt as the Feed reads it (`AcpmuxPermissionPrompt`): its digest, the
//! command a shell would read, the other input fields, the offered options and whether it is a
//! question for a person rather than a tool permission.

use crate::json::{arr_at, canonical, canonical_array, canonical_sha256, obj_at, str_at};
use crate::text::{count, cut_cow, scrub_cow, visible_cow, write_shell_quoted};
use serde::Serialize;
use serde_json::{Map, Value};
use std::borrow::Cow;
use std::collections::BTreeMap;

/// The SHA-256 of the request's sorted-key JSON: an answer goes back only to the prompt it was
/// posted for.
pub fn digest(request: &Value) -> String {
    canonical_sha256(request)
}

/// A tool input's `command` as a shell would read it: a string as is, an argv of strings
/// shell-quoted and joined, anything else as compact JSON. `None` when there is no command.
pub fn shown_command(value: Option<&Value>) -> Option<String> {
    match value? {
        Value::String(text) => Some(text.clone()),
        Value::Array(parts) => {
            if parts.iter().all(Value::is_string) {
                let cap: usize =
                    parts.iter().filter_map(Value::as_str).map(|w| w.len().saturating_add(1)).sum();
                let mut out = String::with_capacity(cap);
                for (index, part) in parts.iter().enumerate() {
                    if index > 0 {
                        out.push(' ');
                    }
                    if let Some(word) = part.as_str() {
                        write_shell_quoted(word, &mut out);
                    }
                }
                Some(out)
            } else {
                Some(canonical_array(parts))
            }
        }
        other => Some(canonical(other)),
    }
}

/// A tool input's other fields, scrubbed and cut, and whether anything was cut, scrubbed or left
/// out (an `env` is never shown).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct InputSummary {
    pub fields: BTreeMap<String, String>,
    pub truncated: bool,
}

/// How many input fields show.
pub const SHOWN_FIELDS: usize = 8;

/// The input summary of `input`, `None` when there is nothing to show and nothing was left out.
pub fn input_summary(input: &Map<String, Value>) -> Option<InputSummary> {
    let mut fields = BTreeMap::new();
    let mut truncated = false;
    let mut found_env = false;
    let mut shown: Vec<(&str, &Value)> = Vec::with_capacity(input.len());
    for (key, value) in input {
        if key.eq_ignore_ascii_case("env") {
            if !found_env {
                found_env = true;
                truncated = !value.as_object().is_some_and(Map::is_empty);
            }
            continue;
        }
        if key.as_str() == "command" {
            continue;
        }
        shown.push((key.as_str(), value));
    }
    shown.sort_unstable_by(|a, b| (a.0 != "cwd", a.0).cmp(&(b.0 != "cwd", b.0)));
    if shown.len() > SHOWN_FIELDS {
        truncated = true;
    }
    for &(key, value) in shown.iter().take(SHOWN_FIELDS) {
        let raw: Cow<'_, str> = match value.as_str() {
            Some(s) => Cow::Borrowed(s),
            None => Cow::Owned(canonical(value)),
        };
        let scrubbed = scrub_cow(&raw);
        if matches!(scrubbed, Cow::Owned(_)) && *scrubbed != *raw {
            truncated = true;
        }
        let text = visible_cow(&scrubbed);
        let (cut_text, text_cut) = cut_cow(&text, 200);
        if text_cut {
            truncated = true;
        }
        let vis_key = visible_cow(key);
        let (cut_key, key_cut) = cut_cow(&vis_key, 40);
        if matches!(vis_key, Cow::Borrowed(_)) {
            if key_cut {
                truncated = true;
            }
        } else if count(key) > 40 {
            truncated = true;
        }
        fields.insert(cut_key.into_owned(), cut_text.into_owned());
    }
    if fields.len() < shown.len().min(SHOWN_FIELDS) {
        truncated = true;
    }
    if fields.is_empty() && !truncated { None } else { Some(InputSummary { fields, truncated }) }
}

fn single_of_kind<'a>(offered: &'a [Value], kind: &str) -> Option<&'a Value> {
    let mut matches = offered.iter().filter(|option| str_at(option, "kind") == Some(kind));
    let first = matches.next()?;
    matches.next().is_none().then_some(first)
}

/// The one offered option of `allow_once` (or `reject_once`), when exactly one is offered.
pub fn once_option(allow: bool, offered: &[Value]) -> Option<String> {
    let kind = if allow { "allow_once" } else { "reject_once" };
    single_of_kind(offered, kind).and_then(|option| str_at(option, "optionId")).map(str::to_owned)
}

/// The one offered `allow_always` option.
pub fn always_option(offered: &[Value]) -> Option<String> {
    single_of_kind(offered, "allow_always")
        .and_then(|option| str_at(option, "optionId"))
        .map(str::to_owned)
}

/// The option an allow (`allow_once`) or a deny (`reject_once`, else `reject_always`) answers with.
pub fn option(allow: bool, offered: &[Value]) -> Option<String> {
    let kinds: &[&str] = if allow { &["allow_once"] } else { &["reject_once", "reject_always"] };
    kinds.iter().find_map(|kind| {
        single_of_kind(offered, kind)
            .and_then(|option| str_at(option, "optionId"))
            .map(str::to_owned)
    })
}

/// Borrowed slice of the request's offered options (avoids cloning `Vec<Value>`).
#[inline]
pub(crate) fn offered_slice(request: &Value) -> &[Value] {
    arr_at(request, "options").map_or(&[], Vec::as_slice)
}

/// The request's offered options.
pub fn offered(request: &Value) -> Vec<Value> {
    arr_at(request, "options").cloned().unwrap_or_default()
}

fn meta(request: &Value) -> Option<&Map<String, Value>> {
    request.get("toolCall").and_then(|call| obj_at(call, "_meta"))
}

/// The request's normalized question (`toolCall._meta.acpmux.question`), when it has one.
pub fn question(request: &Value) -> Option<&Value> {
    meta(request)?.get("acpmux")?.get("question")
}

/// True when the request is a question an agent asks a person, never a tool permission.
pub fn is_question(request: &Value) -> bool {
    question(request).is_some()
        || meta(request)
            .and_then(|meta| meta.get("claude"))
            .and_then(|claude| str_at(claude, "tool"))
            == Some("AskUserQuestion")
}

/// True when the request is a tool permission with both an allow and a deny to answer.
pub fn is_tool_permission(request: &Value) -> bool {
    let offered = offered_slice(request);
    !is_question(request) && option(true, offered).is_some() && option(false, offered).is_some()
}

fn clean_banner_line(raw: &str) -> Option<String> {
    let scrubbed = scrub_cow(raw);
    let vis = visible_cow(&scrubbed);
    let trimmed = vis.trim();
    if trimmed.is_empty() { None } else { Some(trimmed.to_owned()) }
}

pub(crate) fn summary_with_command(request: &Value, command: Option<&str>) -> String {
    let title =
        request.get("toolCall").and_then(|call| str_at(call, "title")).and_then(clean_banner_line);
    let cmd = command.and_then(clean_banner_line);
    match (title, cmd) {
        (Some(first), Some(second)) if first == second => cut_cow(&first, 300).0.into_owned(),
        (Some(first), Some(second)) => {
            let mut joined = String::with_capacity(first.len() + 1 + second.len());
            joined.push_str(&first);
            joined.push('\n');
            joined.push_str(&second);
            cut_cow(&joined, 300).0.into_owned()
        }
        (Some(only), None) | (None, Some(only)) => cut_cow(&only, 300).0.into_owned(),
        (None, None) => String::new(),
    }
}

/// The prompt's banner: its title and command, scrubbed and trimmed, one line when they agree.
pub fn summary(request: &Value) -> String {
    let command = shown_command(
        request
            .get("toolCall")
            .and_then(|call| call.get("rawInput"))
            .and_then(|input| input.get("command")),
    );
    summary_with_command(request, command.as_deref())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::json::sha256_hex;
    use serde_json::json;

    #[test]
    fn shown_command_quotes_an_argv() {
        assert_eq!(
            shown_command(Some(&json!(["git", "commit", "-m", "a b"]))).unwrap(),
            "git commit -m 'a b'"
        );
        assert_eq!(shown_command(Some(&json!("ls -la"))).unwrap(), "ls -la");
        assert_eq!(shown_command(Some(&json!(["a", 1]))).unwrap(), "[\"a\",1]");
        assert_eq!(
            shown_command(Some(&json!({"b": "/x", "a": 2.0}))).unwrap(),
            "{\"a\":2,\"b\":\"/x\"}"
        );
        assert_eq!(shown_command(Some(&Value::Null)).unwrap(), "null");
        assert_eq!(shown_command(None), None);
    }

    #[test]
    fn input_summary_shows_cwd_first_and_hides_env() {
        let input = json!({"command": "x", "cwd": "/r", "path": "a.txt", "env": {}});
        let summary = input_summary(input.as_object().unwrap()).unwrap();
        assert!(!summary.truncated);
        assert_eq!(summary.fields.len(), 2);
        let with_env = json!({"env": {"A": "1"}});
        assert!(input_summary(with_env.as_object().unwrap()).unwrap().truncated);
        assert_eq!(input_summary(json!({"command": "x"}).as_object().unwrap()), None);
        let many: Map<String, Value> = (0..9).map(|i| (format!("k{i}"), json!(i))).collect();
        let summary = input_summary(&many).unwrap();
        assert!(summary.truncated);
        assert_eq!(summary.fields.len(), 8);
        let secret = json!({"header": "token=abcdef123"});
        let summary = input_summary(secret.as_object().unwrap()).unwrap();
        assert!(summary.truncated);
        assert_eq!(summary.fields["header"], "token=[redacted]");
    }

    #[test]
    fn options_match_exactly_one() {
        let offered = vec![
            json!({"optionId": "yes", "kind": "allow_once"}),
            json!({"optionId": "always", "kind": "allow_always"}),
            json!({"optionId": "never", "kind": "reject_always"}),
        ];
        assert_eq!(option(true, &offered).as_deref(), Some("yes"));
        assert_eq!(option(false, &offered).as_deref(), Some("never"));
        assert_eq!(once_option(false, &offered), None);
        assert_eq!(always_option(&offered).as_deref(), Some("always"));
        let twice = vec![
            json!({"optionId": "a", "kind": "allow_once"}),
            json!({"optionId": "b", "kind": "allow_once"}),
        ];
        assert_eq!(option(true, &twice), None);
    }

    #[test]
    fn digest_is_order_free() {
        assert_eq!(digest(&json!({"a": 1, "b": [true]})), digest(&json!({"b": [true], "a": 1})));
        assert_eq!(digest(&json!({})), sha256_hex(b"{}"));
    }

    #[test]
    fn summary_joins_distinct_lines() {
        let request = json!({"toolCall": {"title": "ls", "rawInput": {"command": ["ls"]}}});
        assert_eq!(summary(&request), "ls");
        let request = json!({"toolCall": {"title": "List", "rawInput": {"command": "ls"}}});
        assert_eq!(summary(&request), "List\nls");
    }
}
