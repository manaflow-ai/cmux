//! `acpmux router ledger [--since 24h]`: the router's workaround ledger on this machine
//! (`router_ledger.rs`, RFD 0220 B6), every create that went around placement, with a count per
//! launcher. Read from the file the daemon writes, so it answers with the daemon down too.
//! `--json` prints `{"host", "since", "count", "byLauncher": [...], "events": [...]}`.

use anyhow::Result;
use serde_json::{Value, json};

/// `acpmux router ...`.
#[derive(Debug, clap::Subcommand)]
pub enum RouterCmd {
    /// Creates that went around placement here: pinned to a host at its cap, or started with no
    /// placement decision (a bare `ssh HOST acpmux new`). Who launched each, from where, live
    /// and cap then, and why; then the count per launcher, most first.
    Ledger {
        /// How far back: `30m`, `24h`, `7d` (default 24h).
        #[arg(long, default_value = "24h")]
        since: String,
        /// At most this many of the newest events in the answer (default 50; 0: all).
        #[arg(long, default_value_t = 50)]
        last: usize,
    },
}

/// The answer for the ledger's `lines` since `since` ms.
pub(crate) fn answer(host: &str, since: u64, lines: Vec<Value>, last: usize) -> Value {
    let by = crate::router_ledger::by_launcher(&lines);
    let count = lines.len();
    let skip = if last == 0 { 0 } else { count.saturating_sub(last) };
    let events: Vec<Value> = lines.into_iter().skip(skip).collect();
    json!({"host": host, "since": since, "count": count, "byLauncher": by, "events": events})
}

fn text(answer: &Value) -> String {
    let mut out = format!(
        "{} create(s) went around the router on {} since {}\n",
        answer["count"],
        answer["host"].as_str().unwrap_or_default(),
        answer["since"]
    );
    for row in answer["byLauncher"].as_array().into_iter().flatten() {
        let kinds = row["bypass"]
            .as_object()
            .map(|k| k.iter().map(|(k, v)| format!("{k} {v}")).collect::<Vec<_>>().join(", "))
            .unwrap_or_default();
        out.push_str(&format!(
            "{:>5}  {}  ({kinds})\n",
            row["count"].as_u64().unwrap_or(0),
            row["launcher"].as_str().unwrap_or_default()
        ));
    }
    out
}

pub fn run(cmd: RouterCmd, json_out: bool) -> Result<()> {
    match cmd {
        RouterCmd::Ledger { since, last } => {
            let back = crate::cli::who_else::duration_ms(&since)?;
            let since = crate::store::now_ms().saturating_sub(back);
            let lines = crate::router_ledger::read(&crate::router_ledger::path(), since);
            let answer = answer(&crate::pairing::machine_name(), since, lines, last);
            if json_out {
                crate::cli::output::print_json(&answer);
            } else {
                print!("{}", text(&answer));
            }
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_answer_counts_all_and_keeps_the_newest() {
        let line = |at: u64, who: &str| json!({"at": at, "who": who, "bypass": "unrouted"});
        let lines = vec![line(1, "a"), line(2, "b"), line(3, "a")];
        let a = answer("h", 0, lines, 2);
        assert_eq!(a["count"], json!(3));
        assert_eq!(a["events"].as_array().unwrap().len(), 2);
        assert_eq!(a["events"][0]["at"], json!(2));
        assert_eq!(a["byLauncher"][0]["launcher"], json!("a"));
        assert_eq!(a["byLauncher"][0]["count"], json!(2));
        assert!(text(&a).contains("    2  a  (unrouted 2)"));
    }
}
