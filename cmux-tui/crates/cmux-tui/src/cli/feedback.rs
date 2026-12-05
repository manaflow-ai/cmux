//! `cmux feedback "<title>"`: send a bug report, a feature request or other
//! feedback to the cmux team.
//!
//! Privacy (docs/privacy.md, "Feedback"): the report is only what the person
//! (or the agent working for them) wrote, plus the cmux version, the OS and CPU
//! type, and the coding agent's name read from the environment. No files, no
//! terminal output, no user name, no machine id. The home folder in the text
//! becomes `~`. The CLI prints the whole report and sends it only after a yes:
//! on a terminal it asks; without one it sends only with `--yes`, so an agent
//! has to get the person's yes first. The report goes to cmux.com, which keeps
//! the caller's IP address to itself.

use std::io::{BufRead as _, IsTerminal as _, Read as _, Write as _};
use std::time::Duration;

use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode, UsageError};
use crate::localization::FeedbackMessages;

/// Where reports go; `CMUX_FEEDBACK_URL` names another endpoint (a test server).
const DEFAULT_URL: &str = "https://cmux.com/api/feedback";
const URL_ENV: &str = "CMUX_FEEDBACK_URL";
const TIMEOUT: Duration = Duration::from_secs(20);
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
        Err(error) => super::app::failure(
            "usage.invalid",
            &format!("cmux feedback: {error}"),
            global.output,
            EXIT_USAGE,
        ),
    })
}

pub(super) fn parse(rest: &[String]) -> Result<Invocation, UsageError> {
    let messages = &crate::localization::catalog().feedback;
    if rest.is_empty() || rest.iter().any(|arg| arg == "--help" || arg == "-h") {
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
                    _ => return Err(UsageError::new(messages.unknown_type.replace("{value}", &text))),
                };
            }
            "--email" => {
                let text = value()?.trim().to_owned();
                if !plausible_email(&text) {
                    return Err(UsageError::new(messages.bad_email));
                }
                email = Some(text);
            }
            "--yes" | "-y" => yes = true,
            _ => return Err(UsageError::new(messages.unknown_flag.replace("{flag}", arg))),
        }
    }
    let title = words.join(" ").trim().to_owned();
    check_title(&title, messages)?;
    if let Body::Text(text) = &body {
        check_body(text, messages)?;
    }
    Ok(Invocation::Send(Draft { title, body, kind, email, yes }))
}

fn check_title(title: &str, messages: &FeedbackMessages) -> Result<(), UsageError> {
    let count = title.chars().count();
    if !(TITLE_MIN..=TITLE_MAX).contains(&count) || title.contains('\n') {
        return Err(UsageError::new(messages.title_length.replace("{count}", &count.to_string())));
    }
    Ok(())
}

fn check_body(body: &str, messages: &FeedbackMessages) -> Result<(), UsageError> {
    let count = body.chars().count();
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

/// The coding agent running this command, from the variables each one sets.
fn detect_agent() -> Option<&'static str> {
    let set = |name: &str| std::env::var_os(name).is_some_and(|value| !value.is_empty());
    if set("CLAUDECODE") {
        Some("claude-code")
    } else if set("CODEX_HOME") || set("CODEX_SANDBOX") || set("CODEX_THREAD_ID") {
        Some("codex")
    } else if set("CURSOR_TRACE_ID") {
        Some("cursor")
    } else if set("GEMINI_CLI") {
        Some("gemini")
    } else {
        None
    }
}

