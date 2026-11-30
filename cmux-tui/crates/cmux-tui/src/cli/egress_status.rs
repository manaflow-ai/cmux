//! `cmux egress status [--json]`: this process's egress gate (cmux-egress): its mode (enforce, log
//! or off), where that mode came from (`CMUX_EGRESS`, the app bundle, a debug build or the release
//! default) and the hosts it found unlisted. A NIGHTLY's bundled CLI run from any shell enforces by
//! its bundle; this is the read-back that shows it (goal privacy-runtime-egress-enforced).
//!
//! Leo: "Ok well we can't be letting important rfds like that take breaks unless I put in fleet
//! wide pauses, esp when this is stuff that materially improves the app"

use cmux_egress::{Mode, ModeSource};
use serde_json::{Value, json};

use super::OutputMode;

const USAGE: &str = "\
cmux egress status [--json]   this process's egress gate: mode (enforce, log or off), where the
                              mode came from (CMUX_EGRESS, the app bundle, a debug build or the
                              release default), and the hosts it found unlisted";

/// Handles `cmux egress ...` before the daemon grammar.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let (first, rest) = command_args.split_first()?;
    if first != "egress" {
        return None;
    }
    let words: Vec<&str> = rest.iter().map(String::as_str).filter(|w| *w != "--json").collect();
    let json = matches!(global.output, OutputMode::Json | OutputMode::JsonLines)
        || rest.iter().any(|w| w == "--json");
    match words.as_slice() {
        [] | ["status"] => {}
        ["help" | "-h" | "--help"] | ["status", "-h" | "--help"] => {
            println!("{USAGE}");
            return Some(0);
        }
        _ => {
            eprintln!("cmux egress: unknown arguments: {}\n\n{USAGE}", words.join(" "));
            return Some(2);
        }
    }
    let status =
        status_json(cmux_egress::mode(), &cmux_egress::mode_source(), &cmux_egress::unlisted());
    if json {
        println!("{status}");
    } else if global.output != OutputMode::Quiet {
        println!("{}", human(&status));
    }
    Some(0)
}

/// The status as one JSON object: `mode`, `source` (`env`, `bundle`, `debug` or `default-log`),
/// `env` (CMUX_EGRESS's value, or null), `bundle_id` (or null) and `unlisted` ([{host, site}]).
pub(super) fn status_json(mode: Mode, source: &ModeSource, unlisted: &[(String, &str)]) -> Value {
    let (env, bundle_id) = match source {
        ModeSource::Env(value) => (Some(value.as_str()), None),
        ModeSource::Bundle(id) => (None, Some(id.as_str())),
        ModeSource::Debug => (None, None),
        ModeSource::Default(id) => (None, id.as_deref()),
    };
    json!({
        "mode": mode.as_str(),
        "source": source.kind(),
        "env": env,
        "bundle_id": bundle_id,
        "unlisted": unlisted
            .iter()
            .map(|(host, site)| json!({"host": host, "site": site}))
            .collect::<Vec<_>>(),
    })
}

fn human(status: &Value) -> String {
    let text = |key: &str| status[key].as_str().unwrap_or("").to_owned();
    let from = match text("source").as_str() {
        "env" => format!("CMUX_EGRESS={}", text("env")),
        "bundle" => format!("the app bundle {}", text("bundle_id")),
        "debug" => "a debug build".to_owned(),
        _ => match status["bundle_id"].as_str() {
            Some(id) => format!("the release default (bundle {id})"),
            None => "the release default".to_owned(),
        },
    };
    let unlisted = status["unlisted"].as_array().map_or(0, Vec::len);
    format!("egress: {} (from {from}); {unlisted} unlisted host(s) in this process", text("mode"))
}

#[cfg(test)]
#[path = "egress_status_tests.rs"]
mod tests;
