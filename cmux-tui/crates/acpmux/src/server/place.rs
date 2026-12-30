//! `_acpmux/place` (`acpmux host place`): where new work should go, from
//! this machine's health and each connected peer's last reading
//! (`peer_health.rs`), weighed by `placement.rs`. Asks no machine: the peers'
//! numbers are the ones their links already keep. Part of the request
//! handler (`requests.rs`); `dispatch --host auto` calls `pick`, which leaves
//! out the hosts design/agent-dispatch.md keeps new lanes off
//! (`dispatch_hosts`), and the sub-session tool's host `auto` weighs this
//! machine with the same engine (`subsession_host`).

use super::Origin;
use crate::hub::Hub;
use crate::placement::repo_manifest::{LocalBuildGuard, PlacementPreference, RepoPlacementHint};
use crate::placement::{Candidate, Work, local_share};
use crate::rpc::RpcError;
use cmux_host_budget::place::{
    Asked, Headroom, HereBudget, Inputs, Override, Placement, Room, Setting, Work as BudgetWork,
    decide,
};
use serde_json::{Value, json};

#[path = "place_hub_health.rs"]
mod hub_health;

/// `_acpmux/peers`: trigger a coalesced non-blocking hub-health refresh when any live hub peer
/// has a missing or stale health reading, then return the current peer listing.
pub(super) fn peers(hub: &Hub) -> Value {
    hub_health::refresh_background(hub);
    let default_machine = hub.default_machine.lock().unwrap_or_else(|e| e.into_inner()).clone();
    match default_machine {
        Some(default_machine) => json!({"peers": hub.peers(), "defaultMachine": default_machine}),
        None => json!({"peers": hub.peers()}),
    }
}

/// `{"work": "agent"|"build", "harness": id, "offInteractive": bool, "outdatedOk": bool,
/// "skip": [host]}` →
/// `placement::place_demoting`'s verdict. With `offInteractive` (a command-line `new` on a machine a
/// person works at, `cli/place.rs`), the machines the registry marks interactive
/// (`placement::interactive`), this one included, are not candidates. With `outdatedOk` (a
/// `session move`, which reaches the peer's own daemon over ssh), a peer whose only fault is a
/// stale build (`placement::only_outdated`) stays a candidate, its host row marked
/// `outdated: true` with the `refresh` command that updates it.
/// `skip`: the machines whose remote chain already refused this one start (`cli/place.rs`
/// `try_next`), out for the rest of it only. A peer whose chain refused a start lately goes
/// after the others (`refusing`). `harness` (the request's, else its `model`'s or `preset`'s,
/// else this daemon's default; `placed_harness`): a machine whose sign-in for it is broken
/// (`placement::sign_in`), or that cannot sign a Claude start in from another machine
/// (`placement::signed_in`), is not a candidate, in `down` with why.
pub(super) async fn place(hub: &Hub, params: &Value) -> Value {
    if crate::placement::move_place::asked(params) {
        return move_cloud(params).await;
    }
    let work = match params.get("work").and_then(Value::as_str) {
        Some("build") => Work::Build,
        _ => Work::Agent,
    };
    let off_interactive = params.get("offInteractive").and_then(Value::as_bool) == Some(true);
    let outdated_ok = params.get("outdatedOk").and_then(Value::as_bool) == Some(true);
    // The app's chat chip weighs only this machine and the linked ones (`chat_place.rs`): it
    // asks no machine through the hub.
    if params.get("hubHealth").and_then(Value::as_bool) != Some(false) {
        hub_health::refresh(hub).await;
    }
    let (candidates, mut down, outdated) = candidates_with(hub, outdated_ok).await;
    let demoted = refusing(&candidates, &hub.start_refusals, crate::store::now_ms());
    let registry = crate::placement::load_registry();
    let candidates = skipped(candidates, params.get("skip"), &mut down);
    let harness = placed_harness(hub, params).await;
    let family = hub.admission_family(harness.as_deref()).await;
    let candidates = crate::placement::signed_in(candidates, &family, &mut down);
    let mut candidates =
        signed_out(candidates, harness.as_deref(), crate::store::now_ms(), &mut down);
    if off_interactive {
        candidates = off_interactive_hosts(candidates, registry.as_ref());
        down.retain(|(name, _)| !crate::placement::interactive(registry.as_ref(), name));
    }
    let verdict = crate::placement::place_demoting(&candidates, &demoted, registry.as_ref(), work);
    let verdict = with_outdated(crate::placement::with_down(verdict, &down), &outdated);
    crate::shadow_admission::with_shadow("place", verdict, &candidates)
}

/// `_acpmux/place` with `"to": "cloud"`: a move to Cloud (`placement::move_place`), held by the
/// same holds and placement hold as every placement, through the plan caps, and logged as an
/// admission line (site `move-cloud`). With the caps on and no plan given, this machine's own
/// Cloud credential reads the plan and machines when it has one.
async fn move_cloud(params: &Value) -> Value {
    use crate::placement::{move_place, tier_gate};
    #[allow(unused_mut)]
    let mut ask = move_place::Ask::of(params);
    let caps_on = tier_gate::on();
    #[cfg(unix)]
    if caps_on && ask.plan.is_none() {
        use tier_gate::Fleet as _;
        let env = |k: &str| std::env::var(k).ok();
        if let Ok(cloud) = crate::placement::sub_fork::CloudMachines::from_env(env) {
            if let Ok((plan, list)) = cloud.read().await {
                ask.plan = Some(plan);
                ask.machines = Some(list);
            }
        }
    }
    let registry = crate::placement::load_registry();
    let held = |name: &str| crate::placement::held(registry.as_ref(), name);
    let verdict = move_place::decide(&ask, held, caps_on);
    crate::shadow_admission::with_shadow("move-cloud", verdict, &[])
}

/// `candidates` without the ones `skip` names (`place`), each in `down` with why.
fn skipped(
    candidates: Vec<Candidate>,
    skip: Option<&Value>,
    down: &mut Vec<(String, String)>,
) -> Vec<Candidate> {
    let skip: Vec<String> = skip
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(crate::placement::canonical).collect())
        .unwrap_or_default();
    let (kept, out) =
        leave_out(candidates, |name| skip.contains(&crate::placement::canonical(name)));
    down.extend(out.into_iter().map(|n| (n, "its remote chain refused this start".to_owned())));
    kept
}

