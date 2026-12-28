//! `cmux auth token [--team T | --machine-routes | --inference] [--json]`: a short-lived cmux access token from
//! the cmux app's signed-in session, for the platform API and the hosted MCP
//! outside the app (cmux-platform#111, docs/cmux-next/auth-token.md).
//!
//! The app holds the session. `auth.token` mints a fresh install token for
//! one team (about ten minutes, never `execute`) and returns it; there is no
//! refresh token, so a script asks again. Text output is the bare token, so
//! `export CMUX_TOKEN=$(cmux auth token)` works; `--json` adds its team,
//! user, expiry and the API origin that issued it. Nothing here logs it.
//!
//! The account verbs live at the top level too: `cmux login` and `cmux logout` are the
//! app's `cloud sign-in` and `cloud sign-out` (which `cmux vm sign-in` and `cmux cloud
//! sign-in` still run), and `cmux whoami` names the signed-in user and team from the same
//! `auth.token` answer, never printing the token.

use std::io::Write;
use std::time::Duration;

use serde_json::{Map, Value, json};

use super::{GlobalArgs, OutputMode, UsageError};

/// The app bounds the mint at 25 s; the CLI waits a little longer so the
/// app's own error reaches it.
const AUTH_TOKEN_TIMEOUT: Duration = Duration::from_secs(30);
/// `auth.status` is a local read of the app's signed-in state.
// timeout: the email is optional in `whoami`; an app that does not answer this local read leaves it null.
const STATUS_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Invocation {
    Help,
    Token {
        team: Option<String>,
    },
    /// `--machine-routes`: a token for the team the app's Cloud machines are in (acpmux's Auto mode).
    MachineRoutesToken,
    /// Ask the app to check this Mac for the active account before a cmux models request.
    InferenceToken,
    /// Do not print a refreshed token when the bridge's backend has changed.
    ForIssuer(String),
    InferenceForIssuer(String),
}

/// One `auth.token` answer for a process of this cmux (the link's Cloud tunnel,
/// `carrier/tunnel_keeper.rs`): the token, the team it acts in and the cmux API that issued it.
pub(crate) struct AppToken {
    pub token: zeroize::Zeroizing<String>,
    pub team: String,
    pub api_origin: String,
}

/// Asks the signed-in app this cmux belongs to (the app socket `cmux auth token` reaches) for a
/// token for `team`. `Err` names why there is none: no app answers, `not_signed_in`, or another
/// refusal. Blocks up to the app's own mint limit; nothing here logs the token.
pub(crate) fn app_token(team: &str) -> Result<AppToken, String> {
    app_token_in(Some(team))
}

/// [`app_token`] for `team`, or for the app's current team when `None` (`cmux spill`'s Cloud
/// machine whose row names no team).
pub(crate) fn app_token_in(team: Option<&str>) -> Result<AppToken, String> {
    app_token_in_for(&GlobalArgs::default(), team)
}

pub(super) fn app_token_in_for(
    global: &GlobalArgs,
    team: Option<&str>,
) -> Result<AppToken, String> {
    let value = app_token_answer(global, team)?;
    let text = |key: &str| value.get(key).and_then(Value::as_str).map(str::to_owned);
    let token = text("access_token").filter(|token| !token.trim().is_empty());
    match (token, text("team"), text("api_origin")) {
        (Some(token), Some(team), Some(api_origin)) => {
            Ok(AppToken { token: zeroize::Zeroizing::new(token), team, api_origin })
        }
        _ => Err("the app's auth.token answer is incomplete".to_owned()),
    }
}

/// The app's whole `auth.token` answer for `team` (the app's current team when `None`): what
/// `cmux --json auth token` prints, expiry included. `Err` as [`app_token_in`].
pub(super) fn app_token_answer(global: &GlobalArgs, team: Option<&str>) -> Result<Value, String> {
    let mut stream = super::app::connect_command(global).map_err(|error| {
        error.get("code").and_then(Value::as_str).unwrap_or("app.unreachable").to_owned()
    })?;
    let answer = super::app::request(
        &mut stream,
        "auth.token",
        Value::Object(request(team)),
        AUTH_TOKEN_TIMEOUT,
    )?;
    answer
        .map_err(|error| error.get("code").and_then(Value::as_str).unwrap_or("refused").to_owned())
}

