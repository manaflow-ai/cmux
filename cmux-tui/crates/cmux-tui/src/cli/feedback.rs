//! `cmux feedback`: cmux Classic's feedback verb, for the app's Send Feedback.
//!
//! ```text
//! cmux feedback
//! cmux feedback --email <email> --body <text> [--image <path> ...]
//! ```
//!
//! With no flags it opens the Send Feedback composer (`action.run sendFeedback`
//! with `focus`, as Help > Send Feedback does). With flags it sends the report
//! without the composer through the app's `feedback.submit {email, body,
//! image_paths}` (CmuxNextFeedback/FeedbackControl.swift), which posts what the
//! composer's Send posts and answers `{submitted: true, attachment_count}`. Image
//! paths resolve against this directory. A draft Send would refuse (bad email,
//! empty or too long message, more than 10 images, a file that is not an image)
//! is the app's `invalid_params` and posts nothing; a failed post is
//! `request_failed`.

use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};

use super::{GlobalArgs, wire};

const SUBMIT_METHOD: &str = "feedback.submit";
/// The app bounds `feedback.submit` at 40 s (`FeedbackControl.deadline`).
const SUBMIT_TIMEOUT: Duration = Duration::from_secs(45);

#[derive(Debug, PartialEq, Eq)]
enum Plan {
    Help,
    Open,
    Submit { email: String, body: String, images: Vec<String> },
}

/// `cmux feedback …` from the full argv; `None` for any other command.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, words) = super::parse_globals(args).ok()?;
    let (scope, rest) = words.split_first()?;
    if scope != "feedback" {
        return None;
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| ".".into());
    Some(match parse(rest, &cwd) {
        Ok(Plan::Help) => {
            print!("{}", crate::localization::catalog().feedback.usage);
            0
        }
        Ok(plan) => run(&global, &plan),
        Err(message) => wire::print_local_error(
            &json!({"code": "usage.invalid", "message": message}),
            global.output,
            2,
        ),
    })
}

fn parse(rest: &[String], cwd: &Path) -> Result<Plan, String> {
    let messages = &crate::localization::catalog().feedback;
    let (mut email, mut body, mut images) = (None, None, Vec::new());
    let mut index = 0;
    while let Some(word) = rest.get(index) {
        let word = word.as_str();
        index += 1;
        if word == "--" {
            continue;
        }
        if matches!(word, "-h" | "--help" | "help") {
            return Ok(Plan::Help);
        }
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word, None),
        };
        if !matches!(flag, "--email" | "--body" | "--image") {
            return Err(messages.unknown_flag.replace("{flag}", word));
        }
        let value = match inline {
            Some(value) => value,
            None => {
                let Some(value) = rest.get(index) else {
                    return Err(messages.needs_value.replace("{flag}", flag));
                };
                index += 1;
                value.clone()
            }
        };
        match flag {
            "--email" => email = Some(value),
            "--body" => body = Some(value),
            _ => images.push(cwd.join(&value).to_string_lossy().into_owned()),
        }
    }
    if email.is_none() && body.is_none() && images.is_empty() {
        return Ok(Plan::Open);
    }
    let email = email.map(|email| email.trim().to_owned()).filter(|email| !email.is_empty());
    let Some(email) = email else { return Err(messages.needs_email.to_owned()) };
    let Some(body) = body.filter(|body| !body.trim().is_empty()) else {
        return Err(messages.needs_body.to_owned());
    };
    Ok(Plan::Submit { email, body, images })
}

/// The app method, params and timeout `plan` sends.
fn request(plan: &Plan) -> (&'static str, Value, Duration) {
    match plan {
        Plan::Submit { email, body, images } => (
            SUBMIT_METHOD,
            json!({"email": email, "body": body, "image_paths": images}),
            SUBMIT_TIMEOUT,
        ),
        Plan::Help | Plan::Open => {
            let mut params = super::app::action_run_params(
                "sendFeedback",
                super::app::ActionName::Any,
                super::app::action_origin(),
            );
            // The person asked for the composer: it shows and takes the keyboard.
            params.insert("focus".into(), json!(true));
            ("action.run", Value::Object(params), super::app::WAITING_RUN_TIMEOUT)
        }
    }
}

fn run(global: &GlobalArgs, plan: &Plan) -> i32 {
    let (method, params, timeout) = request(plan);
    match super::mcp::agent_app(global, method, params, timeout, None) {
        Ok(answer) => wire::print_local_success(&answer, global.output),
        Err(error) => wire::print_local_error(&error, global.output, 1),
    }
}

#[cfg(test)]
#[path = "feedback_tests.rs"]
mod tests;
