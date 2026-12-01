//! `acpmux peer status` (`_acpmux/peer_status`): this machine's health and
//! every peer's, each asked live (`_acpmux/host_health`), so an agent learns
//! that a peer is down or full from one call instead of a request that waits
//! out the peer timeout. Part of the request handler (`requests.rs`).
//!
//! A peer that is offline is reported from its link (`downSince`, `lastSeen`,
//! the last error). One that answers `_acpmux/host_health` with an error (a
//! build older than this command) is reachable with no numbers. A peer
//! connection is never asked on to its own peers, so two daemons that list
//! each other cannot ask back and forth.

use super::Origin;
use super::host_power;
use crate::hub::Hub;
use crate::rpc::RpcError;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::time::{Duration, Instant};

/// How long each peer may take to answer; they are asked at once. This is a status-response
/// bound only: a timeout becomes an unreachable row and never gates a session wake.
// timeout: status callers need a bounded fallback row for a dead peer.
const PEER_BUDGET: Duration = Duration::from_secs(5);

/// The first one-daemon health experiment: surface an over-large daemon RSS in host health.
/// `labs.previewFeatures` is off by default, so this does not change existing health replies.
const PREVIEW_FEATURES_SETTING: &str = "labs.previewFeatures";
const RSS_LIMIT_BYTES: u64 = 4_000_000_000;

/// The next step an unreachable or unknown peer's row names.
const NEXT: &str = "acpmux machine doctor";

/// The `host_pressure` keys a caller of `_acpmux/host_health` gets: the
/// verdict and this daemon's turns, without the formula, the sessions' names
/// (`top`) or `warning` (it names the host, which a Web or peer caller does
/// not get).
const PRESSURE_KEYS: [&str; 13] = [
    "ok",
    "over",
    "load1",
    "load_limit",
    "cores",
    "cores_kind",
    "pressure",
    "available_ram_fraction",
    "swap_mb_per_min",
    // CPU busy now and its ten-minute p50 (the meter's ring): lane-place's measured
    // lane cap reads `cpu_p50_pct` from the link (`measured_lane_cap`).
    "cpu_busy_pct",
    "cpu_p50_pct",
    "cpu_window_s",
    "local_turns",
];

/// This machine's own health (`_acpmux/host_health`). A Web or peer caller
/// gets no host name (`hub::host_label`): the caller names its peer.
pub(super) async fn host_health(hub: &Hub, origin: Origin) -> Value {
    host_health_with(hub, origin, crate::wireguard::link_state_dir().as_deref()).await
}

