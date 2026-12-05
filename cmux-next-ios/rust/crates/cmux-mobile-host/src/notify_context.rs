//! What a push is about, for the phone's banner and long look (`NotifyContext`,
//! PROTOCOL.md "Sealed push context"): the command an approval runs, the file it
//! edits, the agent's last message, the error, and the tab's folder and branch.
//!
//! Sealed only: `sealed_notify::clear_body` takes it out of every body the backend
//! or APNs can read, so it reaches only phones that open boxes. Every text is
//! redacted (`notify_redact`) and cleaned line by line here, before it is sealed.

use cmux_mobile_link::api::{NotifyContext, NotifyEvent, NotifyQuestion};
use serde_json::Value;

use crate::notify::label;
use crate::notify_content::Place;

/// At most this many lines of a detail travel.
pub const DETAIL_LINES: usize = 6;
/// At most this many characters of a detail travel (the box's `fit` keeps them).
pub const DETAIL_CHARS: usize = 600;
/// A reason (an approval's description) is one line of at most this many characters.
pub const REASON_CHARS: usize = 200;
/// A tool's name, at most.
pub const TOOL_CHARS: usize = 40;

/// `text` as a detail: secrets redacted, each line cleaned (`label`), empty lines left
/// out, at most [`DETAIL_LINES`] lines and [`DETAIL_CHARS`] characters; a cut ends with
/// "…". None when nothing is left.
pub fn detail_text(text: &str) -> Option<String> {
    let redacted = crate::notify_redact::redact(text);
    let lines: Vec<String> =
        redacted.lines().map(|l| label(l, DETAIL_CHARS)).filter(|l| !l.is_empty()).collect();
    let more = lines.len() > DETAIL_LINES;
    let mut out = String::new();
    for line in lines.into_iter().take(DETAIL_LINES) {
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(&line);
    }
    let mut cut = more;
    if out.chars().count() > DETAIL_CHARS {
        out = out.chars().take(DETAIL_CHARS.saturating_sub(1)).collect();
        cut = true;
    }
    if out.trim().is_empty() {
        return None;
    }
    if cut && !out.ends_with('…') {
        out.truncate(out.trim_end().len());
        out.push('…');
    }
    Some(out)
}

/// An agent's Markdown (a last message, a plan) as a detail: its lines of words
/// (`cmux_message_preview::lines`: no Markdown syntax, a table by its titles).
pub fn markdown_detail(markdown: &str) -> Option<String> {
    let lines = cmux_message_preview::lines(markdown, &cmux_message_preview::Words::english());
    detail_text(&lines.join("\n"))
}

/// A path as the phone shows it: never a whole absolute or home path, only its last
/// three parts (`/Users/me/src/app/main.rs` is `src/app/main.rs`).
pub fn short_path(path: &str) -> Option<String> {
    let path = path.trim();
    let absolute = path.starts_with('/') || path.starts_with("~/");
    let shown = if absolute {
        let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty() && *p != "~").collect();
        parts[parts.len().saturating_sub(3)..].join("/")
    } else {
        path.to_owned()
    };
    detail_text(&shown)
}

/// What a tool named by a terminal agent's hook does.
pub fn tool_action(tool: &str) -> &'static str {
    match tool.trim().to_ascii_lowercase().as_str() {
        "bash" | "shell" | "exec_command" | "local_shell" | "execute" => "command",
        "edit" | "write" | "multiedit" | "notebookedit" | "apply_patch" => "edit",
        "read" => "read",
        "webfetch" | "fetch" => "fetch",
        "grep" | "glob" | "websearch" | "search" => "search",
        "exitplanmode" => "plan",
        _ => "tool",
    }
}

/// What an ACP tool call does, from its `kind` (and its title for `think`).
fn acp_action(kind: Option<&str>, title: &str, tool: Option<&str>) -> &'static str {
    match kind {
        Some("execute") => "command",
        Some("edit" | "delete" | "move") => "edit",
        Some("read") => "read",
        Some("fetch") => "fetch",
        Some("search") => "search",
        Some("think") if title.to_ascii_lowercase().contains("plan") => "plan",
        _ => tool.map(tool_action).unwrap_or("tool"),
    }
}

