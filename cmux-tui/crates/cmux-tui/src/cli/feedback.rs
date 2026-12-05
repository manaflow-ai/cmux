//! `cmux feedback "<title>"`: send a bug report, a feature request or other
//! feedback to the cmux team.
//!
//! Privacy (docs/privacy.md, "Feedback"): the report is only what the person
//! (or the agent working for them) wrote, plus the cmux version, the OS and CPU
//! type, and the coding agent's name read from the environment. No files, no
//! terminal output, no user name, no machine id. The home folder in the text
//! becomes `~`. The CLI prints the whole report and sends it only after a yes:
//! a person at a terminal is asked; a coding agent, or a command with no
//! terminal, sends only with `--yes`, so the agent has to get the person's yes
//! first. Text with control characters is refused, so the preview on screen is
//! the text that is sent. The report goes to cmux.com, which keeps the caller's
//! IP address to itself.

use std::io::{BufRead, IsTerminal as _, Read as _, Write as _};
use std::time::Duration;

use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode, UsageError};
use crate::localization::FeedbackMessages;

/// Where reports go; `CMUX_FEEDBACK_URL` names another endpoint (https, or a
/// loopback http server for tests).
const DEFAULT_URL: &str = "https://cmux.com/api/feedback";
const URL_ENV: &str = "CMUX_FEEDBACK_URL";
const TIMEOUT: Duration = Duration::from_secs(20);
/// Lengths in UTF-16 units, as cmux.com counts them.
const TITLE_MIN: usize = 8;
const TITLE_MAX: usize = 200;
const BODY_MAX: usize = 20_000;
const EMAIL_MAX: usize = 320;

/// Exit codes (`cmux feedback --help`).
const EXIT_NOT_SENT: i32 = 1;
const EXIT_USAGE: i32 = 2;
const EXIT_SERVICE: i32 = 3;

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Invocation {
    Help,
    Send(Draft),
}

#[derive(Debug, PartialEq, Eq)]
pub(super) struct Draft {
    title: String,
    body: Body,
    kind: &'static str,
    email: Option<String>,
    yes: bool,
}

#[derive(Debug, PartialEq, Eq)]
enum Body {
    Text(String),
    Stdin,
}

/// What is sent, exactly as the preview shows it.
#[derive(Debug, PartialEq, Eq)]
struct Report {
    title: String,
    body: String,
    kind: &'static str,
    email: Option<String>,
    version: &'static str,
    os: &'static str,
    arch: &'static str,
    agent: Option<&'static str>,
}

impl Report {
    fn to_json(&self) -> Value {
        let mut meta = json!({ "cliVersion": self.version, "os": self.os, "arch": self.arch });
        if let Some(agent) = self.agent {
            meta["agent"] = json!(agent);
        }
        let mut value = json!({
            "title": self.title,
            "body": self.body,
            "type": self.kind,
            "meta": meta,
        });
        if let Some(email) = &self.email {
            value["email"] = json!(email);
        }
        value
    }
}

/// `cmux feedback …`. `None` for any other command.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let (first, rest) = command_args.split_first()?;
    if first != "feedback" {
        return None;
    }
    Some(match parse(rest) {
        Ok(invocation) => run(&global, invocation),
        Err(error) => usage_failure(&error.to_string(), global.output),
    })
}

fn usage_failure(message: &str, output: OutputMode) -> i32 {
    super::app::failure("usage.invalid", &format!("cmux feedback: {message}"), output, EXIT_USAGE)
}

pub(super) fn parse(rest: &[String]) -> Result<Invocation, UsageError> {
    let messages = &crate::localization::catalog().feedback;
    let flags = rest.iter().take_while(|arg| *arg != "--");
    if rest.is_empty() || flags.into_iter().any(|arg| arg == "--help" || arg == "-h") {
        return Ok(Invocation::Help);
    }
    let mut words = Vec::new();
    let mut body = Body::Text(String::new());
    let mut kind = "feedback";
    let mut email = None;
    let mut yes = false;
    let mut args = rest.iter();
    let mut positional_only = false;
    while let Some(arg) = args.next() {
        if positional_only || !arg.starts_with('-') || arg == "-" {
            words.push(arg.as_str());
            continue;
        }
        let mut value = || {
            args.next()
                .cloned()
                .ok_or_else(|| UsageError::new(messages.missing_value.replace("{flag}", arg)))
        };
        match arg.as_str() {
            "--" => positional_only = true,
            "--body" => {
                let text = value()?;
                body = if text == "-" { Body::Stdin } else { Body::Text(text) };
            }
            "--type" => {
                let text = value()?;
                kind = match text.as_str() {
                    "bug" => "bug",
                    "feature" | "feature_request" | "feature-request" => "feature_request",
                    "feedback" => "feedback",
                    _ => {
                        return Err(UsageError::new(
                            messages.unknown_type.replace("{value}", &text),
                        ));
                    }
                };
            }
            "--email" => {
                let text = value()?.trim().to_owned();
                if !plausible_email(&text) {
                    return Err(UsageError::new(messages.bad_email));
                }
                email = Some(text);
            }
            // Only the long form: a short `-y` in an unquoted title would send unasked.
            "--yes" => yes = true,
            _ => return Err(UsageError::new(messages.unknown_flag.replace("{flag}", arg))),
        }
    }
    // One quoted title: loose words could hide a flag (`cmux feedback npm init --yes hangs`).
    let [title] = words.as_slice() else {
        return Err(UsageError::new(if words.is_empty() {
            messages.title_length.replace("{count}", "0")
        } else {
            messages.quote_title.to_owned()
        }));
    };
    let title = title.trim().to_owned();
    check_title(&title, messages)?;
    if let Body::Text(text) = &body {
        check_body(text, messages)?;
    }
    Ok(Invocation::Send(Draft { title, body, kind, email, yes }))
}

