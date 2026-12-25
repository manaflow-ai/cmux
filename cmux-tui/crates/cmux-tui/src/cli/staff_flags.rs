//! `cmux flags ls|set|unset|reset`: server-verified 3-tier feature flags (`/v1/me/flags`).

use cmux_cloud_api::me_flags::{MeFlagsResponse, fetch_me_flags, patch_me_flags, reset_me_flags};
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::api_tokens::{ACCESS_TOKEN_ENV, TOKEN_PREFIX};
use super::inference_gateway::TokenSource;
use super::{OutputMode, UsageError};

mod relay;

const USAGE: &str = "USAGE\n  cmux flags ls|set <key>=<value>|unset <key>|reset [--team ID] [--platform ORIGIN] [--json]";
const PAT_MSG: &str = "cmux_pat_ tokens cannot manage flags";
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Verb {
    Help,
    List,
    Set(String, Value),
    Unset(String),
    Reset,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Command(pub Verb, pub Option<String>, pub Option<String>);
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    if let Some(code) = relay::run_if_requested(args) {
        return Some(code);
    }
    let (global, words) = super::parse_globals(args).ok()?;
    let [scope, rest @ ..] = words.as_slice() else { return None };
    if !matches!(scope.as_str(), "flags" | "flag") {
        return None;
    }
    let j = matches!(global.output, OutputMode::Json | OutputMode::JsonLines);
    let err = |c: &str, m: &str, x: i32| {
        if j {
            println!("{}", json!({ "ok": false, "error": { "code": c, "message": m } }));
        } else {
            eprintln!("cmux: {m}");
        }
        x
    };
    let cmd = match parse(rest) {
        Ok(c) => c,
        Err(e) => return Some(err("cli.invalid_args", &e.0, 2)),
    };
    if cmd.0 == Verb::Help {
        println!("{USAGE}");
        return Some(0);
    }
    let r = match execute(&cmd) {
        Ok(r) => r,
        Err((c, m, x)) => return Some(err(&c, &m, x)),
    };
    match (j, &cmd.0) {
        (true, _) => println!("{}", json!({ "ok": true, "flags": r })),
        (false, Verb::Set(k, _) | Verb::Unset(k)) => {
            println!("{k}={} (source: {})", fv(r.effective.get(k)), src_of(&r, k))
        }
        (false, Verb::Reset) => println!("reset all personal flag overrides to defaults"),
        (false, Verb::List | Verb::Help) => print!("{}", format_table(&r)),
    }
    Some(0)
}
pub(super) fn parse(args: &[String]) -> Result<Command, UsageError> {
    let (mut team, mut platform) = (None, None);
    let Some((v, rest)) = args.split_first() else { return Ok(Command(Verb::Help, None, None)) };
    if args.iter().any(|w| w == "--help" || w == "-h") || (v == "help" && rest.is_empty()) {
        return Ok(Command(Verb::Help, None, None));
    }
    let id = |raw: &str| {
        let s = raw.trim();
        let ok = !s.is_empty()
            && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'));
        ok.then(|| s.to_owned())
            .ok_or_else(|| UsageError::new(format!("invalid identifier: \"{raw}\"")))
    };
    let val = |raw: &str| match raw.trim() {
        "" => Err(UsageError::new("empty flag value")),
        "true" => Ok(Value::Bool(true)),
        "false" => Ok(Value::Bool(false)),
        s => Ok(Value::String(s.into())),
    };
    let (mut pos, mut it) = (Vec::new(), rest.iter());
    while let Some(w) = it.next() {
        if !w.starts_with("--") {
            pos.push(w.as_str());
            continue;
        }
        let (n, arg) = w
            .split_once('=')
            .map_or_else(|| it.next().map(|s| (w.as_str(), s.as_str())), Some)
            .ok_or_else(|| UsageError::new(USAGE))?;
        match n {
            "--team" => team = Some(id(arg)?),
            "--platform" => platform = Some(arg.into()),
            _ => return Err(UsageError::new(USAGE)),
        }
    }
    let verb = match (v.as_str(), pos.as_slice()) {
        ("ls" | "list", []) => Verb::List,
        ("reset", []) => Verb::Reset,
        ("unset" | "clear", [k]) => Verb::Unset(id(k)?),
        ("set", [p]) => {
            let (k, a) = p.split_once('=').ok_or_else(|| UsageError::new(USAGE))?;
            Verb::Set(id(k)?, val(a)?)
        }
        ("set", [k, a]) => Verb::Set(id(k)?, val(a)?),
        _ => return Err(UsageError::new(USAGE)),
    };
    Ok(Command(verb, team, platform))
}
pub(super) fn resolve_token_source(
    env: &dyn Fn(&str) -> Option<String>,
) -> Result<TokenSource, (String, String, i32)> {
    match env(ACCESS_TOKEN_ENV) {
        Some(t) if t.trim().starts_with(TOKEN_PREFIX) => {
            Err(("auth.no_token".into(), PAT_MSG.into(), 1))
        }
        Some(_) => Ok(TokenSource::Env),
        None => Ok(TokenSource::App),
    }
}
fn execute(cmd: &Command) -> Result<MeFlagsResponse, (String, String, i32)> {
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.trim().is_empty());
    let src = resolve_token_source(&env)?;
    let arg_err = |m: String| ("cli.invalid_args".into(), m, 2);
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| ("internal".into(), e.to_string(), 1))?;
    let (tok, issued) = rt
        .block_on(super::inference_gateway::backend_credential(&src, cmd.1.as_deref()))
        .map_err(|w| ("auth.no_token".into(), format!("sign in required ({w})"), 1))?;
    let b = Zeroizing::new(tok);
    if b.starts_with(TOKEN_PREFIX) {
        return Err(("auth.no_token".into(), PAT_MSG.into(), 1));
    }
    let raw =
        cmd.2.clone().or_else(|| env("CMUX_PLATFORM_URL")).or_else(|| env("CMUX_PLATFORM_ORIGIN"));
    let named = raw
        .map(|p| super::cloud_client_session::secure_origin(p.trim()))
        .transpose()
        .map_err(arg_err)?;
    let o = super::hub::platform_for(named.as_deref(), issued.as_deref()).map_err(arg_err)?;
    let t = cmd.1.as_deref();
    rt.block_on(async {
        match &cmd.0 {
            // `help` never gets here: run_if_requested prints the usage first. It reads, like `ls`.
            Verb::List | Verb::Help => fetch_me_flags(&o, &b, t).await,
            Verb::Set(k, v) => patch_me_flags(&o, &b, t, &[(k.clone(), v.clone())].into()).await,
            Verb::Unset(k) => patch_me_flags(&o, &b, t, &[(k.clone(), Value::Null)].into()).await,
            Verb::Reset => reset_me_flags(&o, &b, t).await,
        }
    })
    .map_err(|e| {
        let p = if e.is_staff_required() {
            "staff-only: "
        } else if e.status == 400 {
            "invalid: "
        } else {
            ""
        };
        (e.code, format!("{p}{}", e.message), 1)
    })
}
fn fv(v: Option<&Value>) -> String {
    v.map(|x| x.as_str().map(str::to_owned).unwrap_or_else(|| x.to_string()))
        .unwrap_or_else(|| "-".into())
}
fn src_of<'a>(r: &'a MeFlagsResponse, k: &str) -> &'a str {
    r.sources.as_ref().and_then(|m| m.get(k)).map(String::as_str).unwrap_or("default")
}
pub(super) fn format_table(r: &MeFlagsResponse) -> String {
    let mut keys: Vec<&str> = r.definitions.iter().map(|d| d.key.as_str()).collect();
    r.effective.keys().map(String::as_str).for_each(|k| {
        if !keys.contains(&k) {
            keys.push(k);
        }
    });
    let mut rows = vec![["FLAG".into(), "EFFECTIVE".into(), "SOURCE".into(), "OVERRIDE".into()]];
    for k in keys {
        let s = if r.staff_eligible { src_of(r, k) } else { "-" };
        let o = if r.staff_eligible { fv(r.personal_overrides.get(k)) } else { "-".into() };
        rows.push([k.into(), fv(r.effective.get(k)), s.into(), o]);
    }
    let w = |i: usize| rows.iter().map(|x| x[i].len()).max().unwrap_or(0);
    let (a, b, c) = (w(0), w(1), w(2));
    let mut out: String = rows
        .iter()
        .map(|x| format!("{:<a$}  {:<b$}  {:<c$}  {}\n", x[0], x[1], x[2], x[3]))
        .collect();
    if !r.staff_eligible {
        out.push_str("(personal overrides are staff-only)\n");
    }
    out
}
#[cfg(test)]
#[path = "staff_flags_tests.rs"]
mod tests;
