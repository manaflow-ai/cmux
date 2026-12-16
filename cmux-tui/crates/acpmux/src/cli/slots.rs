//! `acpmux slots plan`: how many warm lane slots the router wants a host to keep
//! (`placement/slots_plan.rs`). Read-only; asks no daemon.

use anyhow::Result;
use clap::Subcommand;
use serde_json::Value;

#[derive(Subcommand, Debug, PartialEq, Eq)]
pub enum SlotsCmd {
    /// The router's target of warm lane slots per repo for a host: 0 of every repo it keeps when
    /// the router never sends a lane there (held, draining, not a lane host, a person's own
    /// machine), else nothing, so its own demand decides. The fill pass (`wt slots fill`) asks it.
    Plan {
        /// The host to plan for (default: this machine). Its repos come from this machine's
        /// `~/.cache/wt/lane-slots.json`, so another host's plan names none.
        #[arg(long, value_name = "MACHINE")]
        host: Option<String>,
    },
}

pub fn run(cmd: SlotsCmd, json_out: bool) -> Result<()> {
    let SlotsCmd::Plan { host } = cmd;
    let here = crate::hub::host_label();
    let host = host.filter(|h| !h.trim().is_empty()).unwrap_or_else(|| here.to_owned());
    let local = crate::placement::canonical(&host) == crate::placement::canonical(here);
    let repos = if local {
        crate::placement::lane_slots::path()
            .and_then(|p| std::fs::read(p).ok())
            .map(|b| crate::placement::slots_plan::repos_in(&b))
            .unwrap_or_default()
    } else {
        Vec::new()
    };
    let registry = crate::placement::load_registry();
    let refusal =
        crate::placement::slots_plan::refusal_at(registry.as_ref(), &host, crate::store::now_ms())
            .or_else(|| registry.as_ref().and_then(|r| crate::placement::held(Some(r), &host)));
    let v = crate::placement::slots_plan::plan(&host, &repos, refusal.as_deref());
    if json_out {
        crate::output::print_json(&v);
    } else {
        print!("{}", lines(&v, refusal.as_deref()));
    }
    Ok(())
}

/// The plan as text: one line, then one per repo it sets.
fn lines(v: &Value, refusal: Option<&str>) -> String {
    let host = v.get("host").and_then(Value::as_str).unwrap_or_default();
    let mut out = match refusal {
        Some(why) => format!("{host}: the router places no lane here ({why})\n"),
        None => format!("{host}: the router places lanes here; its own demand sizes its slots\n"),
    };
    for (repo, r) in v.get("repos").and_then(Value::as_object).into_iter().flatten() {
        let target = r.get("target").and_then(Value::as_u64).unwrap_or_default();
        out.push_str(&format!("  {repo}: target {target}\n"));
    }
    out
}