/// `cmux auth …`. `None` for any other command.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let rest = split(&command_args)?;
    // `cmux auth handoff …` (auth_handoff.rs) has its own verbs and help.
    #[cfg(unix)]
    if let Some(("handoff", handoff)) = rest.split_first().map(|(verb, tail)| (verb.as_str(), tail))
    {
        return Some(super::auth_handoff::run(&global, handoff));
    }
    Some(match parse(rest) {
        Ok(invocation) => run(&global, invocation),
        Err(error) => {
            super::app::failure("usage.invalid", &format!("cmux: {error}"), global.output, 2)
        }
    })
}

/// `args` with a top-level `login` or `logout` spelled as `vm sign-in` or `vm sign-out`, which
/// `vm::cloud_alias` then runs as the app's Cloud verb; `None` for any other command.
pub(super) fn account_alias(args: &[String]) -> Option<Vec<String>> {
    let index = (0..args.len()).find(|&end| {
        args.get(..=end)
            .and_then(|through| super::parse_globals(through).ok())
            .is_some_and(|(_, command)| command.len() == 1 && args.get(end) == command.first())
    })?;
    let verb = match args.get(index)?.as_str() {
        "login" => "sign-in",
        "logout" => "sign-out",
        _ => return None,
    };
    let mut rewritten = args.get(..index)?.to_vec();
    rewritten.extend(["vm".to_owned(), verb.to_owned()]);
    rewritten.extend(args.get(index + 1..)?.iter().cloned());
    Some(rewritten)
}

/// `cmux login --help` (or `logout`): the line naming the verb it is, printed before that verb's
/// help, which alone never names `login` (the Cloud and remote command matrix).
pub(super) fn account_alias_help_note(args: &[String]) -> Option<String> {
    let (_, command) = super::parse_globals(args).ok()?;
    let (first, rest) = command.split_first()?;
    let verb = match first.as_str() {
        "login" => "sign-in",
        "logout" => "sign-out",
        _ => return None,
    };
    rest.iter()
        .take_while(|word| *word != "--")
        .any(|word| matches!(word.as_str(), "-h" | "--help"))
        .then(|| {
            let japanese = crate::localization::catalog().is_japanese();
            let device = match (first.as_str(), japanese) {
                ("login", true) => "cmux アプリが応答しない時（または `--device`）は、リンクでサインインして CMUX_TOKEN を出力します（`cmux login --device --help`）。\n",
                ("login", false) => "With no cmux app answering (or with `--device`), it signs in by link and prints a CMUX_TOKEN (`cmux login --device --help`).\n",
                _ => "",
            };
            if japanese {
                format!("`cmux {first}` は `cmux vm {verb}` と同じです。\n{device}\n")
            } else {
                format!("`cmux {first}` is `cmux vm {verb}`.\n{device}\n")
            }
        })
}

/// `cmux whoami [--json]`. `None` for any other command.
pub(super) fn whoami_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let (first, rest) = command_args.split_first()?;
    if first != "whoami" {
        return None;
    }
    let messages = &crate::localization::catalog().auth_token;
    if rest.iter().any(|arg| arg == "--help" || arg == "-h") {
        let mut stdout = std::io::stdout().lock();
        let _ = stdout.write_all(messages.whoami_usage.as_bytes());
        let _ = stdout.flush();
        return Some(0);
    }
    if let Some(extra) = rest.first() {
        let app = &crate::localization::catalog().app_control;
        let message = app.unexpected_argument.replace("{value}", extra);
        return Some(super::app::failure(
            "usage.invalid",
            &format!("cmux: {message}"),
            global.output,
            2,
        ));
    }
    let mut stream = match super::app::connect_command(&global) {
        Ok(stream) => stream,
        Err(error) => return Some(super::wire::print_local_error(&error, global.output, 3)),
    };
    let answer = super::app::request(&mut stream, "auth.token", json!({}), AUTH_TOKEN_TIMEOUT);
    // The email comes from the app's local `auth.status` (no network); `auth.token` does not carry it.
    let mut status =
        || match super::app::request(&mut stream, "auth.status", json!({}), STATUS_TIMEOUT) {
            Ok(Ok(value)) => Some(value),
            _ => None,
        };
    Some(match answer {
        Ok(Ok(value)) => print_identity(&identity(Some(&value), status().as_ref()), global.output),
        Ok(Err(error)) => match error.get("code").and_then(Value::as_str) {
            Some("not_signed_in") => {
                super::app::failure("not_signed_in", messages.whoami_signed_out, global.output, 3)
            }
            // Signed in with no team chosen: the user is known to the app, not to this answer.
            Some("no_team") => print_identity(&identity(None, status().as_ref()), global.output),
            _ => super::wire::print_local_error(&error, global.output, exit_code(&error)),
        },
        Err(message) => super::app::failure("app.transport", &message, global.output, 3),
    })
}

