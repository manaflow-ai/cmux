//! `acpmux session route [HOST/NAME] [--facts FILE] [--show-facts]`: one death-routing step
//! (`death_route.rs`). Named, the session's facts start from what this machine's hub knows
//! (`death_route::observe`); the caller's FACTS lie over them.

use super::*;
use anyhow::Context;
use std::future::Future;
use std::path::PathBuf;
use std::time::Duration;
use tokio::time::{Instant, timeout_at};

const HUB_READ_BUDGET: Duration = Duration::from_secs(3);
/// How long the other-routes probe (`reach HOST true`) gets before the link's reading stands.
// timeout: a second opinion on a host the link reads down; past it the link's reading stands
// (`OtherRoutes::Unrun`), as it did before the probe.
const OTHER_ROUTES_BUDGET: Duration = Duration::from_secs(20);

/// What the other routes said of a host this hub's link reads down.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OtherRoutes {
    /// It answered on some route (reach: tailnet, ssh, the carrier): up, whatever the link says.
    Answered,
    /// No route answered: the link's reading stands.
    Silent,
    /// The probe did not run (no `reach`, past its budget): the link's reading stands.
    Unrun,
}

/// SEEN (the hub's facts) once every route has had its say: a host whose only "down" is this hub's
/// link (the caller gave no `host_down` of its own) is asked over every other route by PROBE before
/// that one route makes it dead. A host that answers anywhere is not down: no move, no successor.
/// 2026-11-30 04:0xZ vm-a (108 sessions) drew three false deaths when only the hub's
/// direct tailnet path failed and the carrier got through; 06:0xZ two more VMs answered
/// reach at load 7 and 1 while their lanes were marked dead (cmuxterm-hq docs/handbook/
/// host-unreachable-on-primary-route-while-a-tunnel-route-exists.md).
fn every_route_says(seen: Value, given: &Value, probe: impl FnOnce(&str) -> OtherRoutes) -> Value {
    if given.get("host_down").is_some() || seen.get("host_down") != Some(&json!(true)) {
        return seen;
    }
    let host = seen.get("host").and_then(Value::as_str).unwrap_or_default().to_owned();
    if host.is_empty() {
        return seen;
    }
    let mut seen = seen;
    if probe(&host) == OtherRoutes::Answered {
        if let Some(m) = seen.as_object_mut() {
            m.insert("host_down".to_owned(), json!(false));
            m.remove("dead_seconds");
            m.insert(
                "host_down_why".to_owned(),
                json!("this hub's link is down, but the host answered reach on another route"),
            );
        }
    }
    seen
}

/// `reach HOST true` within [`OTHER_ROUTES_BUDGET`]: every route reach knows, the carrier included.
async fn reach_answers(host: &str) -> OtherRoutes {
    let mut cmd = tokio::process::Command::new("reach");
    cmd.args(["--timeout", &OTHER_ROUTES_BUDGET.as_secs().to_string(), host, "true"])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    // timeout: reach's own --timeout plus room to exit; a reach that outlives it is `Unrun`.
    match tokio::time::timeout(OTHER_ROUTES_BUDGET + Duration::from_secs(5), cmd.status()).await {
        Ok(Ok(st)) if st.success() => OtherRoutes::Answered,
        Ok(Ok(_)) => OtherRoutes::Silent,
        _ => OtherRoutes::Unrun,
    }
}

/// Optional observations share one deadline, including the connection handshake. A silent
/// hub must not keep the caller from deciding recovery from the facts it already has.
async fn hub_read<T>(
    deadline: Instant,
    operation: &str,
    read: impl Future<Output = Result<T>>,
) -> Option<T> {
    match timeout_at(deadline, read).await {
        Ok(Ok(value)) => Some(value),
        Ok(Err(error)) => {
            eprintln!("session route: {operation} failed ({error:#}); using the available facts");
            None
        }
        Err(_) => {
            eprintln!(
                "session route: {operation} exceeded the hub read budget; using the available facts"
            );
            None
        }
    }
}

/// The caller's facts as JSON: FILE, `-` for stdin, or none.
fn caller_facts(facts: Option<&PathBuf>) -> Result<Value> {
    let Some(path) = facts else { return Ok(json!({})) };
    let text = if path.as_os_str() == "-" {
        let mut buf = String::new();
        std::io::Read::read_to_string(&mut std::io::stdin(), &mut buf)?;
        buf
    } else {
        std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?
    };
    serde_json::from_str(&text).context("facts are not the death-route JSON")
}

/// What the hub here knows of `key`; with no daemon to ask, nothing (said on stderr), so the
/// caller's facts decide alone as before.
async fn hub_facts(key: &str) -> Value {
    let deadline = Instant::now() + HUB_READ_BUDGET;
    let Some(client) = hub_read(deadline, "connecting to acpmux", connect(false)).await else {
        return json!({"key": key});
    };
    let peers = hub_read(deadline, "reading peers", client.request("_acpmux/peers", json!({})))
        .await
        .unwrap_or_else(|| json!({}));
    let snapshot = if crate::death_route::observe::host_of(key).is_empty() {
        None
    } else {
        hub_read(
            deadline,
            "reading the peer snapshot",
            client.request("_acpmux/peer_snapshot", json!({"sessionId": key})),
        )
        .await
    };
    crate::death_route::observe::observe(key, &peers, snapshot.as_ref(), crate::store::now_ms())
}

pub(super) async fn run(
    session: Option<String>,
    facts: Option<PathBuf>,
    show_facts: bool,
) -> Result<()> {
    if session.is_none() && facts.is_none() {
        return Err(anyhow!("name the dead session (HOST/NAME) or give --facts FILE"));
    }
    let given = caller_facts(facts.as_ref())?;
    let key = session.or_else(|| given.get("key").and_then(Value::as_str).map(str::to_owned));
    let seen = match key.as_deref().filter(|k| k.contains('/')) {
        Some(k) => hub_facts(k).await,
        None => json!({}),
    };
    let probed = match seen.get("host").and_then(Value::as_str) {
        Some(h)
            if given.get("host_down").is_none() && seen.get("host_down") == Some(&json!(true)) =>
        {
            Some(reach_answers(h).await)
        }
        _ => None,
    };
    let seen = every_route_says(seen, &given, |_| probed.unwrap_or(OtherRoutes::Unrun));
    let merged = crate::death_route::observe::merge(seen, given);
    let f: crate::death_route::Facts =
        serde_json::from_value(merged.clone()).context("facts are not the death-route JSON")?;
    let step = serde_json::to_value(crate::death_route::route(&f))?;
    if show_facts {
        print_json(&json!({"facts": merged, "step": step}));
    } else {
        print_json(&step);
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "route_death_tests.rs"]
mod tests;