/// `dispatch --host auto`'s pick for `brief` (`pick`), for the harness `params` names
/// (`placed_harness`).
pub(super) async fn pick_for(hub: &Hub, brief: &str, params: &Value) -> Value {
    let harness = placed_harness(hub, params).await;
    pick(hub, brief_work(brief), harness.as_deref()).await
}

/// The harness a placement is for: the request's `harness`, else the one its `model`
/// (`HARNESS/MODEL`) names, else its `preset`'s, else this daemon's default harness.
pub(super) async fn placed_harness(hub: &Hub, params: &Value) -> Option<String> {
    let given = |k: &str| params.get(k).and_then(Value::as_str).filter(|s| !s.is_empty());
    if let Some(h) = given("harness") {
        return Some(h.to_owned());
    }
    if let Some(m) = given("model") {
        return Some(m.split_once('/').map_or(m, |(h, _)| h).to_owned());
    }
    let cfg = hub.config.read().await;
    if let Some(p) = given("preset") {
        return cfg.presets.get(p).map(|p| p.harness.clone());
    }
    cfg.default_harness.clone()
}

/// `candidates` without the ones whose sign-in for `harness` is broken (`placement::sign_in`),
/// each in `down` with why. A peer's reading is aged by how long ago its link took it.
fn signed_out(
    candidates: Vec<Candidate>,
    harness: Option<&str>,
    now: u64,
    down: &mut Vec<(String, String)>,
) -> Vec<Candidate> {
    let Some(harness) = harness else { return candidates };
    let mut kept = Vec::with_capacity(candidates.len());
    for c in candidates {
        let since = c.health_at.map_or(0, |at| now.saturating_sub(at));
        match crate::placement::sign_in::broken(&c.health, harness, since) {
            Some(why) => down.push((c.name, why)),
            None => kept.push(c),
        }
    }
    kept
}

/// `verdict` with each host `outdated` names marked `outdated: true` and its `refresh` command.
fn with_outdated(mut verdict: Value, outdated: &[String]) -> Value {
    for h in verdict.get_mut("hosts").and_then(Value::as_array_mut).into_iter().flatten() {
        let Some(name) = h.get("name").and_then(Value::as_str).map(str::to_owned) else {
            continue;
        };
        if outdated.contains(&name)
            && let Some(o) = h.as_object_mut()
        {
            o.insert("outdated".into(), json!(true));
            o.insert("refresh".into(), json!(crate::placement::refresh_command(&name)));
        }
    }
    verdict
}

/// `candidates` without the machines the registry marks interactive.
fn off_interactive_hosts(candidates: Vec<Candidate>, registry: Option<&Value>) -> Vec<Candidate> {
    leave_out(candidates, |name| crate::placement::interactive(registry, name)).0
}

/// `candidates` without the ones `out` names, and the names of those left out.
fn leave_out(
    candidates: Vec<Candidate>,
    out: impl Fn(&str) -> bool,
) -> (Vec<Candidate>, Vec<String>) {
    let (left_out, kept): (Vec<Candidate>, Vec<Candidate>) =
        candidates.into_iter().partition(|c| out(&c.name));
    (kept, left_out.into_iter().map(|c| c.name).collect())
}

/// This machine as a candidate, with its health read now. While AutoCloud is on, the reading
/// also carries `localShare`: the share setting and what cmux and its agents use now, which
/// `placement::weigh` turns into one more room term (`placement/local_share.rs`).
async fn this_machine(hub: &Hub) -> Candidate {
    let mut health = super::peer_status::host_health(hub, Origin::Peer).await;
    if let Some(percent) = local_share::read_now()
        && let Some(o) = health.as_object_mut()
    {
        o.insert("localShare".into(), share_usage(hub, percent).await.to_json());
    }
    Candidate {
        name: crate::hub::host_label().to_owned(),
        local: true,
        health,
        health_at: Some(crate::store::now_ms()),
        via_hub: false,
        unreachable: None,
    }
}

/// `dispatch --host auto`'s pick (and the host a dispatch on a busy machine suggests): this
/// machine and every connected peer `dispatch_hosts` keeps, weighed for `work`, without the
/// ones that cannot sign `harness` in (`placement::signed_in`, `signed_out`).
pub(super) async fn pick(hub: &Hub, work: Work, harness: Option<&str>) -> Value {
    let registry = crate::placement::load_registry();
    hub_health::refresh(hub).await;
    let (candidates, _) = candidates(hub).await;
    // A brief goes to its host's daemon over a direct link (`requests.rs` `dispatch_brief`):
    // a machine only the hub reaches takes none yet.
    let candidates: Vec<Candidate> = candidates.into_iter().filter(|c| !c.via_hub).collect();
    let mut down = Vec::new();
    let family = hub.admission_family(harness).await;
    let candidates = crate::placement::signed_in(candidates, &family, &mut down);
    let candidates = signed_out(candidates, harness, crate::store::now_ms(), &mut down);
    let demoted = refusing(&candidates, &hub.start_refusals, crate::store::now_ms());
    // The shadow judges only the hosts the pick weighs, not the ones `dispatch_hosts` leaves out.
    let (weighed, _) = dispatch_hosts(candidates.clone(), registry.as_ref(), work);
    let verdict = dispatch_place(candidates, &demoted, registry.as_ref(), work);
    let verdict = crate::placement::with_down(verdict, &down);
    crate::shadow_admission::with_shadow("pick", verdict, &weighed)
}

/// `placement::place_demoting` over the hosts `dispatch_hosts` keeps. With no pick, `why` also
/// names the hosts it left out and why, which the verdict's `hosts` no longer lists.
fn dispatch_place(
    candidates: Vec<Candidate>,
    demoted: &[(String, String)],
    registry: Option<&Value>,
    work: Work,
) -> Value {
    let (kept, left_out) = dispatch_hosts(candidates, registry, work);
    let mut v = crate::placement::place_demoting(&kept, demoted, registry, work);
    if v.get("pick").is_some_and(Value::is_null) && !left_out.is_empty() {
        let why = v.get("why").and_then(Value::as_str).unwrap_or_default();
        let why = format!(
            "{why}. `dispatch --machine auto` never starts a new lane on {}: a machine a person \
works at or that runs a person's own apps (fleet-registry.json interactive, leo-mac, attended \
or leo-apps), and for an agent lane a last-resort host (lanes.last_resort), which takes \
captures and builds only (design/agent-dispatch.md)",
            left_out.join(", ")
        );
        if let Some(o) = v.as_object_mut() {
            o.insert("why".into(), json!(why));
        }
    }
    v
}