/// Who `auth.token` says is signed in: its user and team, never the token. `None` is signed in
/// with no team. `status` is the app's `auth.status`, which adds the account email (lowercased,
/// trimmed; null when signed out there or absent).
pub(super) fn identity(token: Option<&Value>, status: Option<&Value>) -> Value {
    let field = |key: &str| token.and_then(|token| token.get(key)).cloned().unwrap_or(Value::Null);
    let email = status
        .filter(|status| status.get("signed_in").and_then(Value::as_bool) == Some(true))
        .and_then(|status| status.get("email"))
        .and_then(Value::as_str)
        .map(|email| email.trim().to_lowercase())
        .filter(|email| !email.is_empty())
        .map_or(Value::Null, Value::String);
    json!({"signed_in": true, "user": field("user"), "team": field("team"), "email": email})
}

fn print_identity(identity: &Value, output: OutputMode) -> i32 {
    match output {
        OutputMode::Quiet => 0,
        OutputMode::Json | OutputMode::JsonLines => {
            super::wire::print_local_success(identity, output)
        }
        OutputMode::Human => {
            let line = identity_line(identity);
            let mut stdout = std::io::stdout().lock();
            let _ = writeln!(stdout, "{line}");
            let _ = stdout.flush();
            0
        }
    }
}

pub(super) fn identity_line(identity: &Value) -> String {
    let messages = &crate::localization::catalog().auth_token;
    let text = |key: &str| identity.get(key).and_then(Value::as_str).unwrap_or("?").to_owned();
    match identity.get("team").and_then(Value::as_str) {
        Some(team) => {
            messages.whoami_signed_in.replace("{user}", &text("user")).replace("{team}", team)
        }
        None => messages.whoami_no_team.to_owned(),
    }
}

/// `Some(args after "auth")` when `args` (after the global options) start
/// with `auth`.
pub(super) fn split(command_args: &[String]) -> Option<&[String]> {
    let (first, rest) = command_args.split_first()?;
    (first == "auth").then_some(rest)
}

pub(super) fn parse(rest: &[String]) -> Result<Invocation, UsageError> {
    let app = &crate::localization::catalog().app_control;
    let messages = &crate::localization::catalog().auth_token;
    if rest.iter().take_while(|arg| *arg != "--").any(|arg| arg == "--help" || arg == "-h") {
        return Ok(Invocation::Help);
    }
    let tail = match rest.split_first() {
        None => return Ok(Invocation::Help),
        Some((verb, _)) if verb == "help" => return Ok(Invocation::Help),
        Some((verb, tail)) if verb == "token" => tail,
        Some((verb, _)) => {
            return Err(UsageError::new(messages.unknown_verb.replace("{verb}", verb)));
        }
    };
    let mut team = None;
    let mut purpose = None;
    let mut issuer = None;
    let mut args = tail.iter();
    while let Some(arg) = args.next() {
        if let Some(origin) = arg.strip_prefix("--expect-api-origin=") {
            if origin.is_empty() || issuer.is_some() {
                return Err(UsageError::new(app.unexpected_argument.replace("{value}", arg)));
            }
            issuer = Some(origin.to_owned());
            continue;
        }
        let selected = match arg.as_str() {
            "--machine-routes" => Some(Invocation::MachineRoutesToken),
            "--inference" => Some(Invocation::InferenceToken),
            _ => None,
        };
        if let Some(selected) = selected {
            if purpose.as_ref().is_some_and(|prior| prior != &selected) {
                return Err(UsageError::new(app.unexpected_argument.replace("{value}", arg)));
            }
            purpose = Some(selected);
            continue;
        }
        let value = if let Some(value) = arg.strip_prefix("--team=") {
            value.to_owned()
        } else if arg == "--team" {
            args.next()
                .filter(|value| !value.starts_with("--"))
                .ok_or_else(|| UsageError::new(app.missing_value.replace("{flag}", arg)))?
                .clone()
        } else {
            return Err(UsageError::new(app.unexpected_argument.replace("{value}", arg)));
        };
        team = Some(value.trim().to_owned());
    }
    if team.is_some() && (purpose.is_some() || issuer.is_some()) {
        return Err(UsageError::new(app.unexpected_argument.replace("{value}", "--team")));
    }
    match (purpose, issuer) {
        (Some(Invocation::InferenceToken), Some(origin)) => {
            Ok(Invocation::InferenceForIssuer(origin))
        }
        (Some(_), Some(_)) => {
            Err(UsageError::new(app.unexpected_argument.replace("{value}", "--machine-routes")))
        }
        (None, Some(origin)) => Ok(Invocation::ForIssuer(origin)),
        (Some(purpose), None) => Ok(purpose),
        (None, None) => Ok(Invocation::Token { team: team.filter(|t| !t.is_empty()) }),
    }
}