/// A raw input's command: a string, or an argv (`["bash", "-lc", "cmd"]` is `cmd`).
fn command_text(command: &Value) -> Option<String> {
    match command {
        Value::String(text) => Some(text.clone()),
        Value::Array(argv) => {
            let words: Vec<&str> = argv.iter().filter_map(Value::as_str).collect();
            match words.as_slice() {
                [shell, flag, script] if shell.ends_with("sh") && flag.starts_with('-') => {
                    Some((*script).to_owned())
                }
                _ => Some(words.join(" ")).filter(|w| !w.is_empty()),
            }
        }
        _ => None,
    }
}

/// The context of an acpmux permission request (`_acpmux/permission_pending` `request`).
pub fn permission(request: &Value) -> NotifyContext {
    let call = request.get("toolCall").unwrap_or(&Value::Null);
    let raw = call.get("rawInput").unwrap_or(&Value::Null);
    let title = call.get("title").and_then(Value::as_str).unwrap_or_default();
    let tool = call
        .pointer("/_meta/claudeCode/toolName")
        .and_then(Value::as_str)
        .map(|t| label(t, TOOL_CHARS))
        .filter(|t| !t.is_empty());
    let text = |key: &str| raw.get(key).and_then(Value::as_str).filter(|t| !t.trim().is_empty());
    let detail = raw
        .get("command")
        .and_then(command_text)
        .and_then(|c| detail_text(&c))
        .or_else(|| ["file_path", "path", "notebook_path"].iter().find_map(|k| text(k)).and_then(short_path))
        .or_else(|| text("url").and_then(detail_text))
        .or_else(|| text("pattern").and_then(detail_text))
        .or_else(|| detail_text(title));
    let action = match acp_action(call.get("kind").and_then(Value::as_str), title, tool.as_deref()) {
        // No kind and no tool name, but a command to run: a command.
        "tool" if raw.get("command").is_some_and(|c| !c.is_null()) => "command",
        action => action,
    };
    NotifyContext {
        action: Some(action.into()),
        detail,
        reason: text("description")
            .map(|d| crate::notify::text_label(d, REASON_CHARS))
            .filter(|d| !d.is_empty()),
        tool,
        ..NotifyContext::default()
    }
}

/// The context of a question: what it asks first.
pub fn question(questions: &[NotifyQuestion]) -> NotifyContext {
    NotifyContext {
        action: Some("question".into()),
        detail: questions.first().and_then(|q| detail_text(&q.question)),
        ..NotifyContext::default()
    }
}

/// A finished turn: the agent's last message (Markdown).
pub fn finished(message: Option<&str>) -> NotifyContext {
    NotifyContext {
        action: Some("finished".into()),
        detail: message.and_then(markdown_detail),
        ..NotifyContext::default()
    }
}

/// A failed turn: its error.
pub fn error(text: Option<&str>) -> NotifyContext {
    NotifyContext {
        action: Some("error".into()),
        detail: text.and_then(markdown_detail),
        ..NotifyContext::default()
    }
}

/// A terminal agent's approval text (cmux-tui `agent_hooks::approval_text`): the tool on
/// the first line, then a fenced command, or `Tool: `target`` on one line, then the
/// agent's description. `(tool, detail, reason)`.
pub fn approval(message: &str) -> (Option<String>, Option<String>, Option<String>) {
    let message = message.replace("\r\n", "\n");
    let mut lines = message.lines();
    let first = lines.next().unwrap_or_default().trim();
    let rest: Vec<&str> = lines.collect();
    let (tool, target) = match first.split_once(": `") {
        Some((tool, target)) => (tool, Some(target.trim_end_matches('`'))),
        None => (first, None),
    };
    let tool = Some(label(tool, TOOL_CHARS)).filter(|t| !t.is_empty());
    let mut detail = target
        .and_then(|t| if t.starts_with('/') || t.starts_with("~/") { short_path(t) } else { detail_text(t) });
    let mut reason_lines: Vec<&str> = Vec::new();
    let mut index = 0;
    while index < rest.len() {
        let line = rest[index].trim();
        if detail.is_none() && line.starts_with("```") {
            let fence: String = line.chars().take_while(|c| *c == '`').collect();
            let mut body: Vec<&str> = Vec::new();
            index += 1;
            while index < rest.len() && rest[index].trim() != fence {
                body.push(rest[index]);
                index += 1;
            }
            detail = detail_text(&body.join("\n"));
        } else if !line.is_empty() {
            reason_lines.push(line);
        }
        index += 1;
    }
    let reason =
        Some(crate::notify::text_label(&reason_lines.join(" "), REASON_CHARS)).filter(|r| !r.is_empty());
    (tool, detail, reason)
}