/// The hosts `dispatch --host auto` may start a new lane on, and the names of those it may not
/// (design/agent-dispatch.md, "Placement and host policy"): the `off_interactive_hosts` filter,
/// widened to every machine that is a person's own (`placement::personal`: the interactive ones,
/// this one included, and the registry's `leo-apps` ones), and for an agent lane also without a
/// last-resort host (`placement::last_resort`).
fn dispatch_hosts(
    candidates: Vec<Candidate>,
    registry: Option<&Value>,
    work: Work,
) -> (Vec<Candidate>, Vec<String>) {
    leave_out(candidates, |name| {
        crate::placement::personal(registry, name)
            || (work == Work::Agent && crate::placement::last_resort(registry, name))
    })
}

/// This machine and every connected peer, with their last readings, and every other peer with
/// why it is none (`split_peers`).
async fn candidates(hub: &Hub) -> (Vec<Candidate>, Vec<(String, String)>) {
    let (candidates, down, _) = candidates_with(hub, false).await;
    (candidates, down)
}

/// [`candidates`], and with `outdated_ok` the peers whose only fault is a stale build kept as
/// candidates (`split_peers_with`), named in the third list.
async fn candidates_with(
    hub: &Hub,
    outdated_ok: bool,
) -> (Vec<Candidate>, Vec<(String, String)>, Vec<String>) {
    let (peers, down, outdated) = split_peers_with(hub.peers(), outdated_ok);
    let mut candidates = vec![this_machine(hub).await];
    candidates.extend(peers);
    (candidates, down, outdated)
}

/// The `peers` whose own remote chain refused a start while that record is fresh at `now_ms`
/// (`start_refusals.rs`), each with the refusal and its time: the pick puts them after every
/// other host but still weighs them (`placement::place_demoting`).
fn refusing(
    peers: &[Candidate],
    refusals: &crate::start_refusals::StartRefusals,
    now_ms: u64,
) -> Vec<(String, String)> {
    peers
        .iter()
        .filter_map(|peer| {
            let r = refusals.fresh(&peer.name, now_ms)?;
            Some((peer.name.clone(), crate::start_refusals::line(&r, now_ms)))
        })
        .collect()
}

/// Peer rows split into candidates and the names of the others with why
/// (`placement::peer_down`): a peer is one only while its link is up.
#[cfg(test)]
fn split_peers(rows: Vec<Value>) -> (Vec<Candidate>, Vec<(String, String)>) {
    let (peers, down, _) = split_peers_with(rows, false);
    (peers, down)
}

/// [`split_peers`]; with `outdated_ok`, a peer whose only fault is its build
/// (`placement::only_outdated`) is a candidate too, and named in the third list.
fn split_peers_with(
    rows: Vec<Value>,
    outdated_ok: bool,
) -> (Vec<Candidate>, Vec<(String, String)>, Vec<String>) {
    let mut down = Vec::new();
    let mut peers = Vec::new();
    let mut outdated = Vec::new();
    // Read once for every row: the transfers to a peer that failed lately (`placement/reach.rs`).
    let failures = crate::placement::reach::Failures::load();
    let now = crate::store::now_ms();
    let peer = |row: &Value| Candidate::peer_at(row, now, &failures);
    let registry = crate::placement::load_registry();
    for row in rows {
        if outdated_ok && crate::placement::only_outdated(&row) {
            if let Some(c) = peer(&row) {
                outdated.push(c.name.clone());
                peers.push(c);
            }
            continue;
        }
        match crate::placement::peer_down(&row) {
            None => peers.extend(peer(&row)),
            Some(why) => {
                if let Some(name) = row.get("name").and_then(Value::as_str) {
                    // A hands-off or held machine says so first: "not connected" alone reads as a
                    // fault to fix, and hides the hold that refuses it when it is up
                    // (`placement::registry_held`: `agent_sessions: false`, a hold, a reservation).
                    let why = match crate::placement::registry_held(registry.as_ref(), name) {
                        Some(held) => format!("{held} ({why})"),
                        None => why,
                    };
                    down.push((name.to_owned(), why));
                }
            }
        }
    }
    (peers, down, outdated)
}

/// A sub-session's `host` (`start_session`, `server/subsessions.rs`). A
/// family lives on one daemon, so this machine is the only host a sub-session
/// starts on: `auto` (`auto-build` for a build) weighs it alone with
/// `placement::place`, as `pick` weighs every host, and the start goes ahead
/// only when the engine places the work here. `Ok(None)`: no host, or this
/// machine's own name (an explicit host, unchecked, as `new --host`);
/// `Ok(Some(line))`: placed here, and why (`placement::placed`).
pub(super) async fn subsession_host(
    hub: &Hub,
    host: Option<&str>,
) -> Result<Option<String>, RpcError> {
    let Some(host) = host.filter(|h| !h.trim().is_empty()) else { return Ok(None) };
    let here = crate::hub::host_label();
    let Some(work) = Work::of_host(host) else {
        if crate::placement::canonical(host) == crate::placement::canonical(here) {
            return Ok(None);
        }
        return Err(RpcError::invalid_params(format!(
            "start_session refused: a sub-session starts only on this machine ({here}), not on {host:?}. Pass host \"auto\" to check this machine has room first, or leave host out. To run work on another machine, tell the user: `acpmux new --machine auto` places a session on the machine with the most room."
        ))
        .with_data(json!({"reason": "subsessions.host_unsupported", "host": here})));
    };
    let here = [this_machine(hub).await];
    let verdict = crate::placement::place(&here, crate::placement::load_registry().as_ref(), work);
    let verdict = crate::shadow_admission::with_shadow("subsession", verdict, &here);
    placed_here(&verdict).map(Some)
}

