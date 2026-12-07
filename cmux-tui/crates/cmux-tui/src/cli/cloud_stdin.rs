//! One-request Cloud subprocesses that return a single JSON line.

use std::io::{Read, Write};

use cmux_apps::account;
use cmux_cloud_wire::automation;
use serde_json::Value;
use zeroize::Zeroizing;

use super::{
    cloud_apps_relay, cloud_auth_handoff_relay, cloud_automation_relay, cloud_install_post,
    cloud_web_session,
};

enum Command {
    Apps,
    AuthHandoff,
    Automation,
    InstallPost,
    WebSession,
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (_global, words) = super::parse_globals(args).ok()?;
    let [cloud, noun, rest @ ..] = words.as_slice() else {
        return None;
    };
    if cloud != "cloud" {
        return None;
    }
    let command = match noun.as_str() {
        "apps-relay" => Command::Apps,
        "auth-handoff-relay" => Command::AuthHandoff,
        "automation-relay" => Command::Automation,
        "install-post" => Command::InstallPost,
        "web-session" => Command::WebSession,
        _ => return None,
    };
    let answer = command.answer(noun, rest, std::io::stdin());
    Some(command.write_answer(std::io::stdout().lock(), &answer))
}

impl Command {
    fn answer(&self, noun: &str, rest: &[String], stdin: impl Read) -> Value {
        if !rest.is_empty() {
            return self.invalid(&format!(
                "cmux cloud {noun} takes its request as JSON on stdin"
            ));
        }
        if matches!(self, Self::AuthHandoff) {
            // Hand-off requests are well under 1 KiB and can carry a sign-in credential.
            self.read_request(stdin.take(65_536), &mut Zeroizing::new(Vec::new()))
        } else {
            self.read_request(stdin, &mut Vec::new())
        }
    }

    fn read_request(&self, mut stdin: impl Read, input: &mut Vec<u8>) -> Value {
        if stdin.read_to_end(input).is_err() {
            return self.invalid("the request could not be read");
        }
        let _ = rustls::crypto::ring::default_provider().install_default();
        match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(runtime) => runtime.block_on(async {
                match self {
                    Self::Apps => cloud_apps_relay::relay(input).await,
                    Self::AuthHandoff => cloud_auth_handoff_relay::relay(input).await,
                    Self::Automation => cloud_automation_relay::relay(input).await,
                    Self::InstallPost => cloud_install_post::post(input).await,
                    Self::WebSession => cloud_web_session::run(input).await,
                }
            }),
            Err(error) => match self {
                Self::Apps => account::refusal("app.unreachable", &error.to_string()),
                Self::AuthHandoff => {
                    cloud_auth_handoff_relay::refusal("unavailable", &error.to_string())
                }
                Self::Automation => automation::refusal("owner.unreachable", &error.to_string()),
                Self::InstallPost => cloud_install_post::failure("transport", &error.to_string()),
                Self::WebSession => cloud_web_session::failed("invalid", None),
            },
        }
    }

    fn invalid(&self, message: &str) -> Value {
        match self {
            Self::Apps => account::refusal("invalid_params", message),
            Self::AuthHandoff => cloud_auth_handoff_relay::refusal("invalid_params", message),
            Self::Automation => automation::refusal("invalid_params", message),
            Self::InstallPost => cloud_install_post::failure("invalid", message),
            Self::WebSession => cloud_web_session::failed("invalid", None),
        }
    }

    fn write_answer(&self, mut stdout: impl Write, answer: &Value) -> i32 {
        let written = writeln!(stdout, "{answer}").and_then(|()| stdout.flush());
        // The web-session answer tells the caller how to open the tab, even on failure.
        if written.is_ok()
            && (matches!(self, Self::WebSession) || answer.get("ok") == Some(&Value::Bool(true)))
        {
            0
        } else {
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn cloud_stdin_keeps_each_commands_invalid_argument_response_and_status() {
        for (command, noun) in [
            (Command::Apps, "apps-relay"),
            (Command::AuthHandoff, "auth-handoff-relay"),
            (Command::Automation, "automation-relay"),
            (Command::InstallPost, "install-post"),
            (Command::WebSession, "web-session"),
        ] {
            let answer = command.answer(noun, &["extra".into()], std::io::empty());
            let message = format!("cmux cloud {noun} takes its request as JSON on stdin");
            let (expected, status) = match command {
                Command::InstallPost => (
                    json!({
                        "ok": false, "error": {"kind": "invalid", "message": message}
                    }),
                    1,
                ),
                Command::WebSession => (json!({"kind": "failed", "step": "invalid"}), 0),
                _ => (
                    json!({
                        "ok": false, "error": {"code": "invalid_params", "message": message}
                    }),
                    1,
                ),
            };
            assert_eq!(answer, expected);
            let mut stdout = Vec::new();
            assert_eq!(command.write_answer(&mut stdout, &answer), status);
            assert_eq!(stdout, format!("{expected}\n").into_bytes());
        }
    }
}