/// `text` with the home folder written as `~`, so a pasted path names no user.
fn without_home(text: &str, home: Option<&str>) -> String {
    match home.map(|home| home.trim_end_matches('/')) {
        Some(home) if home.len() > 1 => text.replace(home, "~"),
        _ => text.to_owned(),
    }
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
    let body_from_stdin = draft.body == Body::Stdin;
    let body = match draft.body {
        Body::Text(text) => text,
        Body::Stdin => {
            let mut text = String::new();
            if let Err(error) = std::io::stdin().read_to_string(&mut text) {
                let message = messages.stdin_error.replace("{error}", &error.to_string());
                return super::app::failure(
                    "usage.invalid",
                    &format!("cmux feedback: {message}"),
                    global.output,
                    EXIT_USAGE,
                );
            }
            if let Err(error) = check_body(&text, messages) {
                return super::app::failure(
                    "usage.invalid",
                    &format!("cmux feedback: {error}"),
                    global.output,
                    EXIT_USAGE,
                );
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

    if !draft.yes {
        let preview = preview_text(&report, messages);
        match ask(&preview, messages, body_from_stdin) {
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
    send(&report, global.output, messages)
}

/// The whole report as the person sees it before it is sent.
fn preview_text(report: &Report, messages: &FeedbackMessages) -> String {
    let rows = [
        (messages.field_type, report.kind.to_owned()),
        (messages.field_title, report.title.clone()),
        (messages.field_email, report.email.clone().unwrap_or_else(|| messages.none.to_owned())),
        (messages.field_version, format!("cmux {}", report.version)),
        (messages.field_system, format!("{} {}", report.os, report.arch)),
        (messages.field_agent, report.agent.unwrap_or(messages.none).to_owned()),
    ];
    let width = rows
        .iter()
        .map(|(label, _)| label.chars().count())
        .chain([messages.field_body.chars().count()])
        .max()
        .unwrap_or(0);
    let mut text = format!("{}\n\n", messages.preview_heading);
    for (label, value) in rows {
        text.push_str(&format!("  {label:<width$}  {value}\n"));
    }
    if report.body.is_empty() {
        text.push_str(&format!("  {:<width$}  {}\n", messages.field_body, messages.none));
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

fn endpoint() -> String {
    std::env::var(URL_ENV)
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| DEFAULT_URL.to_owned())
}

fn send(report: &Report, output: OutputMode, messages: &FeedbackMessages) -> i32 {
    let url = endpoint();
    if url != DEFAULT_URL {
        // The person named this endpoint (CMUX_FEEDBACK_URL).
        cmux_egress::allow_named(&url);
    }
    let service_error = |detail: String| {
        let message = messages.failed.replace("{detail}", &detail);
        super::wire::print_local_error(
            &json!({ "code": "feedback.unavailable", "message": message, "details": {}, "retryable": true }),
            output,
            EXIT_SERVICE,
        )
    };
    let (status, text) = match post(&url, &report.to_json()) {
        Ok(answer) => answer,
        Err(error) => return service_error(error),
    };
    let answer: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
    if (200..300).contains(&status) {
        let id = answer.get("id").and_then(Value::as_str).unwrap_or_default().to_owned();
        let similar = answer.get("similarCount").and_then(Value::as_u64).unwrap_or(0);
        let shown = match output {
            OutputMode::Human => {
                let mut line = messages.sent.replace("{id}", &id);
                if similar > 0 {
                    line.push(' ');
                    line.push_str(&messages.sent_similar.replace("{count}", &similar.to_string()));
                }
                json!(line)
            }
            _ => json!({ "sent": true, "id": id, "similarCount": similar }),
        };
        return super::wire::print_local_success(&shown, output);
    }
    let code = answer.get("error").and_then(Value::as_str).unwrap_or_default();
    match (status, code) {
        (400, "possible_secret") => super::wire::print_local_error(
            &json!({ "code": "feedback.possible_secret", "message": messages.possible_secret, "details": {}, "retryable": false }),
            output,
            EXIT_USAGE,
        ),
        (429, _) => {
            let seconds = answer.get("retryAfterSeconds").and_then(Value::as_u64);
            let message = match seconds {
                Some(seconds) => messages.rate_limited_seconds.replace("{seconds}", &seconds.to_string()),
                None => messages.rate_limited.to_owned(),
            };
            super::wire::print_local_error(
                &json!({ "code": "feedback.rate_limited", "message": message, "details": { "retryAfterSeconds": seconds }, "retryable": true }),
                output,
                EXIT_SERVICE,
            )
        }
        _ => {
            let detail = answer
                .get("message")
                .or_else(|| answer.get("error"))
                .and_then(Value::as_str)
                .map(|text| format!("{status}: {text}"))
                .unwrap_or_else(|| status.to_string());
            service_error(detail)
        }
    }
}

fn post(url: &str, payload: &Value) -> Result<(u16, String), String> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| error.to_string())?;
    // Through the egress gate (docs/privacy.md): cmux.com only, unless CMUX_FEEDBACK_URL names another.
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