/// What a `start_session` asks that decides where it may run (`subsession_off_here`).
#[derive(Debug, Clone, Copy, Default)]
pub(super) struct SubsessionAsk {
    /// A `host` was named (`local`, this machine, `auto`, another): kept as today.
    pub host: bool,
    /// The caller is an agent session, not the person (the app).
    pub agent: bool,
    /// A `cwd` or `worktree: true`: the work is this machine's checkout.
    pub here_files: bool,
    /// An explicit `fork: true` or a named `parent`: the family lives on this daemon.
    pub fork: bool,
}

/// Off switch for `subsession_off_here`: `ACPMUX_SUBSESSION_PLACE=0`.
pub(super) fn subsession_place_off() -> bool {
    std::env::var("ACPMUX_SUBSESSION_PLACE").is_ok_and(|v| v.trim() == "0")
}

/// Whether an agent's sub-session start goes to a fleet host instead of this daemon: this
/// machine is one a person works at (`placement::interactive`, registry-driven: no registry,
/// no change) and the ask names nothing that binds it here (`SubsessionAsk`). `new` already
/// does this for a command-line start (`cli/place.rs` `new_target`); agents' helpers did not,
/// so every coordinator's helpers ran on the person's Mac.
pub(super) fn subsession_off_here(
    registry: Option<&Value>,
    here: &str,
    ask: SubsessionAsk,
    off: bool,
) -> bool {
    !off && ask.agent
        && !ask.host
        && !ask.here_files
        && !ask.fork
        && crate::placement::interactive(registry, here)
}

/// The fleet host `pick` places `work` on, off this machine; `None` when it places it here or
/// finds none (the start then stays here, as before).
pub(super) async fn fleet_host(hub: &Hub, work: Work, harness: Option<&str>) -> Option<String> {
    fleet_pick(&pick(hub, work, harness).await)
}

fn fleet_pick(v: &Value) -> Option<String> {
    if v.get("local").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    v.get("pick").and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned)
}

/// The placed line of a verdict on this machine alone, or why it has no room.
fn placed_here(verdict: &Value) -> Result<String, RpcError> {
    if let Some(placed) = crate::placement::placed(verdict) {
        return Ok(placed);
    }
    let me = verdict.pointer("/hosts/0").cloned().unwrap_or(Value::Null);
    let text = |k: &str| me.get(k).and_then(Value::as_str).filter(|s| !s.is_empty());
    let name = text("name").unwrap_or("this machine");
    let refused = text("refused").unwrap_or("no room");
    let why = text("why").map(|w| format!(" ({w})")).unwrap_or_default();
    Err(RpcError::invalid_params(format!(
        "start_session refused: not placed on {name}: {refused}{why}. A sub-session starts only on this machine, so host auto weighs only this one. Do the work in this session, or leave host out to start it here regardless."
    ))
    .with_data(json!({"reason": "subsessions.no_room", "placement": verdict})))
}

/// Why the registry's role for `host` forbids `work` (no lanes entry; no
/// builds; an agent lane on a last-resort host), whatever its load: the check an
/// explicit `dispatch --host` gets. A host the registry does not list, or no
/// registry, forbids nothing.
pub(super) fn role_refusal(host: &str, work: Work) -> Option<String> {
    named_refusal(&crate::placement::load_registry()?, host, work)
}

/// `role_refusal` against `registry`.
fn named_refusal(registry: &Value, host: &str, work: Work) -> Option<String> {
    let hosts = crate::placement::lane_hosts(Some(registry))?;
    crate::placement::registry_lanes(&hosts, host)?;
    let only = [Candidate {
        name: host.to_owned(),
        local: false,
        health: Value::Null,
        health_at: None,
        via_hub: false,
        unreachable: None,
    }];
    let v = crate::placement::place(&only, Some(registry), work);
    if let Some(r) = v.pointer("/hosts/0/refused").and_then(Value::as_str) {
        return Some(format!("{host}: {r}"));
    }
    last_resort_refusal(Some(registry), host, work)
}

/// Why a dispatch that runs on this machine (`--host local`, a peer's dispatch, a forwarded
/// one, or `auto` placed here) may not: an agent lane on a last-resort host
/// (`last_resort_refusal`), checked where the lane would start, whatever the sender checked.
pub(super) fn here_refusal(work: Work) -> Option<String> {
    let registry = crate::placement::load_registry();
    last_resort_refusal(registry.as_ref(), crate::hub::host_label(), work)
}

/// design/agent-dispatch.md: an explicit target of the last-resort host "is rejected unless its
/// work kind is `capture` or `build`": an agent lane on a `lanes.last_resort` host.
fn last_resort_refusal(registry: Option<&Value>, host: &str, work: Work) -> Option<String> {
    (work == Work::Agent && crate::placement::last_resort(registry, host)).then(|| {
        format!(
            "{host}: a last-resort host (lanes.last_resort) takes a dispatched capture or build, never an agent lane"
        )
    })
}

/// What a dispatched brief is: a build when it mentions building or captures
/// (the rule `dispatch` always had), else an agent lane.
pub(super) fn brief_work(brief: &str) -> Work {
    let text = brief.to_ascii_lowercase();
    if text.contains("capture") || text.contains("build") { Work::Build } else { Work::Agent }
}