impl Invocation {
    /// The app chooses the team for a purpose. Machine routes use its Cloud machines team,
    /// while inference must follow the active account's device verification and consent.
    fn params(&self) -> Option<Value> {
        match self {
            Self::Help => None,
            Self::Token { team } => Some(Value::Object(request(team.as_deref()))),
            Self::MachineRoutesToken => Some(json!({ "purpose": "machine-routes" })),
            Self::ForIssuer(_) => Some(Value::Object(request(None))),
            Self::InferenceToken | Self::InferenceForIssuer(_) => {
                Some(json!({ "purpose": "inference" }))
            }
        }
    }

    fn accepts_issuer(&self, value: &Value) -> bool {
        match self {
            Self::ForIssuer(origin) | Self::InferenceForIssuer(origin) => {
                matches_issuer(value, origin)
            }
            Self::Help | Self::Token { .. } | Self::MachineRoutesToken | Self::InferenceToken => {
                true
            }
        }
    }
}

/// The app method's params.
pub(super) fn request(team: Option<&str>) -> Map<String, Value> {
    let mut params = Map::new();
    if let Some(team) = team {
        params.insert("team".into(), json!(team));
    }
    params
}

/// The exit code for an app refusal: 3 when the person must act in the app
/// (signed out, no team), 5 when the app is too old for `auth.token`.
pub(super) fn exit_code(error: &Value) -> i32 {
    match error.get("code").and_then(Value::as_str) {
        Some("not_signed_in" | "no_team") => 3,
        Some("method_not_found") => 5,
        _ => 1,
    }
}

/// The text form: the bare token and a newline, nothing else on stdout.
pub(super) fn token_line(value: &Value) -> Option<String> {
    let token = value.get("access_token").and_then(Value::as_str)?;
    (!token.is_empty() && !token.contains(char::is_whitespace)).then(|| format!("{token}\n"))
}

fn matches_issuer(value: &Value, expected: &str) -> bool {
    !expected.is_empty()
        && value
            .get("api_origin")
            .and_then(Value::as_str)
            .is_some_and(|s| s.trim_end_matches('/') == expected)
}

pub(super) fn run(global: &GlobalArgs, invocation: Invocation) -> i32 {
    let messages = &crate::localization::catalog().auth_token;
    let Some(params) = invocation.params() else {
        let mut stdout = std::io::stdout().lock();
        let _ = stdout.write_all(messages.usage.as_bytes());
        let _ = stdout.flush();
        return 0;
    };
    let mut stream = match super::app::connect_command(global) {
        Ok(stream) => stream,
        Err(error) => return super::wire::print_local_error(&error, global.output, 3),
    };
    match super::app::request(&mut stream, "auth.token", params, AUTH_TOKEN_TIMEOUT) {
        Ok(Ok(value)) if !invocation.accepts_issuer(&value) => {
            super::app::failure("app.issuer_changed", messages.no_token, global.output, 1)
        }
        Ok(Ok(value)) => match global.output {
            OutputMode::Quiet => 0,
            OutputMode::Json | OutputMode::JsonLines => {
                super::wire::print_local_success(&value, global.output)
            }
            OutputMode::Human => match token_line(&value) {
                Some(line) => {
                    let mut stdout = std::io::stdout().lock();
                    let _ = stdout.write_all(line.as_bytes());
                    let _ = stdout.flush();
                    0
                }
                None => {
                    super::app::failure("app.invalid_response", messages.no_token, global.output, 1)
                }
            },
        },
        Ok(Err(error)) => super::wire::print_local_error(&error, global.output, exit_code(&error)),
        Err(message) => super::app::failure("app.transport", &message, global.output, 3),
    }
}

#[cfg(test)]
mod tests;
