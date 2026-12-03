//! The phone's `list-workspaces` answers, smaller, and never queued twice.
//!
//! A whole `list-workspaces` answer is the Mac's every workspace, screen, pane and tab: on a
//! Mac with 291 workspaces and 872 tabs (2026-12-02) 1.23 MB, of which 449 KB were keys whose
//! value is `null` and 130 KB keys whose value is `false`. Over a relayed link (TURN, 20 to
//! 65 KB/s) that took 18 to 60 s, longer than the phone's 15 s request deadline, so the phone
//! asked again every 15 s while each answer still crossed. The answers queued behind each
//! other on the link, each a full tree, and the phone never drew its workspaces.
//!
//! Two changes on the daemon lane, both for the phone's own `list-workspaces` requests only:
//!
//! - **Trim.** Every `null` member of `data.workspaces` is dropped, and every `false` member
//!   named in [`FALSE_MEANS_ABSENT`]. The phone reads this tree with `JSONSerialization` and
//!   conditional casts (cmux-next-ios `DaemonTree.swift`): `tab["cwd"] as? String` is nil
//!   for a JSON `null` (`NSNull`) and for a missing key alike, and each key listed below is
//!   read only as `as? Bool == true` or `!= true`, so a missing key reads as `false`. A tab's
//!   `pinned` is not listed: the phone tells its `false` from its absence. On that Mac the
//!   answer went from 1.23 MB to 0.65 MB.
//! - **Supersede.** When the phone asked again for the same list (the same request but its
//!   `id`) at least [`SUPERSEDED_AFTER`] after an earlier ask whose answer has not left yet,
//!   the earlier answer is not sent: the phone gave up waiting for it (its deadline is 15 s)
//!   and reads the later one. Asks closer together than that are two waiters, and each gets
//!   its answer.
//!
//! Every other line, and every answer to another request, goes as it came.

use serde_json::Value;
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Requests remembered at once, bounded: a daemon that never answers cannot grow this past
/// it (the oldest is forgotten first).
const MAX_PENDING: usize = 64;

/// An ask this long after an identical one whose answer is still queued supersedes it. The
/// phone's `list-workspaces` deadline is 15 s; a phone that waits on received bytes instead
/// never asks again while an answer crosses, so it is never superseded.
pub const SUPERSEDED_AFTER: Duration = Duration::from_secs(12);

/// Answers shorter than this are never superseded (an `unchanged` answer, an error): little to
/// save, and only a large answer is worth finding the `id` of.
const SUPERSEDE_MIN_BYTES: usize = 64 << 10;

/// Members of a workspace, screen, pane or tab whose `false` the phone reads like a missing
/// key (each only as `as? Bool == true` / `!= true`, or not at all). Never a tab's `pinned`.
pub const FALSE_MEANS_ABSENT: &[&str] = &[
    "active",
    "browser_frames_stalled",
    "dead",
    "git_detached",
    "keep_awake",
    "marked_unread",
    "recovered",
    "supports_clear_history_key_fallback",
];

struct Ask {
    /// The request without its `id`: two asks for the same list match.
    same: String,
    at: Instant,
}

#[derive(Default)]
pub struct WorkspacesTrim {
    /// Each pending `list-workspaces` request by the JSON text of its `id`.
    pending: Mutex<HashMap<String, Ask>>,
}

impl WorkspacesTrim {
    /// A phone request line on its way to the daemon.
    pub fn observe_request(&self, line: &[u8]) {
        self.observe_request_at(line, Instant::now());
    }

    fn observe_request_at(&self, line: &[u8], at: Instant) {
        if !contains(line, b"list-workspaces") {
            return;
        }
        let Ok(mut request) = serde_json::from_slice::<Value>(line) else { return };
        if request.get("cmd").and_then(Value::as_str) != Some("list-workspaces") {
            return;
        }
        let Some(object) = request.as_object_mut() else { return };
        let Some(id) = object.remove("id") else { return };
        let same = request.to_string();
        let mut pending = self.lock();
        if pending.len() >= MAX_PENDING
            && let Some(oldest) = pending.iter().min_by_key(|(_, ask)| ask.at).map(|(id, _)| id.clone())
        {
            pending.remove(&oldest);
        }
        pending.insert(id.to_string(), Ask { same, at });
    }