/// `_acpmux/place_chat`: where a new chat runs when the person picked Auto in its Where menu,
/// factoring in any repository placement hint from `.cmux/setup.json` for `cwd`, host-level
/// local-build-guard status (`CMUX_LOCAL_BUILD_GUARD_ACTIVE` / `host-capabilities.json`),
/// multi-peer `defaultMachine` -> `fallbackMachines` failover, and falling back to
/// `cmux_host_budget::place::decide` from this host's budget read now.
pub(super) async fn place_chat(hub: &Hub, params: &Value) -> Value {
    let here = crate::host_pressure::Meter::shared().current().await.map(|verdict| {
        let reading = crate::host_pressure::Reading::from(&verdict);
        let level = crate::host_pressure::level_for(&reading, crate::host_pressure::Level::Normal);
        HereBudget { level, over: verdict.over }
    });
    let is_auto = matches!(params.get("where").and_then(Value::as_str), None | Some("auto"));
    let (hint, local_build_guard) = if is_auto {
        let cwd = params
            .get("cwd")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(std::path::PathBuf::from);
        let here_host = crate::hub::host_label().to_owned();
        tokio::task::spawn_blocking(move || {
            let hint = cwd.and_then(|dir| crate::placement::repo_manifest::load_for_cwd(&dir));
            let guard = crate::placement::repo_manifest::load_local_build_guard(&here_host);
            (hint, guard)
        })
        .await
        .unwrap_or_else(|_| (None, LocalBuildGuard::default()))
    } else {
        (None, LocalBuildGuard::default())
    };
    let needs_remote = hint.as_ref().is_some_and(RepoPlacementHint::prefers_remote)
        || (local_build_guard.blocked
            && hint.as_ref().and_then(|h| h.prefer) != Some(PlacementPreference::Local));
    let (peers, default_machine, registry) = if needs_remote {
        let peers = hub.peers();
        let default_machine = hub.default_machine.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let registry = crate::placement::load_registry();
        (peers, default_machine, registry)
    } else {
        (Vec::new(), None, None)
    };
    let decision = place_chat_decision_with_context(
        params,
        here,
        &peers,
        default_machine.as_deref(),
        hint.as_ref(),
        registry.as_ref(),
        &local_build_guard,
    );
    with_fork(decision, params, crate::fork_place::enabled())
}

/// Compatibility helper for callers that still pass the removed Labs gate.
#[cfg_attr(not(test), allow(dead_code))]
pub(super) fn auto_targets_gated(params: &Value, _labs: bool) -> Value {
    params.clone()
}

/// `reply` with fork placement's `fork` (`fork_place.rs`) when `cloud.autoCloud` is on: a chat
/// started from a chat on a forkable Cloud machine (`parent`) goes to a fork of that machine
/// under `key`; otherwise `fork` says why it keeps `placement` (the warm path). Off, the reply is
/// as it was.
pub(super) fn with_fork(mut reply: Value, params: &Value, enabled: bool) -> Value {
    let parent = crate::fork_place::parent_of(params);
    let key = params.get("key").and_then(Value::as_str).unwrap_or_default();
    if let (Some(place), Some(obj)) =
        (crate::fork_place::decide_capped(enabled, parent.as_ref(), key), reply.as_object_mut())
    {
        if let crate::fork_place::ForkPlace::Fork { machine, client_key } = &place {
            crate::fork_spec::log(
                &crate::fork_spec::ForkSpec::preset(crate::fork_spec::Preset::CloudPlace),
                machine,
                client_key,
            );
        }
        obj.insert("fork".into(), crate::fork_place::to_json(&place));
    }
    reply
}

/// `{"where": "auto"|"here"|PLACE, "targets": [{"place", "headroom"}], "cwd": PATH?}` and this
/// host's budget (`None`: not read) -> the serialized `Decision`, its reason's words as `why`,
/// and the number of `targets`. Picking Auto for this chat is the opt-in, so Auto is on for this
/// call only. No targets (no Cloud machine, or not signed in) keeps the chat here and says why.
#[cfg_attr(not(test), allow(dead_code))]
pub(super) fn place_chat_decision(params: &Value, here: Option<HereBudget>) -> Value {
    place_chat_decision_with_peers(params, here, &[], None)
}

/// Like [`place_chat_decision`], also considering connected healthy peer rows from `hub.peers()`.
#[cfg_attr(not(test), allow(dead_code))]
pub(super) fn place_chat_decision_with_peers(
    params: &Value,
    here: Option<HereBudget>,
    peers: &[Value],
    default_machine: Option<&str>,
) -> Value {
    let is_auto = matches!(params.get("where").and_then(Value::as_str), None | Some("auto"));
    let hint = if is_auto {
        params.get("cwd").and_then(Value::as_str).filter(|s| !s.is_empty()).and_then(|cwd| {
            crate::placement::repo_manifest::load_for_cwd(std::path::Path::new(cwd))
        })
    } else {
        None
    };
    place_chat_decision_with_hint(params, here, peers, default_machine, hint.as_ref(), None)
}

#[cfg_attr(not(test), allow(dead_code))]
pub(super) fn place_chat_decision_with_hint(
    params: &Value,
    here: Option<HereBudget>,
    peers: &[Value],
    default_machine: Option<&str>,
    hint: Option<&RepoPlacementHint>,
    registry: Option<&Value>,
) -> Value {
    place_chat_decision_with_context(
        params,
        here,
        peers,
        default_machine,
        hint,
        registry,
        &LocalBuildGuard::default(),
    )
}

pub(super) fn place_chat_decision_with_context(
    params: &Value,
    here: Option<HereBudget>,
    peers: &[Value],
    default_machine: Option<&str>,
    hint: Option<&RepoPlacementHint>,
    registry: Option<&Value>,
    local_build_guard: &LocalBuildGuard,
) -> Value {
    let force = match params.get("where").and_then(Value::as_str) {
        None | Some("auto") => Override::None,
        Some("here") => Override::Here,
        Some(other) => Override::To(other.to_owned()),
    };
    let rooms: Vec<Room> = params
        .get("targets")
        .and_then(Value::as_array)
        .map(|targets| targets.iter().filter_map(chat_target).collect())
        .unwrap_or_default();
    let count = params.get("targets").and_then(Value::as_array).map_or(0, Vec::len);

    if matches!(force, Override::None) {
        if let Some(hint) = hint
            && hint.prefer == Some(PlacementPreference::Local)
        {
            return repo_manifest_local_decision(hint, count);
        }
        let repo_wants_remote = hint.is_some_and(RepoPlacementHint::prefers_remote);
        if repo_wants_remote || local_build_guard.blocked {
            let effective_default =
                hint.and_then(|h| h.default_machine.as_deref()).or(default_machine);
            let merged = merge_peer_rooms(&rooms, peers, effective_default, registry);
            if let Some(pick) =
                select_remote_target(hint, default_machine, local_build_guard, &merged)
            {
                return remote_placement_decision(&pick, hint, local_build_guard, merged.len());
            }
        }
    }

    let is_auto = matches!(force, Override::None);
    let setting = Setting { auto: true, ..Setting::default() };
    let inputs =
        Inputs { work: BudgetWork::Session, asked: Asked::Auto, here, setting: &setting, force };
    let decision = decide(&inputs, || rooms);
    let mut v = serde_json::to_value(&decision).unwrap_or_else(|_| json!({}));
    if let Some(obj) = v.as_object_mut() {
        obj.insert("why".into(), json!(decision.reason.to_string()));
        obj.insert("targets".into(), json!(count));
        if is_auto
            && local_build_guard.blocked
            && let Some(reason_obj) = obj.get_mut("reason").and_then(Value::as_object_mut)
        {
            reason_obj.insert("localBuildsBlocked".into(), json!(true));
        }
    }
    v
}