/// [`host_health`] with the cmux link state directory `link_dir` (none: no link here).
pub(crate) async fn host_health_with(
    hub: &Hub,
    origin: Origin,
    link_dir: Option<&std::path::Path>,
) -> Value {
    let mut v = json!({
        "version": crate::hub::VERSION,
        "build": crate::hub::build(),
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        // What kind of device this is (`cmux-device-kind`: `mac-mini`, `linux-server`), so every
        // view of a machine draws its own glyph; read once per process.
        "device": cmux_device_kind::shown_kind().as_str(),
        // The SF Symbol that kind draws, so a native view names it without a table of its own.
        "deviceSymbol": cmux_device_kind::shown_kind().symbol(),
        "cpus": std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1),
        "liveSessions": hub.live_session_count(),
        "uptimeSecs": crate::store::now_ms().saturating_sub(hub.started_at) / 1000,
    });
    // The disk acpmux's home is on, or will be: a home not made yet reads its
    // nearest folder that is.
    let home = crate::config::home();
    if let Some((free, total)) = home.ancestors().find_map(disk) {
        v.set("disk", json!({"freeBytes": free, "totalBytes": total}));
    }
    if let Some(load) = load() {
        v.set("load", json!(load));
    }
    let pressure = hub.host_pressure_status().await;
    // How old the meter's sample is: a reader subtracts it from its own clock
    // (`shadow_admission.rs`), so no two hosts' clocks are compared.
    if let Some(age) = pressure_age_ms() {
        v.set("pressureAgeMs", json!(age));
    }
    let fraction = pressure.get("available_ram_fraction").and_then(Value::as_f64);
    if let Some(total) = ram_total() {
        let mut ram = json!({"totalBytes": total});
        if let Some(f) = fraction {
            ram.set("freeBytes", json!((total as f64 * f.clamp(0.0, 1.0)) as u64));
        }
        v.set("ram", ram);
    }
    if let Some((used, total)) = swap() {
        v.set("swap", json!({"usedBytes": used, "totalBytes": total}));
    }
    // Power and network for Auto chat placement (`host_power.rs`): a closed lid, a low battery
    // or a network that is down change where a chat runs. A debug override can stand in for each.
    let assume = host_power::assumed(crate::store::now_ms());
    if let Some(power) = host_power::power_json(host_power::power().await, assume.as_ref()) {
        v.set("power", power);
    }
    v.set("network", host_power::network_json(host_power::network_up(), assume.as_ref()));
    v.set(
        "pressure",
        PRESSURE_KEYS.iter().filter_map(|k| Some((*k, pressure.get(*k)?.clone()))).collect(),
    );
    // Whether this machine's owner enrolled it in AutoCloud, whose work it takes, and whether it
    // takes any now (owner away, inside its hours): the placer's enrolled tier (`place_mode`).
    // What `_acpmux/autocloud_enroll` saved wins over the settings key (`Enrollment::resolve`).
    let saved = hub.config.read().await.auto_cloud_enroll.clone();
    v.set("autoCloud", json!(crate::autocloud_enroll::report_now(saved.as_ref())));
    // What the machine health loop found wrong and could not fix
    // (`machine_health.rs`); none on a machine without the loop. The RSS
    // experiment is deliberately opt-in and reuses the same bounded problem
    // list, so peer and app callers see one consistent health payload.
    let machine_problems = super::machine_health::problems().await;
    match (machine_problems, daemon_rss_problem()) {
        (Some(mut problems), Some(rss)) => {
            if let Some(list) = problems.as_array_mut() {
                // Keep the experiment visible even when the existing list is at its cap.
                list.insert(0, rss);
            }
            v.set("problems", super::machine_health::sanitize(&problems));
        }
        (Some(problems), None) => {
            v.set("problems", problems);
        }
        (None, Some(rss)) => {
            v.set("problems", json!([rss]));
        }
        (None, None) => {}
    }
    // The harnesses whose sign-in is broken here (`placement::sign_in`): placement skips this
    // machine for a new lane of one of them. A Claude session started here from another machine
    // would also fail at create with no sign-in (`claude_cloud_auth::remote_sign_in_missing`):
    // `signIn.claude.remote: false`, said only when so; the automatic pick leaves the host out of
    // a Claude start (`placement::claude_signin_refusal`).
    // Both readings share `signIn`: the census's `state` entries and the `claude.remote` flag above.
    let mut sign_in = hub.sign_in_census();
    if crate::claude_cloud_auth::remote_sign_in_missing_here()
        && let Some(o) = sign_in.as_object_mut()
    {
        let claude = o.entry("claude").or_insert_with(|| json!({}));
        if let Some(c) = claude.as_object_mut() {
            c.insert("remote".to_owned(), json!(false));
        }
    }
    if sign_in.as_object().is_some_and(|o| !o.is_empty()) {
        v.set("signIn", sign_in);
    }
    if !origin.web_class() {
        v.set("host", json!(crate::hub::host_label()));
    }
    if let Some(link) =
        link_identity(origin, link_dir.and_then(crate::peer::overlay::own_install_in))
    {
        v.set("link", link);
    }
    // The public node identity is safe to show in status and is what the
    // platform join/registry APIs use to address this machine. The private
    // key stays in the transport-owned helper and is never serialized.
    if let Ok(key) = crate::cli::mesh_node_key::load_or_create() {
        let mut node = json!({"wgPublicKey": key.public_key_b64()});
        // While the WireGuard transport runs: its UDP port and service address, which a peer
        // daemon that runs it too learns a route from (`peer_wg_learn.rs`).
        if let Some(transport) = &hub.wireguard {
            node.set("wireguard", transport.advert());
        }
        v.set("node", node);
    }
    v
}

