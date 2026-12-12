//! `optchat-chief obligations …` and `optchat-chief obligate …` (and so
//! `cmux chief obligations|obligate`): the running host's obligation ledger
//! (brain/obligations.rs).

use std::io::Read;
use std::path::Path;

use crate::brain::obligations::ObligationCall;
use crate::paths::Paths;

pub const USAGE: &str = "optchat-chief obligations [list] [--json]                 the ledger: each red and ask, its owner and clock
optchat-chief obligate KEY TEXT... [--source S]          add one (S: now-red, leo-ask, feed-slo, start-failed, manual)
optchat-chief obligations claim KEY OWNER [--minutes N]  OWNER (a subagent id or a lane) holds it (a lane for N min, default 240)
optchat-chief obligations hold KEY MINUTES WHY...        a dated hold: nobody owes it until then
optchat-chief obligations done KEY [WHY...]              it leaves the ledger
optchat-chief obligations ingest < NOW.json              one feed pass from `tools/now status --breakage --json`
optchat-chief obligations feed [COMMAND...|off]          the command the host runs every 15 min as the feed";

/// `args` start after the program name: `obligations …` or `obligate …`.
pub fn run(args: &[String], home: &Path) -> Result<String, String> {
    let mut words: Vec<String> = Vec::new();
    let mut source = None;
    let mut minutes = None;
    let mut json = false;
    let mut i = 0;
    while i < args.len() {
        let arg = args[i].as_str();
        let mut value = || {
            i += 1;
            args.get(i)
                .cloned()
                .ok_or_else(|| format!("{arg} needs a value\n{USAGE}"))
        };
        match arg {
            "--json" => json = true,
            "--source" => source = Some(value()?),
            "--minutes" => minutes = Some(value()?),
            "--mux-home" | "--home" => {
                value()?;
            }
            "--help" | "-h" => return Ok(USAGE.to_owned()),
            _ => words.push(arg.to_owned()),
        }
        i += 1;
    }
    let mut words = words.into_iter();
    let action = match words.next().as_deref() {
        Some("obligate") => "add".to_owned(),
        Some("obligations") => words.next().unwrap_or_else(|| "list".to_owned()),
        Some(other) => return Err(format!("unknown command {other}\n{USAGE}")),
        None => return Err(USAGE.to_owned()),
    };
    let rest: Vec<String> = words.collect();
    let joined = |from: usize| {
        let text = rest.get(from..).unwrap_or_default().join(" ");
        (!text.trim().is_empty()).then_some(text)
    };
    let mut call = ObligationCall {
        action: action.clone(),
        json,
        source,
        minutes: minutes
            .map(|m| m.parse().map_err(|e| format!("--minutes {m}: {e}")))
            .transpose()?,
        ..ObligationCall::default()
    };
    match action.as_str() {
        "list" => {}
        "add" => {
            call.key = rest.first().cloned();
            call.text = joined(1);
        }
        "claim" => {
            call.key = rest.first().cloned();
            call.owner = rest.get(1).cloned();
        }
        "hold" => {
            call.key = rest.first().cloned();
            call.minutes = rest.get(1).and_then(|m| m.parse().ok());
            call.why = joined(2);
        }
        "done" => {
            call.key = rest.first().cloned();
            call.why = joined(1);
        }
        "ingest" => {
            let mut text = String::new();
            std::io::stdin()
                .read_to_string(&mut text)
                .map_err(|e| format!("reading the feed from stdin: {e}"))?;
            crate::brain::obligations::parse_feed(&text)?;
            call.command = Some(text);
        }
        "feed" => call.command = joined(0),
        other => return Err(format!("unknown action {other}\n{USAGE}")),
    }
    // The same checks the model tool gets.
    let call = ObligationCall::parse(&call.to_json()).map_err(|e| format!("{e}\n{USAGE}"))?;
    crate::tools::ask_obligation(&Paths::new(home).tools_socket, &call)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn strings(words: &[&str]) -> Vec<String> {
        words.iter().map(|w| (*w).to_owned()).collect()
    }

    #[test]
    fn a_bad_call_never_reaches_the_host() {
        let home = Path::new("/nonexistent-chief-home");
        let err = run(&strings(&["obligate", "k"]), home).unwrap_err();
        assert!(err.contains("`text` is required"), "{err}");
        let err = run(&strings(&["obligations", "hold", "k", "x", "why"]), home).unwrap_err();
        assert!(err.contains("minutes"), "{err}");
        // A good one goes to the host, which is not running here.
        let err = run(&strings(&["obligate", "k", "a", "red"]), home).unwrap_err();
        assert!(err.contains("not running"), "{err}");
    }
}