/// A terminal agent's permission from its hook notification: the daemon's `message`
/// (the approval text) when there is one, else the tool its body names.
pub fn terminal_permission(message: Option<&str>, body_tool: &str) -> NotifyContext {
    let (tool, detail, reason) = message.map(approval).unwrap_or_default();
    let tool = tool.or_else(|| Some(label(body_tool, TOOL_CHARS)).filter(|t| !t.is_empty()));
    NotifyContext {
        action: Some(tool.as_deref().map(tool_action).unwrap_or("tool").into()),
        detail,
        tool,
        reason,
        ..NotifyContext::default()
    }
}

/// `context` with the tab's folder and branch; None when it says nothing.
pub fn located(mut context: NotifyContext, place: Option<&Place>) -> Option<NotifyContext> {
    if let Some(place) = place {
        context.folder = place.folder.clone();
        context.branch = place.branch.clone();
    }
    context.filled()
}

/// Puts `context` on `event`, keeping the folder and branch it already has.
pub fn add(event: &mut NotifyEvent, mut context: NotifyContext) {
    if let Some(base) = event.context.take() {
        context.folder = base.folder;
        context.branch = base.branch;
    }
    event.context = context.filled();
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_detail_keeps_lines_and_redacts() {
        let text = "curl -H 'Authorization: Bearer abc.def.ghi' https://x\n\n  export KEY=sk-live1234567890abcdef1234  \n";
        let detail = detail_text(text).unwrap();
        assert!(!detail.contains("sk-live1234567890abcdef1234"), "{detail}");
        assert!(detail.contains("[redacted]"), "{detail}");
        assert_eq!(detail.lines().count(), 2, "{detail}");
        assert!(detail_text(" \n \n").is_none());
    }

    #[test]
    fn a_long_detail_is_cut_with_a_sign() {
        let many: Vec<String> = (1..=10).map(|i| format!("line {i}")).collect();
        let detail = detail_text(&many.join("\n")).unwrap();
        assert_eq!(detail.lines().count(), DETAIL_LINES);
        assert!(detail.ends_with('…'), "{detail}");
        let long = "x ".repeat(DETAIL_CHARS);
        let detail = detail_text(&long).unwrap();
        assert!(detail.chars().count() <= DETAIL_CHARS, "{}", detail.chars().count());
        assert!(detail.ends_with('…'));
    }

    #[test]
    fn a_path_never_shows_the_home() {
        assert_eq!(short_path("/Users/me/src/app/Sources/main.rs").as_deref(), Some("app/Sources/main.rs"));
        assert_eq!(short_path("~/notes/today.md").as_deref(), Some("notes/today.md"));
        assert_eq!(short_path("src/lib.rs").as_deref(), Some("src/lib.rs"));
    }

    #[test]
    fn an_acp_permission_says_its_command_tool_and_reason() {
        let request = json!({"toolCall": {
            "kind": "execute", "title": "`npm run migrate`",
            "rawInput": {"command": "npm run migrate -- --env staging", "description": "Run the staging migration"},
            "_meta": {"claudeCode": {"toolName": "Bash"}}}});
        assert_eq!(
            permission(&request),
            NotifyContext {
                action: Some("command".into()),
                detail: Some("npm run migrate -- --env staging".into()),
                tool: Some("Bash".into()),
                reason: Some("Run the staging migration".into()),
                ..NotifyContext::default()
            }
        );
        let edit = json!({"toolCall": {"kind": "edit", "title": "Edit main.rs",
            "rawInput": {"file_path": "/Users/me/src/app/src/main.rs"}}});
        let context = permission(&edit);
        assert_eq!(context.action.as_deref(), Some("edit"));
        assert_eq!(context.detail.as_deref(), Some("app/src/main.rs"));
        let codex = json!({"toolCall": {"kind": "execute", "title": "shell",
            "rawInput": {"command": ["bash", "-lc", "cargo test -p api"]}}});
        assert_eq!(permission(&codex).detail.as_deref(), Some("cargo test -p api"));
        let plan = json!({"toolCall": {"kind": "think", "title": "Ready to code? Here is the plan"}});
        assert_eq!(permission(&plan).action.as_deref(), Some("plan"));
        let fetch = json!({"toolCall": {"kind": "fetch", "title": "Fetch", "rawInput": {"url": "https://docs.rs/x"}}});
        assert_eq!(permission(&fetch).detail.as_deref(), Some("https://docs.rs/x"));
    }

    #[test]
    fn a_secret_in_a_command_is_redacted() {
        let request = json!({"toolCall": {"kind": "execute", "title": "curl",
            "rawInput": {"command": "OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwxyz0123 ./run.sh"}}});
        let detail = permission(&request).detail.unwrap();
        assert!(!detail.contains("sk-proj-abcdefghijklmnopqrstuvwxyz0123"), "{detail}");
        assert!(detail.contains("[redacted]"), "{detail}");
    }

    #[test]
    fn a_terminal_approval_reads_like_the_daemon_writes_it() {
        let fenced = "Bash\n\n```\ngit push --force-with-lease origin main\n```\n\nPush the rebased branch";
        assert_eq!(
            approval(fenced),
            (
                Some("Bash".into()),
                Some("git push --force-with-lease origin main".into()),
                Some("Push the rebased branch".into())
            )
        );
        let target = "Edit: `/Users/me/src/app/SealedPush.swift`";
        assert_eq!(approval(target), (Some("Edit".into()), Some("src/app/SealedPush.swift".into()), None));
        let backticks = "Bash\n\n````\necho ```hi```\n````";
        assert_eq!(approval(backticks).1.as_deref(), Some("echo ```hi```"));
        let context = terminal_permission(Some(fenced), "Bash");
        assert_eq!(context.action.as_deref(), Some("command"));
        let bare = terminal_permission(None, "WebFetch");
        assert_eq!(
            (bare.action.as_deref(), bare.tool.as_deref(), bare.detail),
            (Some("fetch"), Some("WebFetch"), None)
        );
    }

    #[test]
    fn a_finished_turn_says_its_last_message_without_markdown() {
        let context = finished(Some("**Done.** Fixed the [auth tests](https://x/1).\n\n- 48 pass"));
        assert_eq!(context.action.as_deref(), Some("finished"));
        let detail = context.detail.unwrap();
        assert!(detail.starts_with("Done. Fixed the auth tests."), "{detail}");
        assert!(!detail.contains("**") && !detail.contains("](https"), "{detail}");
    }

    #[test]
    fn the_place_adds_folder_and_branch_and_an_empty_context_is_none() {
        let place = Place { folder: Some("api".into()), branch: Some("main".into()), ..Place::default() };
        let located = located(NotifyContext::default(), Some(&place)).unwrap();
        assert_eq!((located.folder.as_deref(), located.branch.as_deref()), (Some("api"), Some("main")));
        assert!(super::located(NotifyContext::default(), None).is_none());
        let mut event = NotifyEvent { context: Some(located), ..NotifyEvent::default() };
        add(&mut event, error(Some("boom")));
        let context = event.context.unwrap();
        assert_eq!((context.action.as_deref(), context.folder.as_deref()), (Some("error"), Some("api")));
    }
}