/// The opt-in RSS problem for the one-daemon experiment.
fn daemon_rss_problem() -> Option<Value> {
    let enabled = match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => {
            crate::user_settings::value(&doc, PREVIEW_FEATURES_SETTING).and_then(|v| v.as_bool())
                == Some(true)
        }
        crate::user_settings::Settings::Missing | crate::user_settings::Settings::Unreadable(_) => {
            false
        }
    };
    daemon_rss_problem_for(enabled, crate::gauges::memory()["rssBytes"].as_u64())
}

fn daemon_rss_problem_for(enabled: bool, rss: Option<u64>) -> Option<Value> {
    let rss = rss.filter(|rss| *rss > RSS_LIMIT_BYTES)?;
    enabled.then(|| {
        json!({
            "check": "acpmux-rss",
            "detail": format!("acpmux RSS is {rss} bytes (over 4 GB)"),
            "severity": "warning"
        })
    })
}

/// `_acpmux/wireguard_admit` (`peer_wg_learn.rs`): a peer daemon that learned a WireGuard
/// route to this machine asks it to admit its key (`{"publicKey", "address"}`, its
/// `node.wireguard`), as an inbound-only mesh peer. Only a proven peer daemon or the local
/// socket may ask; the mesh still carries bytes only to the token-checked listener.
pub(super) async fn wireguard_admit(
    hub: &Hub,
    origin: Origin,
    params: &Value,
) -> Result<Value, RpcError> {
    if !matches!(origin, Origin::Peer | Origin::Local) {
        return Err(RpcError::invalid_params("only a peer daemon admits a WireGuard key")
            .with_data(json!({"reason": "wireguard.admit_refused"})));
    }
    let Some(transport) = &hub.wireguard else {
        return Err(RpcError::invalid_params("the WireGuard transport is off on this machine")
            .with_data(json!({"reason": "wireguard.off"})));
    };
    let key = params
        .get("publicKey")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("publicKey must be a base64 key"))?;
    let address =
        params.get("address").and_then(Value::as_str).and_then(|a| a.parse().ok()).ok_or_else(
            || RpcError::invalid_params("address must be a service address (ip:port)"),
        )?;
    transport
        .admit(key, address)
        .await
        .map(|added| json!({"admitted": added}))
        .map_err(|e| RpcError::invalid_params(format!("{e:#}")))
}

/// `link` of `host_health`: the install this machine's cmux link runs as, so a daemon that
/// reaches it over ssh and is paired with that install adds the link as a backup path
/// (`peer_overlay.rs`). For every origin but the Web: a peer daemon (`Origin::Peer`, which is
/// web-class for rights) is the one that asks, and a Web client gets no machine identity.
pub(crate) fn link_identity(origin: Origin, install: Option<String>) -> Option<Value> {
    if origin == Origin::Web {
        return None;
    }
    install.map(|install| json!({"install": install}))
}

/// How long ago this host's meter took its last sample, in ms.
pub(crate) fn pressure_age_ms() -> Option<u64> {
    let (age, _) = crate::host_pressure::Meter::shared().last_with_age(Instant::now())?;
    Some(u64::try_from(age.as_millis()).unwrap_or(u64::MAX))
}

/// `_acpmux/peer_status`: `{"hosts": [ROW...]}`, this machine first (`self`),
/// then the peers by name; `name` keeps that peer's row only.
pub(super) async fn peer_status(
    hub: &Hub,
    origin: Origin,
    params: &Value,
) -> Result<Value, RpcError> {
    let only = params.get("name").and_then(Value::as_str);
    let listed = hub.peers();
    if let Some(name) = only
        && !listed.iter().any(|p| p["name"] == name)
    {
        return Err(RpcError::invalid_params(format!(
            "no peer named {name:?}: `acpmux machine ls` lists the peers"
        )));
    }
    let mut hosts = Vec::new();
    if only.is_none() {
        let mut me = host_health(hub, origin).await;
        me.set("name", me.get("host").cloned().unwrap_or_else(|| json!("this machine")));
        me.set("self", json!(true));
        me.set("reachable", json!(true));
        hosts.push(me);
    }
    // A peer's connection gets this machine's row only (module docs).
    if origin == Origin::Peer {
        return Ok(json!({"hosts": hosts}));
    }
    let wanted: Vec<Value> =
        listed.into_iter().filter(|p| only.is_none_or(|n| p["name"] == n)).collect();
    let rows = futures::future::join_all(wanted.iter().map(|p| peer_row(hub, p))).await;
    hosts.extend(rows);
    Ok(json!({"hosts": hosts}))
}