    /// A daemon line on its way to the phone (`line` may end with its newline): an answer to a
    /// pending `list-workspaces` loses its `null` members and its absent-meaning `false` ones.
    pub fn reply(&self, line: Vec<u8>) -> Vec<u8> {
        if self.lock().is_empty() || !contains(&line, b"\"workspaces\"") {
            return line;
        }
        let newline = line.last() == Some(&b'\n');
        let body = if newline { &line[..line.len() - 1] } else { &line[..] };
        let Ok(mut reply) = serde_json::from_slice::<Value>(body) else { return line };
        let Some(id) = reply.get("id").map(Value::to_string) else { return line };
        if !self.lock().contains_key(&id) {
            return line;
        }
        let Some(workspaces) = reply.pointer_mut("/data/workspaces") else { return line };
        trim(workspaces);
        let Ok(mut out) = serde_json::to_vec(&reply) else { return line };
        if newline {
            out.push(b'\n');
        }
        out
    }

    /// Whether `line`, about to leave for the phone, answers a `list-workspaces` the phone has
    /// since asked again for (see the module docs). Either way the ask it answers is done.
    pub fn superseded(&self, line: &[u8]) -> bool {
        if self.lock().is_empty() {
            return false;
        }
        if line.len() < SUPERSEDE_MIN_BYTES {
            // A small answer still ends its ask.
            if let Some(id) = tail_id(line) {
                self.lock().remove(&id);
            }
            return false;
        }
        let Some(id) = tail_id(line) else { return false };
        let mut pending = self.lock();
        let Some(ask) = pending.remove(&id) else { return false };
        pending.values().any(|later| later.same == ask.same && later.at >= ask.at + SUPERSEDED_AFTER)
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<String, Ask>> {
        self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

/// `value` without its `null` members, nor the `false` ones in [`FALSE_MEANS_ABSENT`], at any
/// depth. Array items stay (a `null` item keeps its place).
pub fn trim(value: &mut Value) {
    match value {
        Value::Object(object) => {
            object.retain(|key, member| match member {
                Value::Null => false,
                Value::Bool(false) => !FALSE_MEANS_ABSENT.contains(&key.as_str()),
                _ => true,
            });
            for member in object.values_mut() {
                trim(member);
            }
        }
        Value::Array(items) => {
            for item in items {
                trim(item);
            }
        }
        _ => {}
    }
}

/// The `id` of an answer line, read from its last bytes: the daemon writes an answer's members
/// in key order (`data`, `id`, `ok`), so a large answer's `id` sits just before `,"ok":`. None
/// when the tail is not that shape (the answer is then never superseded).
fn tail_id(line: &[u8]) -> Option<String> {
    let mut end = line.len();
    while end > 0 && line[end - 1].is_ascii_whitespace() {
        end -= 1;
    }
    let tail = &line[end.saturating_sub(512)..end];
    let at = rfind(tail, b",\"id\":")? + 6;
    let rest = &tail[at..];
    let stop = rfind(rest, b",\"ok\":")?;
    let id: Value = serde_json::from_slice(&rest[..stop]).ok()?;
    matches!(id, Value::String(_) | Value::Number(_)).then(|| id.to_string())
}

fn rfind(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).rposition(|w| w == needle)
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn line(v: &Value) -> Vec<u8> {
        let mut out = serde_json::to_vec(v).unwrap();
        out.push(b'\n');
        out
    }

    /// A tab as the daemon writes it (cmux-tui `list-workspaces`, 2026-12-02): a terminal with
    /// its browser members `null` and its flags `false`.
    fn tab(surface: i64) -> Value {
        json!({
            "attention": null, "browser_engine": null, "browser_error": null,
            "browser_frames_stalled": null, "browser_owner": null, "browser_profile_id": null,
            "browser_renderer": null, "browser_source": null, "browser_status": null,
            "content_resource_id": format!("res_content_{surface:024x}"), "conversation": null,
            "cwd": "/Users/someone/code/project", "dead": false, "end": null, "favicon_url": null,
            "git_branch": null, "git_detached": false, "group": null, "host_record_version": null,
            "kind": "pty", "name": null, "notification": null, "pinned": false, "pinned_url": null,
            "program_status": null, "relaunch": null, "short_id": format!("s{surface}"),
            "size": {"cols": 120, "rows": 40}, "supports_clear_history_key_fallback": false,
            "surface": surface, "tab_resource_id": format!("res_tab_{surface:024x}"),
            "terminal_host_fallback": null, "terminal_id": format!("term_{surface:024x}"),
            "terminal_incarnation": format!("inc_{surface:016x}"),
            "terminal_resource_id": format!("res_term_{surface:024x}"), "terminal_state": "running",
            "title": "zsh", "title_activity": null, "title_text": "zsh", "url": null,
        })
    }

    fn tree(workspaces: usize, tabs_each: usize) -> Value {
        let mut surface = 0;
        let list: Vec<Value> = (0..workspaces)
            .map(|w| {
                let tabs: Vec<Value> = (0..tabs_each)
                    .map(|_| {
                        surface += 1;
                        tab(surface)
                    })
                    .collect();
                json!({
                    "key": format!("{w:08x}-0000-0000-0000-000000000000"), "name": format!("workspace {w}"),
                    "active": false, "keep_awake": false, "marked_unread": false, "pinned": false,
                    "recovered": false, "color": null,
                    "screens": [{"id": 1, "active": true, "pinned": false, "zoomed_pane": null,
                                 "layout": {"type": "leaf", "pane": 1},
                                 "panes": [{"id": 1, "active_tab": 0, "dead": false, "focused_at": null,
                                            "tab_groups": [], "tabs": tabs}]}],
                })
            })
            .collect();
        json!({"id": 7, "ok": true, "data": {"workspace_revision": 3, "registry_id": "r", "groups": [], "workspaces": list}})
    }

    #[test]
    fn the_phones_whole_list_drops_null_and_absent_meaning_false() {
        let trim = WorkspacesTrim::default();
        trim.observe_request(br#"{"id":7,"cmd":"list-workspaces","params":{"known":{}}}"#);
        let answer = tree(1, 1);
        let out: Value = serde_json::from_slice(&trim.reply(line(&answer))).unwrap();
        let ws = &out["data"]["workspaces"][0];
        assert!(ws.get("color").is_none() && ws.get("active").is_none() && ws.get("keep_awake").is_none());
        // `pinned` is read as present-or-not on a tab, so every `pinned: false` stays.
        assert_eq!(ws["pinned"], json!(false));
        let screen = &ws["screens"][0];
        assert_eq!(screen["active"], json!(true));
        assert!(screen.get("zoomed_pane").is_none());
        let pane = &screen["panes"][0];
        assert!(pane.get("dead").is_none() && pane.get("focused_at").is_none());
        assert_eq!(pane["tab_groups"], json!([]));
        let tab = &pane["tabs"][0];
        assert_eq!(tab["pinned"], json!(false));
        assert_eq!(tab["cwd"], json!("/Users/someone/code/project"));
        assert_eq!(tab["size"], json!({"cols": 120, "rows": 40}));
        for gone in
            ["dead", "git_detached", "supports_clear_history_key_fallback", "url", "conversation", "name"]
        {
            assert!(tab.get(gone).is_none(), "{gone} stayed");
        }
        // Everything outside the tree, and every non-null value, is untouched.
        assert_eq!(out["data"]["workspace_revision"], json!(3));
        assert_eq!(out["id"], json!(7));
        let mut back = answer;
        super::trim(back.pointer_mut("/data/workspaces").unwrap());
        assert_eq!(out, back);
    }

    #[test]
    fn a_true_flag_and_a_value_named_like_a_flag_stay() {
        let mut value =
            json!({"dead": true, "active": "yes", "kids": [null, {"dead": false, "x": 0, "s": ""}]});
        super::trim(&mut value);
        assert_eq!(value, json!({"dead": true, "active": "yes", "kids": [null, {"x": 0, "s": ""}]}));
    }

    #[test]
    fn other_lines_pass_byte_for_byte() {
        let trim = WorkspacesTrim::default();
        trim.observe_request(br#"{"id":"a","cmd":"list-workspaces"}"#);
        let event = line(&json!({"event": "tree-changed", "workspaces": [{"name": null}]}));
        assert_eq!(trim.reply(event.clone()), event);
        let other = line(&json!({"id": "b", "ok": true, "data": {"workspaces": [{"name": null}]}}));
        assert_eq!(trim.reply(other.clone()), other);
        // A request naming the command elsewhere is not one.
        trim.observe_request(br#"{"id":"c","cmd":"send","text":"list-workspaces"}"#);
        let sent = line(&json!({"id": "c", "ok": true, "data": {"workspaces": [{"name": null}]}}));
        assert_eq!(trim.reply(sent.clone()), sent);
    }

    /// The regression this answers: 291 workspaces, 872 tabs. The trimmed answer must stay
    /// well under the untrimmed one (on the real Mac 1.23 MB went to 0.65 MB).
    #[test]
    fn a_large_tree_shrinks_by_more_than_a_third() {
        let trim = WorkspacesTrim::default();
        trim.observe_request(br#"{"id":7,"cmd":"list-workspaces"}"#);
        let answer = line(&tree(291, 3));
        let out = trim.reply(answer.clone());
        assert!(answer.len() > 900_000, "fixture {} bytes", answer.len());
        assert!(out.len() * 100 < answer.len() * 62, "{} of {} bytes", out.len(), answer.len());
    }

    #[test]
    fn a_retry_after_the_deadline_supersedes_the_queued_answer() {
        let trim = WorkspacesTrim::default();
        let start = Instant::now();
        trim.observe_request_at(br#"{"id":1,"cmd":"list-workspaces","params":{"known":{}}}"#, start);
        trim.observe_request_at(
            br#"{"id":2,"cmd":"list-workspaces","params":{"known":{}}}"#,
            start + Duration::from_secs(15),
        );
        let first = trim.reply(line(&json!({"data": tree(60, 3)["data"], "id": 1, "ok": true})));
        let second = trim.reply(line(&json!({"data": tree(60, 3)["data"], "id": 2, "ok": true})));
        assert!(first.len() >= SUPERSEDE_MIN_BYTES);
        assert!(trim.superseded(&first), "the abandoned answer is dropped");
        assert!(!trim.superseded(&second), "the latest answer goes");
        // Each ask is done once its answer is decided.
        assert!(trim.lock().is_empty());
    }

    #[test]
    fn two_waiters_or_different_lists_each_get_their_answer() {
        let trim = WorkspacesTrim::default();
        let start = Instant::now();
        trim.observe_request_at(br#"{"id":1,"cmd":"list-workspaces"}"#, start);
        trim.observe_request_at(br#"{"id":2,"cmd":"list-workspaces"}"#, start + Duration::from_secs(2));
        trim.observe_request_at(
            br#"{"id":3,"cmd":"list-workspaces","params":{"limit":40}}"#,
            start + Duration::from_secs(30),
        );
        let first = trim.reply(line(&json!({"data": tree(60, 3)["data"], "id": 1, "ok": true})));
        assert!(!trim.superseded(&first));
        let second = trim.reply(line(&json!({"data": tree(60, 3)["data"], "id": 2, "ok": true})));
        assert!(!trim.superseded(&second));
    }

    /// A phone that reads the whole list in pages (cmux-next-ios `WholeListPages.swift`) asks
    /// `{"limit":N,"known":…}` then `{"limit":N,"after":CURSOR}` per page: each page is its
    /// own list, so a later page never supersedes an earlier one, however long apart; only a
    /// retry of the very same page does.
    #[test]
    fn pages_with_different_cursors_are_never_the_same_request() {
        let trim = WorkspacesTrim::default();
        let start = Instant::now();
        let ask = |id: u32, params: &str, after: u64| {
            let line = format!(r#"{{"id":{id},"cmd":"list-workspaces","params":{params}}}"#);
            trim.observe_request_at(line.as_bytes(), start + Duration::from_secs(after));
        };
        ask(1, r#"{"limit":40,"known":{}}"#, 0);
        ask(2, r#"{"limit":40,"after":"ws-0040"}"#, 20);
        ask(3, r#"{"limit":40,"after":"ws-0080"}"#, 40);
        let answer = |id: u32| line(&json!({"data": tree(60, 3)["data"], "id": id, "ok": true}));
        assert!(!trim.superseded(&answer(1)), "the first page is not the second");
        assert!(!trim.superseded(&answer(2)), "the second page is not the third");
        assert!(!trim.superseded(&answer(3)));
        // The same page asked again after the deadline does supersede its queued answer.
        ask(4, r#"{"limit":40,"after":"ws-0040"}"#, 60);
        ask(5, r#"{"limit":40,"after":"ws-0040"}"#, 80);
        assert!(trim.superseded(&answer(4)));
        assert!(!trim.superseded(&answer(5)));
        assert!(trim.lock().is_empty());
    }

    #[test]
    fn a_small_answer_is_never_superseded_and_ends_its_ask() {
        let trim = WorkspacesTrim::default();
        let start = Instant::now();
        trim.observe_request_at(br#"{"id":1,"cmd":"list-workspaces"}"#, start);
        trim.observe_request_at(br#"{"id":2,"cmd":"list-workspaces"}"#, start + Duration::from_secs(20));
        let unchanged = line(&json!({"data": {"unchanged": true}, "id": 1, "ok": true}));
        assert!(!trim.superseded(&unchanged));
        assert_eq!(trim.lock().len(), 1);
    }

    #[test]
    fn the_id_is_read_from_the_tail_only_in_the_daemons_shape() {
        assert_eq!(tail_id(br#"{"data":{"id":9},"id":"x-1","ok":true}"#), Some("\"x-1\"".into()));
        assert_eq!(tail_id(b"{\"data\":{},\"id\":42,\"ok\":false}\n"), Some("42".into()));
        assert_eq!(tail_id(br#"{"id":42,"ok":true,"data":{}}"#), None);
        assert_eq!(tail_id(b"plain terminal bytes"), None);
    }

    /// The phone-side suite (cmux-next-ios `TrimmedWorkspaceListTests.swift`) trims with its
    /// own copy of [`FALSE_MEANS_ABSENT`] to prove `DaemonTree` reads a trimmed answer like a
    /// whole one; the copy must be exactly this list, or that proof is of another rule.
    #[test]
    fn the_phone_suite_trims_with_this_exact_list() {
        let swift = include_str!(
            "../../../../CmuxMobileKit/Tests/CmuxMobileLiveTests/TrimmedWorkspaceListTests.swift"
        );
        let start = swift.find("falseMeansAbsent: Set<String> = [").expect("the suite's list");
        let body = &swift[start..];
        let body = &body[body.find('[').unwrap() + 1..body.find(']').unwrap()];
        let mut theirs: Vec<&str> = body
            .split(',')
            .map(|name| name.trim().trim_matches('"'))
            .filter(|name| !name.is_empty())
            .collect();
        theirs.sort_unstable();
        let mut ours = FALSE_MEANS_ABSENT.to_vec();
        ours.sort_unstable();
        assert_eq!(theirs, ours);
    }

    #[test]
    fn pending_asks_stay_bounded() {
        let trim = WorkspacesTrim::default();
        for id in 0..(MAX_PENDING + 10) {
            trim.observe_request(format!(r#"{{"id":{id},"cmd":"list-workspaces"}}"#).as_bytes());
        }
        assert_eq!(trim.lock().len(), MAX_PENDING);
    }
}