/// A character that changes what a terminal shows: control characters
/// (`allow_lines` keeps `\n` and `\t`) and bidirectional overrides.
fn hides_text(text: &str, allow_lines: bool) -> bool {
    text.chars().any(|c| {
        (c.is_control() && !(allow_lines && (c == '\n' || c == '\t')))
            || matches!(c, '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
    })
}

fn check_title(title: &str, messages: &FeedbackMessages) -> Result<(), UsageError> {
    if hides_text(title, false) {
        return Err(UsageError::new(messages.title_control));
    }
    let count = title.encode_utf16().count();
    if !(TITLE_MIN..=TITLE_MAX).contains(&count) {
        return Err(UsageError::new(messages.title_length.replace("{count}", &count.to_string())));
    }
    Ok(())
}

fn check_body(body: &str, messages: &FeedbackMessages) -> Result<(), UsageError> {
    if hides_text(body, true) {
        return Err(UsageError::new(messages.body_control));
    }
    let count = body.encode_utf16().count();
    if count > BODY_MAX {
        return Err(UsageError::new(messages.body_length.replace("{count}", &count.to_string())));
    }
    Ok(())
}

/// One `@`, a dot in the domain, no spaces: enough to catch a mistyped flag value.
fn plausible_email(text: &str) -> bool {
    let Some((local, domain)) = text.split_once('@') else { return false };
    text.len() <= EMAIL_MAX
        && !local.is_empty()
        && !domain.contains('@')
        && domain.contains('.')
        && !domain.starts_with('.')
        && !domain.ends_with('.')
        && !text.chars().any(char::is_whitespace)
}

/// The coding agent running this command, from the variables each one sets
/// for the commands it runs (not ones a person keeps set, like `CODEX_HOME`).
fn detect_agent() -> Option<&'static str> {
    let set = |name: &str| std::env::var_os(name).is_some_and(|value| !value.is_empty());
    if set("CLAUDECODE") {
        Some("claude-code")
    } else if set("CODEX_SANDBOX") || set("CODEX_THREAD_ID") {
        Some("codex")
    } else if set("CURSOR_TRACE_ID") {
        Some("cursor")
    } else if set("GEMINI_CLI") {
        Some("gemini")
    } else {
        None
    }
}

/// `text` with the home folder written as `~` where it is a whole path part
/// (`/Users/al/x` -> `~/x`, never `/Users/alice` -> `~ice`).
fn without_home(text: &str, home: Option<&str>) -> String {
    let Some(home) = home.map(|home| home.trim_end_matches('/')).filter(|home| home.len() > 1)
    else {
        return text.to_owned();
    };
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find(home) {
        let after = &rest[at + home.len()..];
        let ends_part =
            after.chars().next().is_none_or(|c| !(c.is_alphanumeric() || "._-".contains(c)));
        out.push_str(&rest[..at]);
        out.push_str(if ends_part { "~" } else { home });
        rest = after;
    }
    out.push_str(rest);
    out
}