async fn peer_row(hub: &Hub, listed: &Value) -> Value {
    let name = listed["name"].as_str().unwrap_or_default().to_owned();
    let mut row = json!({"name": name, "self": false, "reachable": false});
    for key in [
        "state",
        "via",
        "lastSeen",
        "downSince",
        "remoteBuild",
        "outdated",
        "sessions",
        "group",
        "liveSessions",
    ] {
        if let Some(v) = listed.get(key).filter(|v| !v.is_null()) {
            row.set(key, v.clone());
        }
    }
    let peer = hub.connected_peers().into_iter().find(|p| p.name == name);
    let Some(peer) = peer else {
        // Listed as connected through the hub: it is up, only this machine has no link of its own to ask.
        if listed["state"] == "connected" && listed["via"] == "hub" {
            row.set("via", json!("hub"));
            return row;
        }
        // Its link closed because nothing used it (`peer_demand.rs`): no outage, no failed
        // attempt. It reads idle, not unreachable, and reconnects on use.
        if listed["state"] == "idle" {
            row.set("idle", json!(true));
            row.set("error", json!(format!(
                "idle: no link open because nothing used it; it reconnects on use (`{NEXT} {name}` checks it now)"
            )));
            return row;
        }
        let why = listed["error"].as_str().unwrap_or("not connected");
        row.set("error", json!(format!("{why}; `{NEXT} {name}` checks it step by step")));
        return row;
    };
    let started = Instant::now();
    match tokio::time::timeout(PEER_BUDGET, peer.request("_acpmux/host_health", json!({}))).await {
        Ok(Ok(health)) => {
            row.set("reachable", json!(true));
            row.set("latencyMs", json!(started.elapsed().as_millis() as u64));
            if let Some(fields) = health.as_object() {
                for (k, v) in fields {
                    row.set(k.as_str(), v.clone());
                }
            }
            row.set("name", json!(name));
            row.set("self", json!(false));
            // A peer's words reach a terminal and the app: cleaned and capped like this machine's own.
            if let Some(problems) = health.get("problems") {
                row.set("problems", super::machine_health::sanitize(problems));
            }
            row.set(
                "outdated",
                json!(
                    health
                        .get("build")
                        .and_then(Value::as_str)
                        .is_none_or(|b| crate::build_info::lags(b, crate::hub::build()))
                ),
            );
        }
        // It answered, so it is up: an older build without this method.
        Ok(Err(e)) => {
            row.set("reachable", json!(true));
            row.set("latencyMs", json!(started.elapsed().as_millis() as u64));
            row.set("healthUnsupported", json!(true));
            row.set("error", json!(format!(
                "{}; peer target is unknown: run `acpmux machine update {name}` only with a matching build, or rebuild acpmux on {name} for its OS and architecture (see docs/remote-agents-and-cloud.md)",
                e.message
            )));
        }
        Err(_) => {
            row.set(
                "error",
                json!(format!(
                    "no answer in {} s; `{NEXT} {name}` checks it step by step",
                    PEER_BUDGET.as_secs()
                )),
            );
        }
    }
    row
}

/// Free and total bytes of the disk that holds `path`.
#[cfg(unix)]
pub(crate) fn disk(path: &std::path::Path) -> Option<(u64, u64)> {
    use std::os::unix::ffi::OsStrExt;
    let c = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: a NUL-terminated path and a writable statvfs.
    if unsafe { libc::statvfs(c.as_ptr(), &mut s) } != 0 {
        return None;
    }
    let unit = s.f_frsize as u64;
    Some((s.f_bavail as u64 * unit, s.f_blocks as u64 * unit))
}