fn is_cloud_place(place: &str) -> bool {
    place.eq_ignore_ascii_case("cloud")
}

/// Connected, directly-linked, non-leased, non-held peers whose last health report shows room
/// (`health.pressure.ok == true`), sorted with `default_machine` first, then fewest live sessions,
/// then machine name for deterministic placement.
fn healthy_peer_rooms(
    peers: &[Value],
    default_machine: Option<&str>,
    registry: Option<&Value>,
) -> Vec<Room> {
    let default_canon = default_machine.map(crate::placement::canonical);
    let now_ms = crate::store::now_ms();
    let mut ranked: Vec<(bool, u64, String)> = peers
        .iter()
        .filter_map(|row| {
            let name = row.get("name").and_then(Value::as_str).filter(|s| !s.is_empty())?;
            if row.get("leased").and_then(Value::as_bool) == Some(true) {
                return None;
            }
            if crate::placement::link_down(row).is_some() {
                return None;
            }
            if row.get("state").and_then(Value::as_str).is_some_and(|s| s != "connected") {
                return None;
            }
            if crate::placement::registry_held(registry, name).is_some() {
                return None;
            }
            if crate::placement::reach::row_unreachable(row, now_ms).is_some() {
                return None;
            }
            if row.pointer("/health/pressure/ok").and_then(Value::as_bool) != Some(true) {
                return None;
            }
            let is_default =
                default_canon.as_deref() == Some(crate::placement::canonical(name).as_str());
            let live = row
                .get("liveSessions")
                .or_else(|| row.pointer("/health/liveSessions"))
                .and_then(Value::as_u64)
                .unwrap_or(u64::MAX);
            Some((!is_default, live, name.to_owned()))
        })
        .collect();
    ranked.sort_by(|a, b| a.0.cmp(&b.0).then(a.1.cmp(&b.1)).then(a.2.cmp(&b.2)));
    ranked.into_iter().map(|(_, _, place)| Room { place, headroom: Headroom::Room }).collect()
}

/// Merge caller-supplied `targets` with connected healthy daemon peers without overriding a
/// target's explicit headroom supplied by the caller.
fn merge_peer_rooms(
    caller_rooms: &[Room],
    peers: &[Value],
    default_machine: Option<&str>,
    registry: Option<&Value>,
) -> Vec<Room> {
    let mut merged = caller_rooms.to_vec();
    let mut seen: std::collections::HashSet<String> =
        merged.iter().map(|r| crate::placement::canonical(&r.place)).collect();
    for room in healthy_peer_rooms(peers, default_machine, registry) {
        if seen.insert(crate::placement::canonical(&room.place)) {
            merged.push(room);
        }
    }
    merged
}

struct RemotePick<'a> {
    place: &'a str,
    /// Configured `defaultMachine` (repo or daemon) that was unavailable, causing failover.
    failed_default: Option<&'a str>,
    /// Whether `place` was chosen from `.cmux/setup.json` `fallbackMachines`.
    from_fallback_list: bool,
    /// Whether `local_build_guard` (rather than the repo manifest) forced remote placement.
    forced_by_build_guard: bool,
}

/// Pick the preferred remote target from candidate `rooms`, honoring:
/// `defaultMachine` (repo manifest > daemon default) -> `fallbackMachines` in declared order ->
/// daemon `defaultMachine` (if distinct) -> remaining healthy devbox peers -> Cloud (when allowed).
fn select_remote_target<'a>(
    hint: Option<&'a RepoPlacementHint>,
    hub_default: Option<&'a str>,
    local_build_guard: &LocalBuildGuard,
    rooms: &'a [Room],
) -> Option<RemotePick<'a>> {
    let find_room = |target: &str| {
        let target_canon = crate::placement::canonical(target);
        rooms
            .iter()
            .find(|r| {
                r.headroom == Headroom::Room
                    && crate::placement::canonical(&r.place) == target_canon
            })
            .map(|r| r.place.as_str())
    };
    let first_devbox = || {
        rooms
            .iter()
            .find(|r| r.headroom == Headroom::Room && !is_cloud_place(&r.place))
            .map(|r| r.place.as_str())
    };
    let first_cloud = || {
        rooms
            .iter()
            .find(|r| r.headroom == Headroom::Room && is_cloud_place(&r.place))
            .map(|r| r.place.as_str())
    };

    let repo_default = hint.and_then(|h| h.default_machine.as_deref());
    let fallback_machines = hint.map(|h| h.fallback_machines.as_slice()).unwrap_or(&[]);
    let primary_default = repo_default.or(hub_default);

    let pick_devbox = || -> Option<(&'a str, Option<&'a str>, bool)> {
        if let Some(primary) = primary_default {
            if let Some(place) = find_room(primary) {
                return Some((place, None, false));
            }
            for fb in fallback_machines {
                if let Some(place) = find_room(fb) {
                    return Some((place, Some(primary), true));
                }
            }
            if repo_default.is_some()
                && let Some(hd) = hub_default
                && let Some(place) = find_room(hd)
            {
                return Some((place, Some(primary), false));
            }
            return first_devbox().map(|place| (place, Some(primary), false));
        }
        for fb in fallback_machines {
            if let Some(place) = find_room(fb) {
                return Some((place, None, true));
            }
        }
        first_devbox().map(|place| (place, None, false))
    };

    let prefer = hint.and_then(|h| h.prefer);
    let restricted = hint.is_some_and(|h| h.local_git_fetch_restricted);
    let repo_wants_remote = hint.is_some_and(RepoPlacementHint::prefers_remote);
    let has_machine_hints = repo_default.is_some() || !fallback_machines.is_empty();

    match prefer {
        Some(PlacementPreference::Cloud) => {
            if let Some(place) = first_cloud() {
                return Some(RemotePick {
                    place,
                    failed_default: None,
                    from_fallback_list: false,
                    forced_by_build_guard: false,
                });
            }
            if (restricted || has_machine_hints || local_build_guard.blocked)
                && let Some((place, failed_default, from_fallback_list)) = pick_devbox()
            {
                return Some(RemotePick {
                    place,
                    failed_default,
                    from_fallback_list,
                    forced_by_build_guard: !restricted
                        && !has_machine_hints
                        && local_build_guard.blocked,
                });
            }
            None
        }
        Some(PlacementPreference::Devbox) => {
            if let Some((place, failed_default, from_fallback_list)) = pick_devbox() {
                return Some(RemotePick {
                    place,
                    failed_default,
                    from_fallback_list,
                    forced_by_build_guard: false,
                });
            }
            if (restricted || local_build_guard.blocked)
                && let Some(place) = first_cloud()
            {
                return Some(RemotePick {
                    place,
                    failed_default: primary_default,
                    from_fallback_list: false,
                    forced_by_build_guard: !restricted && local_build_guard.blocked,
                });
            }
            None
        }
        Some(PlacementPreference::Remote) | None
            if repo_wants_remote || local_build_guard.blocked =>
        {
            let forced = !repo_wants_remote && local_build_guard.blocked;
            if let Some((place, failed_default, from_fallback_list)) = pick_devbox() {
                return Some(RemotePick {
                    place,
                    failed_default,
                    from_fallback_list,
                    forced_by_build_guard: forced,
                });
            }
            first_cloud().map(|place| RemotePick {
                place,
                failed_default: primary_default,
                from_fallback_list: false,
                forced_by_build_guard: forced,
            })
        }
        _ => None,
    }
}