pub(super) fn run(global: &GlobalArgs, invocation: Invocation) -> i32 {
    let messages = &crate::localization::catalog().feedback;
    let draft = match invocation {
        Invocation::Help => {
            let mut stdout = std::io::stdout().lock();
            let _ = stdout.write_all(messages.usage.as_bytes());
            let _ = stdout.flush();
            return 0;
        }
        Invocation::Send(draft) => draft,
    };
    let url = match endpoint() {
        Ok(url) => url,
        Err(()) => return usage_failure(messages.bad_url, global.output),
    };
    let body_from_stdin = draft.body == Body::Stdin;
    let body = match draft.body {
        Body::Text(text) => text,
        Body::Stdin => {
            if std::io::stdin().is_terminal() {
                eprintln!("{}", messages.body_stdin_hint);
            }
            let mut text = String::new();
            if let Err(error) = std::io::stdin().read_to_string(&mut text) {
                let message = messages.stdin_error.replace("{error}", &error.to_string());
                return usage_failure(&message, global.output);
            }
            text
        }
    };
    let home = std::env::var("HOME").ok();
    let report = Report {
        title: without_home(&draft.title, home.as_deref()),
        body: without_home(body.trim(), home.as_deref()),
        kind: draft.kind,
        email: draft.email,
        version: env!("CARGO_PKG_VERSION"),
        os: std::env::consts::OS,
        arch: std::env::consts::ARCH,
        agent: detect_agent(),
    };
    // Checked as sent: `~` can shorten a title, and a body from stdin is new here.
    if let Err(error) =
        check_title(&report.title, messages).and_then(|()| check_body(&report.body, messages))
    {
        return usage_failure(&error.to_string(), global.output);
    }

    if !draft.yes {
        let preview = preview_text(&report, &url, messages);
        // A coding agent may run in a pseudo-terminal: never ask it, it would answer itself.
        let answer =
            if report.agent.is_some() { None } else { ask(&preview, messages, body_from_stdin) };
        match answer {
            Some(true) => {}
            Some(false) => {
                return refuse("feedback.declined", messages.declined, &report, global.output);
            }
            None => {
                if global.output == OutputMode::Human {
                    eprint!("{preview}");
                }
                return refuse(
                    "feedback.not_confirmed",
                    messages.needs_confirmation,
                    &report,
                    global.output,
                );
            }
        }
    }
    send(&report, &url, global.output, messages)
}

/// Columns a label takes on a terminal: CJK and other wide characters take two.
fn columns(text: &str) -> usize {
    text.chars().map(|c| if (c as u32) >= 0x1100 { 2 } else { 1 }).sum()
}

/// The whole report as the person sees it before it is sent.
fn preview_text(report: &Report, url: &str, messages: &FeedbackMessages) -> String {
    let rows = [
        (messages.field_to, url.to_owned()),
        (messages.field_type, report.kind.to_owned()),
        (messages.field_title, report.title.clone()),
        (messages.field_email, report.email.clone().unwrap_or_else(|| messages.none.to_owned())),
        (messages.field_version, format!("cmux {}", report.version)),
        (messages.field_system, format!("{} {}", report.os, report.arch)),
        (messages.field_agent, report.agent.unwrap_or(messages.none).to_owned()),
    ];
    let width = rows.iter().map(|(label, _)| columns(label)).max().unwrap_or(0);
    let pad = |label: &str| " ".repeat(width - columns(label));
    let mut text = format!("{}\n\n", messages.preview_heading);
    for (label, value) in rows {
        text.push_str(&format!("  {label}{}  {value}\n", pad(label)));
    }
    if report.body.is_empty() {
        text.push_str(&format!("  {}  {}\n", messages.field_body, messages.none));
    } else {
        text.push_str(&format!("  {}:\n", messages.field_body));
        for line in report.body.lines() {
            text.push_str(&format!("    {line}\n"));
        }
    }
    text.push('\n');
    text
}

/// Asks on the terminal. `None` when there is no terminal to ask on: the
/// caller then sends nothing.
fn ask(preview: &str, messages: &FeedbackMessages, body_from_stdin: bool) -> Option<bool> {
    if !std::io::stderr().is_terminal() {
        return None;
    }
    let answer = if body_from_stdin || !std::io::stdin().is_terminal() {
        // stdin held the body (or is not a terminal): ask on the controlling terminal.
        let tty = std::fs::File::open("/dev/tty").ok()?;
        prompt(preview, messages, std::io::BufReader::new(tty))?
    } else {
        prompt(preview, messages, std::io::stdin().lock())?
    };
    let answer = answer.trim().to_lowercase();
    Some(matches!(answer.as_str(), "y" | "yes" | "はい"))
}

fn prompt(preview: &str, messages: &FeedbackMessages, mut input: impl BufRead) -> Option<String> {
    let mut stderr = std::io::stderr().lock();
    stderr.write_all(preview.as_bytes()).ok()?;
    stderr.write_all(messages.confirm_prompt.as_bytes()).ok()?;
    stderr.flush().ok()?;
    drop(stderr);
    let mut line = String::new();
    input.read_line(&mut line).ok()?;
    Some(line)
}