#[cfg(not(unix))]
pub(crate) fn disk(_: &std::path::Path) -> Option<(u64, u64)> {
    None
}

/// Installed RAM in bytes: macOS `hw.memsize`, Linux `/proc/meminfo` `MemTotal`.
#[cfg(target_os = "macos")]
pub(crate) fn ram_total() -> Option<u64> {
    let mut bytes = 0u64;
    let mut len = std::mem::size_of::<u64>();
    // SAFETY: a NUL-terminated name and a writable u64 with its length.
    let rc = unsafe {
        libc::sysctlbyname(
            c"hw.memsize".as_ptr(),
            (&mut bytes as *mut u64).cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    (rc == 0 && bytes > 0).then_some(bytes)
}

#[cfg(target_os = "linux")]
pub(crate) fn ram_total() -> Option<u64> {
    let text = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kb: u64 = text
        .lines()
        .find_map(|l| l.strip_prefix("MemTotal:"))?
        .split_whitespace()
        .next()?
        .parse()
        .ok()?;
    (kb > 0).then_some(kb.saturating_mul(1024))
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub(crate) fn ram_total() -> Option<u64> {
    None
}

/// Swap used and total bytes: macOS `vm.swapusage`, Linux `/proc/meminfo`
/// (`SwapTotal` less `SwapFree`). A host can read fine on pressure while its
/// swap is nearly full; placement weighs both (`placement.rs`).
#[cfg(target_os = "macos")]
pub(crate) fn swap() -> Option<(u64, u64)> {
    /// `struct xsw_usage` (`sys/sysctl.h`).
    #[repr(C)]
    struct XswUsage {
        total: u64,
        avail: u64,
        used: u64,
        pagesize: u32,
        encrypted: u32,
    }
    let mut u = XswUsage { total: 0, avail: 0, used: 0, pagesize: 0, encrypted: 0 };
    let mut len = std::mem::size_of::<XswUsage>();
    // SAFETY: a NUL-terminated name and a writable xsw_usage with its length.
    let rc = unsafe {
        libc::sysctlbyname(
            c"vm.swapusage".as_ptr(),
            (&mut u as *mut XswUsage).cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    (rc == 0).then_some((u.used, u.total))
}

#[cfg(target_os = "linux")]
pub(crate) fn swap() -> Option<(u64, u64)> {
    let text = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kb = |key: &str| -> Option<u64> {
        text.lines().find_map(|l| l.strip_prefix(key))?.split_whitespace().next()?.parse().ok()
    };
    let (total, free) = (kb("SwapTotal:")?, kb("SwapFree:")?);
    Some((total.saturating_sub(free).saturating_mul(1024), total.saturating_mul(1024)))
}

/// The 1, 5 and 15 minute load averages.
#[cfg(unix)]
pub(crate) fn load() -> Option<[f64; 3]> {
    let mut l = [0f64; 3];
    // SAFETY: a writable array of the three entries asked for.
    (unsafe { libc::getloadavg(l.as_mut_ptr(), 3) } == 3).then_some(l)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub(crate) fn swap() -> Option<(u64, u64)> {
    None
}

#[cfg(test)]
mod tests {
    use super::{RSS_LIMIT_BYTES, daemon_rss_problem_for};
    use serde_json::json;

    #[test]
    fn rss_problem_is_default_off_and_only_reports_over_four_gb() {
        assert_eq!(daemon_rss_problem_for(false, Some(RSS_LIMIT_BYTES + 1)), None);
        assert_eq!(daemon_rss_problem_for(true, None), None);
        assert_eq!(daemon_rss_problem_for(true, Some(RSS_LIMIT_BYTES)), None);
        assert_eq!(
            daemon_rss_problem_for(true, Some(RSS_LIMIT_BYTES + 1)),
            Some(json!({
                "check": "acpmux-rss",
                "detail": format!("acpmux RSS is {} bytes (over 4 GB)", RSS_LIMIT_BYTES + 1),
                "severity": "warning"
            }))
        );
    }
}

#[cfg(not(unix))]
pub(crate) fn load() -> Option<[f64; 3]> {
    None
}