fn repo_manifest_local_decision(hint: &RepoPlacementHint, targets: usize) -> Value {
    let mut reason = serde_json::Map::new();
    reason.insert("code".into(), json!("repo_manifest"));
    if let Some(prefer) = hint.prefer {
        reason.insert("prefer".into(), json!(prefer.as_str()));
    }
    if hint.local_git_fetch_restricted {
        reason.insert("localGitFetchRestricted".into(), json!(true));
    }
    json!({
        "placement": Placement::Here,
        "reason": Value::Object(reason),
        "why": "repo .cmux/setup.json prefers local",
        "targets": targets,
    })
}

fn remote_placement_decision(
    pick: &RemotePick<'_>,
    hint: Option<&RepoPlacementHint>,
    local_build_guard: &LocalBuildGuard,
    targets: usize,
) -> Value {
    let mut reason = serde_json::Map::new();
    if let Some(failed_default) = pick.failed_default {
        reason.insert("code".into(), json!("default_machine_offline_failover"));
        reason.insert("defaultMachine".into(), json!(failed_default));
        if pick.from_fallback_list {
            reason.insert("fromFallbackMachines".into(), json!(true));
        }
        if let Some(prefer) = hint.and_then(|h| h.prefer) {
            reason.insert("prefer".into(), json!(prefer.as_str()));
        }
        if hint.is_some_and(|h| h.local_git_fetch_restricted) {
            reason.insert("localGitFetchRestricted".into(), json!(true));
        }
        if local_build_guard.blocked {
            reason.insert("localBuildsBlocked".into(), json!(true));
            if let Some(source) = local_build_guard.source {
                reason.insert("source".into(), json!(source));
            }
            if let Some(detail) = local_build_guard.reason.as_deref() {
                reason.insert("detail".into(), json!(detail));
            }
        }
    } else if pick.forced_by_build_guard {
        reason.insert("code".into(), json!("local_builds_blocked"));
        if let Some(source) = local_build_guard.source {
            reason.insert("source".into(), json!(source));
        }
        if let Some(detail) = local_build_guard.reason.as_deref() {
            reason.insert("detail".into(), json!(detail));
        }
        if let Some(prefer) = hint.and_then(|h| h.prefer) {
            reason.insert("prefer".into(), json!(prefer.as_str()));
        }
    } else {
        reason.insert("code".into(), json!("repo_manifest"));
        if let Some(hint) = hint {
            if let Some(prefer) = hint.prefer {
                reason.insert("prefer".into(), json!(prefer.as_str()));
            }
            if hint.local_git_fetch_restricted {
                reason.insert("localGitFetchRestricted".into(), json!(true));
            }
            if let Some(dm) = hint.default_machine.as_deref() {
                reason.insert("defaultMachine".into(), json!(dm));
            }
        }
        if pick.from_fallback_list {
            reason.insert("fromFallbackMachines".into(), json!(true));
        }
        if local_build_guard.blocked {
            reason.insert("localBuildsBlocked".into(), json!(true));
        }
    }
    json!({
        "placement": Placement::There(pick.place.to_owned()),
        "reason": Value::Object(reason),
        "why": remote_placement_why(pick, hint, local_build_guard),
        "targets": targets,
    })
}

fn remote_placement_why(
    pick: &RemotePick<'_>,
    hint: Option<&RepoPlacementHint>,
    local_build_guard: &LocalBuildGuard,
) -> String {
    let place = pick.place;
    if let Some(failed) = pick.failed_default {
        if pick.from_fallback_list {
            return format!(
                "defaultMachine {failed} unavailable; failed over via .cmux/setup.json fallbackMachines to {place}"
            );
        }
        if local_build_guard.blocked {
            return format!(
                "defaultMachine {failed} unavailable and local builds are blocked; failed over to {place}"
            );
        }
        return format!("defaultMachine {failed} unavailable; failed over to {place}");
    }
    if pick.forced_by_build_guard {
        if let Some(detail) = local_build_guard.reason.as_deref() {
            return format!("local builds are blocked on this host ({detail}); steered to {place}");
        }
        return format!("local builds are blocked on this host; steered to {place}");
    }
    let Some(hint) = hint else {
        return format!("steered placement to {place}");
    };
    match hint.prefer {
        Some(PlacementPreference::Local) => "repo .cmux/setup.json prefers local".into(),
        Some(PlacementPreference::Devbox) if is_cloud_place(place) => format!(
            "repo .cmux/setup.json restricts local git fetch (prefers devbox; picked {place})"
        ),
        Some(PlacementPreference::Cloud) if !is_cloud_place(place) => format!(
            "repo .cmux/setup.json restricts local git fetch (prefers cloud; picked {place})"
        ),
        Some(prefer) if hint.local_git_fetch_restricted => format!(
            "repo .cmux/setup.json prefers {} and restricts local git fetch (picked {place})",
            prefer.as_str()
        ),
        Some(prefer) => {
            format!("repo .cmux/setup.json prefers {} (picked {place})", prefer.as_str())
        }
        None if hint.local_git_fetch_restricted => {
            format!("repo .cmux/setup.json restricts local git fetch (picked {place})")
        }
        None if hint.default_machine.is_some() => {
            format!("repo .cmux/setup.json prefers defaultMachine (picked {place})")
        }
        None if pick.from_fallback_list => {
            format!("repo .cmux/setup.json fallbackMachines picked {place}")
        }
        None => format!("repo .cmux/setup.json steered placement (picked {place})"),
    }
}