/// Nothing was sent: exit 1, with the report in the JSON error's details so an
/// agent can show the person what it would send.
fn refuse(code: &str, message: &str, report: &Report, output: OutputMode) -> i32 {
    let error = json!({
        "code": code,
        "message": message,
        "details": { "sent": false, "report": report.to_json() },
        "retryable": false,
    });
    super::wire::print_local_error(&error, output, EXIT_NOT_SENT)
}

/// `CMUX_FEEDBACK_URL` or cmux.com. Another endpoint must be https, or http to
/// a loopback address (a test server).
fn endpoint() -> Result<String, ()> {
    let Some(url) = std::env::var(URL_ENV)
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
    else {
        return Ok(DEFAULT_URL.to_owned());
    };
    let parsed = reqwest::Url::parse(&url).map_err(|_| ())?;
    let loopback = match parsed.host() {
        Some(url::Host::Domain(name)) => name == "localhost",
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        None => return Err(()),
    };
    match parsed.scheme() {
        "https" => {}
        "http" if loopback => {}
        _ => return Err(()),
    }
    // The person named this endpoint.
    cmux_egress::allow_named(&url);
    Ok(url)
}

fn send(report: &Report, url: &str, output: OutputMode, messages: &FeedbackMessages) -> i32 {
    let service_error = |detail: String| {
        let message = messages.failed.replace("{detail}", &detail);
        let error = json!({
            "code": "feedback.unavailable",
            "message": message,
            "details": {},
            "retryable": true,
        });
        super::wire::print_local_error(&error, output, EXIT_SERVICE)
    };
    let (status, text) = match post(url, &report.to_json()) {
        Ok(answer) => answer,
        Err(error) => return service_error(error),
    };
    let answer: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
    if (200..300).contains(&status) {
        let id = answer.get("id").and_then(Value::as_str).filter(|id| !id.is_empty());
        let similar = answer.get("similarCount").and_then(Value::as_u64).unwrap_or(0);
        let shown = match output {
            OutputMode::Human => {
                let mut line = match id {
                    Some(id) => messages.sent.replace("{id}", id),
                    None => messages.sent_no_id.to_owned(),
                };
                if similar > 0 {
                    line.push(' ');
                    line.push_str(&messages.sent_similar.replace("{count}", &similar.to_string()));
                }
                json!(line)
            }
            _ => json!({ "sent": true, "id": id, "similarCount": similar }),
        };
        // Sent: exit 0 even when stdout is gone, so nobody sends it twice.
        let _ = super::wire::print_local_success(&shown, output);
        return 0;
    }
    let code = answer.get("error").and_then(Value::as_str).unwrap_or_default();
    let server_message = answer.get("message").and_then(Value::as_str).unwrap_or(code);
    match (status, code) {
        (400, "possible_secret") => {
            let error = json!({
                "code": "feedback.possible_secret",
                "message": messages.possible_secret,
                "details": {},
                "retryable": false,
            });
            super::wire::print_local_error(&error, output, EXIT_USAGE)
        }
        (400, "invalid_request") => usage_failure(server_message, output),
        (429, _) => {
            let seconds = answer.get("retryAfterSeconds").and_then(Value::as_u64);
            let message = match seconds {
                Some(seconds) => {
                    messages.rate_limited_seconds.replace("{seconds}", &seconds.to_string())
                }
                None => messages.rate_limited.to_owned(),
            };
            let error = json!({
                "code": "feedback.rate_limited",
                "message": message,
                "details": { "retryAfterSeconds": seconds },
                "retryable": true,
            });
            super::wire::print_local_error(&error, output, EXIT_SERVICE)
        }
        _ if server_message.is_empty() => service_error(status.to_string()),
        _ => service_error(format!("{status}: {server_message}")),
    }
}

fn post(url: &str, payload: &Value) -> Result<(u16, String), String> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| error.to_string())?;
    // Through the egress gate (docs/privacy.md): cmux.com, or the endpoint the person named.
    let client = cmux_egress::client_builder("cmux_tui::cli::feedback")
        .redirect(reqwest::redirect::Policy::none())
        .user_agent(concat!("cmux/", env!("CARGO_PKG_VERSION")))
        .timeout(TIMEOUT)
        .build()
        .map_err(|error| error.to_string())?;
    let body = serde_json::to_vec(payload).map_err(|error| error.to_string())?;
    runtime.block_on(async {
        let response = client
            .post(url)
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .body(body)
            .send()
            .await
            .map_err(|error| error.without_url().to_string())?;
        let status = response.status().as_u16();
        Ok((status, response.text().await.unwrap_or_default()))
    })
}

#[cfg(test)]
#[path = "feedback_seeded_tests.rs"]
mod seeded_tests;
