//! Human output. `--json` bypasses all of this and prints the owner's reply.

use std::fmt::Write as _;

use serde_json::Value;

fn s<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

enum Who<'a> {
    Agent(&'a str),
    User(&'a str),
    None,
}

impl<'a> Who<'a> {
    fn from_value(v: &'a Value) -> Self {
        if let Some(agent) = v.get("delegate").filter(|d| !d.is_null()) {
            return Self::Agent(s(agent, "harness"));
        }
        match v.get("assignee").filter(|a| !a.is_null()) {
            Some(a) => Self::User(s(a, "id").trim_start_matches("usr_")),
            None => Self::None,
        }
    }

    fn len(&self) -> usize {
        match self {
            Self::Agent(h) => h.len().saturating_add(1),
            Self::User(u) => u.len(),
            Self::None => 1,
        }
    }

    fn push_to(&self, out: &mut String) {
        match self {
            Self::Agent(h) => {
                out.push('@');
                out.push_str(h);
            }
            Self::User(u) => out.push_str(u),
            Self::None => out.push('-'),
        }
    }
}

fn push_padded(out: &mut String, text: &str, width: usize) {
    out.push_str(text);
    for _ in text.chars().count()..width {
        out.push(' ');
    }
}

fn priority(v: &Value) -> &'static str {
    match s(v, "priority") {
        "urgent" => "!!!",
        "high" => "!!",
        "medium" => "!",
        "low" => ".",
        _ => "",
    }
}

fn attention(v: &Value) -> &'static str {
    match s(v, "attention") {
        "needs_input" => " [needs input]",
        "failed" => " [failed]",
        "review" => " [review]",
        _ => "",
    }
}

pub fn task_list(tasks: &Value) -> String {
    let Some(rows) = tasks.as_array() else { return String::new() };
    if rows.is_empty() {
        return "No tasks.\n".to_owned();
    }
    let mut key_w = 0usize;
    let mut status_w = 0usize;
    let mut who_w = 0usize;
    for r in rows {
        key_w = key_w.max(s(r, "key").len());
        status_w = status_w.max(s(r, "status_name").len());
        who_w = who_w.max(Who::from_value(r).len());
    }
    let mut out = String::with_capacity(rows.len().saturating_mul(64));
    for r in rows {
        let key = s(r, "key");
        let status = s(r, "status_name");
        let prio = priority(r);
        let who = Who::from_value(r);
        push_padded(&mut out, key, key_w);
        out.push_str("  ");
        push_padded(&mut out, status, status_w);
        out.push_str("  ");
        push_padded(&mut out, prio, 3);
        out.push_str("  ");
        let who_start = out.len();
        who.push_to(&mut out);
        let who_chars = out.get(who_start..).map_or(0, |w| w.chars().count());
        for _ in who_chars..who_w {
            out.push(' ');
        }
        out.push_str("  ");
        out.push_str(s(r, "title"));
        out.push_str(attention(r));
        out.push('\n');
    }
    out
}

pub fn task_detail(detail: &Value) -> String {
    if detail.is_null() {
        return "Not found.\n".to_owned();
    }
    let mut out = String::with_capacity(256);
    out.push_str(s(detail, "key"));
    out.push_str("  ");
    out.push_str(s(detail, "title"));
    out.push_str("\nstatus ");
    out.push_str(s(detail, "status_name"));
    out.push_str("  priority ");
    out.push_str(s(detail, "priority"));
    out.push_str("  assignee ");
    Who::from_value(detail).push_to(&mut out);
    out.push_str(attention(detail));
    out.push('\n');
    let text = detail.pointer("/description/text").and_then(Value::as_str).unwrap_or("");
    if !text.is_empty() {
        out.push('\n');
        out.push_str(text);
        out.push('\n');
    }
    for session in detail.get("sessions").and_then(Value::as_array).into_iter().flatten() {
        let _ = write!(
            out,
            "\nagent {} ({})  {}",
            s(session.get("agent").unwrap_or(&Value::Null), "harness"),
            s(session, "id"),
            s(session, "status")
        );
        if let Some(pr) = session.pointer("/links/pr").and_then(Value::as_str) {
            out.push_str("  ");
            out.push_str(pr);
        }
        out.push('\n');
        for step in session.get("plan").and_then(Value::as_array).into_iter().flatten() {
            let mark = match s(step, "status") {
                "completed" => "x",
                "in_progress" => ">",
                _ => " ",
            };
            out.push_str("  [");
            out.push_str(mark);
            out.push_str("] ");
            out.push_str(s(step, "content"));
            out.push('\n');
        }
    }
    for comment in detail.get("comments").and_then(Value::as_array).into_iter().flatten() {
        let author = comment.get("author").map_or("", |a| s(a, "id"));
        out.push('\n');
        out.push_str(author);
        out.push_str(": ");
        out.push_str(s(comment, "body"));
        out.push('\n');
    }
    out
}

/// One line for a committed mutation: the task key or entity id.
pub fn mutation(op: &str, reply: &Value) -> String {
    let result = reply.get("result").unwrap_or(&Value::Null);
    let subject = result
        .get("key")
        .and_then(Value::as_str)
        .or_else(|| result.get("id").and_then(Value::as_str))
        .unwrap_or("");
    let replay = if reply.get("replay").and_then(Value::as_bool) == Some(true) {
        " (already done)"
    } else {
        ""
    };
    let verb = match op.rsplit('.').next().unwrap_or(op) {
        "add" => "added",
        "remove" => "removed",
        "move" => "moved",
        "claim" => "claimed",
        "attach" => "attached",
        "cancel" => "canceled",
        other if other.ends_with('e') => return format!("{subject} {other}d{replay}\n"),
        other => return format!("{subject} {other}ed{replay}\n"),
    };
    format!("{subject} {verb}{replay}\n")
}