/// One `targets` entry as a place and its room: "room", "stale", `{"full": [phrases]}`, and
/// anything else unknown (never room). An entry without a `place` name is skipped.
fn chat_target(target: &Value) -> Option<Room> {
    let place = target.get("place").and_then(Value::as_str)?.to_owned();
    let headroom = match target.get("headroom") {
        Some(Value::String(s)) if s == "room" => Headroom::Room,
        Some(Value::String(s)) if s == "stale" => Headroom::Stale,
        Some(Value::Object(o)) if o.contains_key("full") => Headroom::Full(
            o.get("full")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                .unwrap_or_default(),
        ),
        _ => Headroom::Unknown,
    };
    Some(Room { place, headroom })
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "place_chat_tests.rs"]
mod place_chat_tests;

/// `dispatch --host auto`: the placement engine's pick for the brief and the harness `params`
/// names (`pick_for`), `None` for this machine,
/// or why no host has room.
pub(super) async fn auto_host(
    hub: &Hub,
    brief: &str,
    params: &Value,
) -> Result<Option<String>, String> {
    let v = pick_for(hub, brief, params).await;
    let why = v.get("why").and_then(Value::as_str).unwrap_or_default().to_owned();
    match v.get("pick").and_then(Value::as_str) {
        Some(_) if v.get("local").and_then(Value::as_bool) == Some(true) => Ok(None),
        Some(name) => Ok(Some(name.to_owned())),
        None => Err(why),
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "place_tests.rs"]
mod tests;

/// The last CPU reading of cmux's and its agents' processes: (monotonic ns, pid -> CPU ns).
type CpuReading = (u64, std::collections::HashMap<u32, u64>);
static LAST_CPU: std::sync::Mutex<Option<CpuReading>> = std::sync::Mutex::new(None);

/// A CPU reading older than this is too stale to average over: the share models the cores used
/// from the live count instead until the next reading.
const CPU_READING_MAX_AGE_NS: u64 = 10 * 60 * 1_000_000_000;

/// What cmux (this daemon) and its agents' process trees use now, for AutoCloud's local share.
/// RAM is their resident memory now; cores are their CPU time since the previous reading
/// (none on the first, or past `CPU_READING_MAX_AGE_NS`). One process scan per placement.
async fn share_usage(hub: &Hub, percent: u8) -> local_share::Usage {
    let (live, starting) =
        share_sessions(hub, crate::store::now_ms(), local_share::STARTING_WINDOW_MS);
    let mut roots = vec![std::process::id()];
    for s in &live {
        if let Some(Some(pid)) = s.agent_root_pid(std::time::Duration::from_millis(50)).await {
            roots.push(pid);
        }
    }
    let count = live.len() as u64;
    let read = tokio::task::spawn_blocking(move || {
        use cmux_tui_platform::process_resources::{Sampler, monotonic_now_ns};
        let sampler = Sampler::new();
        let now = monotonic_now_ns();
        let mut cpu = std::collections::HashMap::new();
        let mut ram = 0u64;
        for (i, root) in roots.iter().enumerate() {
            // This daemon alone: its tree may hold agents a live session already counts.
            let pids: Vec<u32> = if i == 0 {
                vec![*root]
            } else {
                sampler.tree(*root).nodes.iter().map(|n| n.pid).collect()
            };
            for pid in pids {
                if cpu.contains_key(&pid) {
                    continue;
                }
                if let Some(s) = sampler.sample(pid) {
                    ram = ram.saturating_add(s.memory_bytes);
                    cpu.insert(pid, s.cpu_ns);
                }
            }
        }
        let mut last = LAST_CPU.lock().unwrap_or_else(|e| e.into_inner());
        let cores = match last.as_ref() {
            Some((at, before)) if now > *at && now - *at <= CPU_READING_MAX_AGE_NS => {
                let spent: u64 = cpu
                    .iter()
                    // A process new since then (a build's compilers come and go) counts all of
                    // its time.
                    .map(|(pid, ns)| ns.saturating_sub(before.get(pid).copied().unwrap_or(0)))
                    .sum();
                Some(spent as f64 / (now - *at) as f64)
            }
            _ => None,
        };
        *last = Some((now, cpu));
        (cores, (ram > 0).then_some(ram as f64))
    })
    .await;
    let (used_cores, used_ram_bytes) = read.unwrap_or((None, None));
    local_share::Usage { percent, used_cores, used_ram_bytes, live: count, starting }
}

/// This host's sessions as the local share counts them: those whose agent runs, and how many
/// were made within `window_ms` of `now_ms` and run no agent yet (starts in flight, each one
/// lane against the share).
fn share_sessions(
    hub: &Hub,
    now_ms: u64,
    window_ms: u64,
) -> (Vec<std::sync::Arc<crate::hub::Session>>, u64) {
    use crate::store::SessionStatus;
    let (mut live, mut starting) = (Vec::new(), 0);
    for s in hub.session_handles() {
        match s.read_meta(|m| (m.status, m.created_at)) {
            (SessionStatus::Ready | SessionStatus::Running | SessionStatus::Waiting, _) => {
                live.push(s)
            }
            (SessionStatus::Idle, made) if now_ms.saturating_sub(made) <= window_ms => {
                starting += 1
            }
            _ => {}
        }
    }
    (live, starting)
}
