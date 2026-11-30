//! `cmux-vmd fleet`: read many hosts' counted capacity and answer placement or fill ([`crate::place`]).
//!
//! ```text
//! cmux-vmd fleet fill  [--host NAME=ORIGIN]... [--token-file PATH] [--capacity-file PATH]... [--registry PATH] [--class VxG]... [--min-spare N] [--max-age-s N]
//! cmux-vmd fleet place VxG [same flags] [--ledger PATH] [--steer-pct N]
//! cmux-vmd fleet started|failed HOST --ledger PATH [--start-id ID]
//! cmux-vmd fleet refused HOST --ledger PATH [--start-id ID] [--reason TEXT]
//! cmux-vmd fleet scale VxG --state PATH [same flags as place] [--want N] [--apply] [--min-hosts N] [--max-hosts N] [--idle-grace-s N] [--up-cooldown-s N]
//! ```
//!
//! `scale` grows or shrinks the host fleet with load ([`crate::scale`]): it prints one
//! `vmd-scale-decision/v1` record (`up`, `down` or `hold`, and why) and keeps its clocks in `--state`.
//! Dry run unless `--apply`, which acts only through the registry's `vmd_scale` block.
//!
//! `--ledger PATH` (a `vmd-ledger/v1` file, made on first use, locked for each run) keeps the starts this
//! fleet placed until they are reported, and the start limits hosts taught by refusing
//! ([`crate::ledger::Ledger`]). With it, `place` counts starts a record does not show yet, records its own start
//! and prints its `start_id`; the caller reports how that start ended with `started`, `refused` (capacity:
//! a 429, a 409 placement memory, a full host; the host's start limit is learned) or `failed` (anything
//! else). `--ledger` also turns on steering at [`place::DEFAULT_STEER_PCT`]% unless `--steer-pct` says
//! otherwise (`--steer-pct 0` turns it off): a host past that share of any limit after the start is the last
//! choice. Without `--ledger`, placement is as it was.
//!
//! `--host` reads `ORIGIN/v1/placement` with the bearer token in `--token-file` (one token for every host,
//! or `NAME=ORIGIN@PATH` for a host with its own). `--capacity-file` reads saved `vmd-capacity/v1` records
//! (one object or an array), so a caller that already holds them (a fleet reconciler over ssh) needs no
//! token. A host that does not answer, or whose record is older than `--max-age-s` (default 120), counts
//! as not accepting and says why on stderr; one dead host never stops the read.
//!
//! `--registry PATH` (a fleet registry file, or a directory of one JSON file per machine) names the hosts
//! and caps each one with its `vmd` block: `{enabled, class, vm_gib, mem_gib, ci_mem_max_gib,
//! reserve_gib, vm_ram_gib, max_vms}`. The host's budget is the smaller of the daemon's own
//! `max_mem_mib` and `vm_ram_gib` (the RAM left after the host's CI slice and reserve), committed memory
//! stays the daemon's live count, `enabled: false` holds the host, and a host with a live record but no
//! registry entry is held too: the registry is the list of hosts we own.
//!
//! `fill` prints one `vmd-fill/v1` record per class as a JSON array. `place` prints one `vmd-place/v1`
//! decision: `{"schema","class","decision":"place","host"}` or `{"decision":"overflow","reason","tiers"}`.
//! Exit status 0 either way: overflow is an answer, not an error.

use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail};
use serde_json::json;

use crate::place::{self, CAPACITY_SCHEMA, Class, HostCapacity, Policy};

#[derive(Debug, Default)]
struct Args {
    verb: String,
    place_class: Option<Class>,
    hosts: Vec<(String, String, Option<PathBuf>)>,
    token_file: Option<PathBuf>,
    capacity_files: Vec<PathBuf>,
    registry: Option<PathBuf>,
    classes: Vec<Class>,
    min_spare: u64,
    max_age_s: u64,
    ledger: Option<PathBuf>,
    steer_pct: Option<u8>,
    report_host: Option<String>,
    start_id: Option<String>,
    reason: Option<String>,
    scale_state: Option<PathBuf>,
    want: u64,
    apply: bool,
    scale: crate::scale::ScalePolicy,
}

const USAGE: &str = "usage: cmux-vmd fleet fill|place VxG [--host NAME=ORIGIN[@TOKEN_FILE]]... [--token-file PATH] [--capacity-file PATH]... [--registry PATH] [--class VxG]... [--min-spare N] [--max-age-s N] [--ledger PATH] [--steer-pct N]\n       cmux-vmd fleet scale VxG --state PATH [same flags] [--want N] [--apply] [--min-hosts N] [--max-hosts N] [--idle-grace-s N] [--up-cooldown-s N]\n       cmux-vmd fleet started|failed|refused HOST --ledger PATH [--start-id ID] [--reason TEXT]";

fn parse(args: impl IntoIterator<Item = String>) -> Result<Args> {
    let mut a = Args { min_spare: 1, max_age_s: 120, ..Args::default() };
    let mut it = args.into_iter();
    a.verb = it.next().context(USAGE)?;
    match a.verb.as_str() {
        "fill" => {}
        "place" | "scale" => {
            let c = it.next().context(USAGE)?;
            a.place_class =
                Some(Class::parse(&c).with_context(|| format!("class {c}: want VxG, like 2x4"))?);
        }
        "started" | "failed" | "refused" => a.report_host = Some(it.next().context(USAGE)?),
        "-h" | "--help" => bail!("{USAGE}"),
        other => bail!("unknown fleet verb {other}\n{USAGE}"),
    }
    while let Some(flag) = it.next() {
        if flag == "--apply" {
            a.apply = true;
            continue;
        }
        let value = it.next().with_context(|| format!("{flag} needs a value"))?;
        match flag.as_str() {
            "--host" => {
                let (name, rest) = value
                    .split_once('=')
                    .with_context(|| format!("--host {value}: want NAME=ORIGIN"))?;
                let (origin, token) = match rest.rsplit_once('@') {
                    Some((o, t))
                        if !t.contains('/') || t.starts_with('/') || t.starts_with('.') =>
                    {
                        (o.to_owned(), Some(PathBuf::from(t)))
                    }
                    _ => (rest.to_owned(), None),
                };
                a.hosts.push((name.to_owned(), origin.trim_end_matches('/').to_owned(), token));
            }
            "--token-file" => a.token_file = Some(value.into()),
            "--capacity-file" => a.capacity_files.push(value.into()),
            "--registry" => a.registry = Some(value.into()),
            "--class" => a
                .classes
                .push(Class::parse(&value).with_context(|| format!("class {value}: want VxG"))?),
            "--min-spare" => a.min_spare = value.parse()?,
            "--max-age-s" => a.max_age_s = value.parse()?,
            "--ledger" => a.ledger = Some(value.into()),
            "--steer-pct" => a.steer_pct = Some(value.parse()?),
            "--start-id" => a.start_id = Some(value),
            "--reason" => a.reason = Some(value),
            "--state" => a.scale_state = Some(value.into()),
            "--want" => a.want = value.parse()?,
            "--min-hosts" => a.scale.min_hosts = value.parse()?,
            "--max-hosts" => a.scale.max_hosts = value.parse()?,
            "--idle-grace-s" => a.scale.idle_grace_ms = value.parse::<u64>()? * 1000,
            "--up-cooldown-s" => a.scale.up_cooldown_ms = value.parse::<u64>()? * 1000,
            other => bail!("unknown flag {other}\n{USAGE}"),
        }
    }
    if a.report_host.is_some() {
        if a.ledger.is_none() {
            bail!("{} needs --ledger\n{USAGE}", a.verb);
        }
        return Ok(a);
    }
    if a.verb == "scale" && a.scale_state.is_none() {
        bail!("scale needs --state PATH (its clocks between runs)\n{USAGE}");
    }
    if a.hosts.is_empty() && a.capacity_files.is_empty() {
        bail!("name at least one --host or --capacity-file\n{USAGE}");
    }
    if a.classes.is_empty() {
        a.classes = Class::defaults();
    }
    Ok(a)
}

pub(crate) fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// One `vmd-capacity/v1` object or an array of them.
pub fn parse_capacities(text: &str) -> Result<Vec<HostCapacity>> {
    let v: serde_json::Value = serde_json::from_str(text)?;
    let list = match v {
        serde_json::Value::Array(a) => a,
        one => vec![one],
    };
    list.into_iter()
        .map(|v| {
            let h: HostCapacity = serde_json::from_value(v)?;
            if h.schema != CAPACITY_SCHEMA {
                bail!("{}: schema {}, want {CAPACITY_SCHEMA}", h.host, h.schema);
            }
            Ok(h)
        })
        .collect()
}

/// A registry machine's `vmd` block (fleet registry, one file per machine).
#[derive(Debug, Clone, PartialEq, serde::Deserialize)]
pub struct RegistryVmd {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub class: Option<String>,
    pub vm_ram_gib: Option<f64>,
    #[serde(default)]
    pub max_vms: Option<u64>,
    #[serde(default)]
    pub vm_gib: Option<f64>,
}

/// Registry machines that carry a `vmd` block, by name: the file's `name` field, else its file stem.
pub fn read_registry(path: &std::path::Path) -> Result<Vec<(String, RegistryVmd)>> {
    let mut files: Vec<PathBuf> = if path.is_dir() {
        std::fs::read_dir(path)
            .with_context(|| format!("read {}", path.display()))?
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.extension().is_some_and(|x| x == "json"))
            .filter(|p| !p.file_name().is_some_and(|n| n.to_string_lossy().starts_with('_')))
            .collect()
    } else {
        vec![path.to_owned()]
    };
    files.sort();
    let mut out = Vec::new();
    for f in files {
        let text = std::fs::read_to_string(&f).with_context(|| format!("read {}", f.display()))?;
        let v: serde_json::Value =
            serde_json::from_str(&text).with_context(|| f.display().to_string())?;
        let stem = f.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
        out.extend(registry_entries(&v, &stem)?);
    }
    Ok(out)
}

fn registry_entries(v: &serde_json::Value, stem: &str) -> Result<Vec<(String, RegistryVmd)>> {
    let one = |m: &serde_json::Value, fallback: &str| -> Result<Option<(String, RegistryVmd)>> {
        let Some(block) = m.get("vmd") else { return Ok(None) };
        let name = m.get("name").and_then(|n| n.as_str()).unwrap_or(fallback).to_owned();
        let vmd: RegistryVmd =
            serde_json::from_value(block.clone()).with_context(|| format!("{name}: vmd block"))?;
        Ok(Some((name, vmd)))
    };
    let mut out = Vec::new();
    match v {
        serde_json::Value::Array(list) => {
            for m in list {
                out.extend(one(m, "")?.filter(|(n, _)| !n.is_empty()));
            }
        }
        serde_json::Value::Object(o) if o.contains_key("vmd") => out.extend(one(v, stem)?),
        serde_json::Value::Object(o) => {
            for (k, m) in o {
                out.extend(one(m, k)?);
            }
        }
        _ => {}
    }
    Ok(out)
}

/// Caps live records with the registry ([`read_registry`]); registry hosts with no live record join as
/// unread, and live hosts the registry does not name are held.
pub fn apply_registry(hosts: &mut Vec<HostCapacity>, registry: &[(String, RegistryVmd)]) {
    for h in hosts.iter_mut() {
        let Some((_, vmd)) = registry.iter().find(|(n, _)| *n == h.host) else {
            if h.accepting {
                eprintln!("cmux-vmd fleet: {}: not in the registry: not placing on it", h.host);
            }
            h.accepting = false;
            continue;
        };
        if !vmd.enabled {
            h.accepting = false;
        }
        let mut cap = vmd.vm_ram_gib.map(|g| (g * 1024.0) as u64);
        if let (Some(n), Some(g)) = (vmd.max_vms, vmd.vm_gib) {
            let by_count = n * (g * 1024.0) as u64;
            cap = Some(cap.map_or(by_count, |c| c.min(by_count)));
        }
        if let Some(cap) = cap.filter(|c| *c < h.max_mem_mib) {
            h.max_mem_mib = cap;
            h.reserve_mib = h.mem_total_mib.saturating_sub(cap);
        }
    }
    for (name, _) in registry {
        if !hosts.iter().any(|h| h.host == *name) {
            hosts.push(unread(name));
        }
    }
}

/// A host that could not be read, kept in the set as not accepting so the fill record still lists it.
fn unread(name: &str) -> HostCapacity {
    HostCapacity {
        schema: CAPACITY_SCHEMA.to_owned(),
        host: name.to_owned(),
        at_unix_ms: 0,
        accepting: false,
        mem_total_mib: 0,
        reserve_mib: 0,
        max_mem_mib: 0,
        committed_mib: 0,
        vcpus_total: 0,
        vcpus_committed: 0,
        machines_running: 0,
        machines_paused: 0,
        net_slots_free: 0,
        starts_in_flight: 0,
        start_limit: None,
    }
}

/// Stale records stop accepting: placement never trusts an old free-memory number.
pub fn age_out(hosts: &mut [HostCapacity], now_ms: u64, max_age_s: u64) {
    for h in hosts.iter_mut().filter(|h| h.accepting) {
        if now_ms.saturating_sub(h.at_unix_ms) > max_age_s * 1000 {
            eprintln!(
                "cmux-vmd fleet: {}: record is {} s old, past {max_age_s} s: not placing on it",
                h.host,
                now_ms.saturating_sub(h.at_unix_ms) / 1000
            );
            h.accepting = false;
        }
    }
}

async fn read_host(
    client: &reqwest::Client,
    name: &str,
    origin: &str,
    token: &str,
) -> Result<HostCapacity> {
    let r = client
        .get(format!("{origin}/v1/placement"))
        .bearer_auth(token)
        .send()
        .await
        .with_context(|| format!("GET {origin}/v1/placement"))?;
    let status = r.status();
    if !status.is_success() {
        bail!("GET {origin}/v1/placement: HTTP {status}");
    }
    let mut h: HostCapacity = r.json().await.context("vmd-capacity/v1 body")?;
    // The fleet's name wins over the host's own hostname, so the fill record matches the registry.
    h.host = name.to_owned();
    Ok(h)
}

/// `--steer-pct`, else the default line when a ledger is in use; 0 is off.
fn steer_pct(a: &Args) -> Option<u8> {
    match a.steer_pct {
        Some(0) => None,
        Some(p) => Some(p.min(100)),
        None => a.ledger.as_ref().map(|_| place::DEFAULT_STEER_PCT),
    }
}

fn read_token(p: &PathBuf) -> Result<String> {
    Ok(std::fs::read_to_string(p)
        .with_context(|| format!("read {}", p.display()))?
        .trim()
        .to_owned())
}

/// The ledger file, locked for the whole run so parallel `place` calls see each other's starts.
struct LedgerFile {
    file: std::fs::File,
    ledger: crate::ledger::Ledger,
}

impl LedgerFile {
    fn open(path: &std::path::Path, now: u64) -> Result<Self> {
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(path)
            .with_context(|| format!("open {}", path.display()))?;
        file.lock().with_context(|| format!("lock {}", path.display()))?;
        let text = std::io::read_to_string(&file)?;
        let mut ledger: crate::ledger::Ledger = if text.trim().is_empty() {
            crate::ledger::Ledger::default()
        } else {
            serde_json::from_str(&text).with_context(|| path.display().to_string())?
        };
        if ledger.schema != crate::ledger::LEDGER_SCHEMA {
            bail!(
                "{}: schema {}, want {}",
                path.display(),
                ledger.schema,
                crate::ledger::LEDGER_SCHEMA
            );
        }
        ledger.expire(now);
        Ok(Self { file, ledger })
    }

    fn save(&mut self) -> Result<()> {
        use std::io::{Seek as _, Write as _};
        let text = serde_json::to_string_pretty(&self.ledger)?;
        self.file.set_len(0)?;
        self.file.rewind()?;
        self.file.write_all(text.as_bytes())?;
        self.file.sync_data()?;
        Ok(())
    }
}

/// `started`, `failed`, `refused`: how a placed start ended.
fn report(a: &Args, ledger: &mut crate::ledger::Ledger, now: u64) -> serde_json::Value {
    let host = a.report_host.as_deref().unwrap_or_default();
    let id = a.start_id.as_deref();
    let mut out = json!({"schema": crate::ledger::LEDGER_SCHEMA, "host": host, "verb": a.verb});
    match a.verb.as_str() {
        "started" => ledger.started(host, id),
        "failed" => ledger.failed(host, id),
        _ => {
            let reason = a.reason.as_deref().unwrap_or("refused");
            let limit = ledger.refused(host, id, reason, now);
            crate::set_field(&mut out, "start_limit", json!(limit));
        }
    }
    out
}

pub async fn run(args: impl IntoIterator<Item = String>) -> Result<()> {
    let a = parse(args)?;
    let now = now_ms();
    let mut ledger = a.ledger.as_deref().map(|p| LedgerFile::open(p, now)).transpose()?;
    if let Some(l) = ledger.as_mut().filter(|_| a.report_host.is_some()) {
        let out = report(&a, &mut l.ledger, now);
        l.save()?;
        println!("{}", serde_json::to_string_pretty(&out)?);
        return Ok(());
    }
    let mut hosts: Vec<HostCapacity> = Vec::new();
    for f in &a.capacity_files {
        let text = std::fs::read_to_string(f).with_context(|| format!("read {}", f.display()))?;
        hosts.extend(parse_capacities(&text).with_context(|| f.display().to_string())?);
    }
    if !a.hosts.is_empty() {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = cmux_egress::client_builder("cmux_vmd::fleet")
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(10))
            .build()
            .context("http client")?;
        let shared = a.token_file.as_ref().map(read_token).transpose()?;
        let reads = a.hosts.iter().map(|(name, origin, tf)| {
            let client = &client;
            let shared = shared.clone();
            async move {
                cmux_egress::allow_named(origin);
                let token = match tf {
                    Some(p) => read_token(p),
                    None => shared.context("no --token-file for this host"),
                };
                let got = match token {
                    Ok(t) => read_host(client, name, origin, &t).await,
                    Err(e) => Err(e),
                };
                got.unwrap_or_else(|e| {
                    eprintln!("cmux-vmd fleet: {name}: {e:#}: not placing on it");
                    unread(name)
                })
            }
        });
        let mut read = Vec::new();
        for r in reads {
            read.push(r.await);
        }
        hosts.extend(read);
    }
    age_out(&mut hosts, now, a.max_age_s);
    if let Some(r) = &a.registry {
        apply_registry(&mut hosts, &read_registry(r)?);
    }
    if let Some(l) = &ledger {
        l.ledger.apply(&mut hosts);
    }
    let policy = Policy { min_spare: a.min_spare.max(1), steer_pct: steer_pct(&a) };
    let out = match &a.place_class {
        Some(class) if a.verb == "scale" => scale(&a, &hosts, class, policy, now).await?,
        Some(class) => {
            let decision = place::place(&hosts, class, policy);
            let mut v = serde_json::to_value(&decision)?;
            crate::set_field(&mut v, "schema", json!(place::DECISION_SCHEMA));
            crate::set_field(&mut v, "class", json!(class.name));
            if let (Some(l), place::Decision::Place { host }) = (ledger.as_mut(), &decision) {
                let id = format!("{host}-{}", uuid::Uuid::new_v4().simple());
                l.ledger.placed(&id, host, class, now);
                l.save()?;
                crate::set_field(&mut v, "start_id", json!(id));
            }
            v
        }
        None => serde_json::to_value(
            a.classes.iter().map(|c| place::fill(&hosts, c, policy, now)).collect::<Vec<_>>(),
        )?,
    };
    println!("{}", serde_json::to_string_pretty(&out)?);
    Ok(())
}

/// The `--state` file (schema `vmd-scale/v1`), locked for the run so two `scale` runs never both buy.
fn open_scale_state(path: &std::path::Path) -> Result<(std::fs::File, crate::scale::ScaleState)> {
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .with_context(|| format!("open {}", path.display()))?;
    file.lock().with_context(|| format!("lock {}", path.display()))?;
    let text = std::io::read_to_string(&file)?;
    let st: crate::scale::ScaleState = if text.trim().is_empty() {
        crate::scale::ScaleState::default()
    } else {
        serde_json::from_str(&text).with_context(|| path.display().to_string())?
    };
    if st.schema != crate::scale::STATE_SCHEMA {
        bail!("{}: schema {}, want {}", path.display(), st.schema, crate::scale::STATE_SCHEMA);
    }
    Ok((file, st))
}

/// Drains `host` through its daemon (`POST /v1/host/drain`) before it is released.
async fn drain_host(a: &Args, host: &str) -> Result<()> {
    let (_, origin, tf) = a
        .hosts
        .iter()
        .find(|(n, _, _)| n == host)
        .with_context(|| format!("{host}: no --host origin to drain it through"))?;
    let token = match tf {
        Some(p) => read_token(p)?,
        None => read_token(a.token_file.as_ref().context("no --token-file for this host")?)?,
    };
    let _ = rustls::crypto::ring::default_provider().install_default();
    let client = cmux_egress::client_builder("cmux_vmd::fleet")
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(150))
        .build()
        .context("http client")?;
    cmux_egress::allow_named(origin);
    let r = client
        .post(format!("{origin}/v1/host/drain"))
        .bearer_auth(token)
        .json(&json!({"deadline_ms": 120_000}))
        .send()
        .await
        .with_context(|| format!("POST {origin}/v1/host/drain"))?;
    let status = r.status();
    let body: serde_json::Value = r.json().await.unwrap_or_default();
    if !status.is_success() {
        bail!("drain {host}: HTTP {status}");
    }
    // Machines the drain could not write to disk would be lost with the host.
    let left = body.pointer("/host/in_memory").and_then(serde_json::Value::as_u64).unwrap_or(0);
    if left > 0 {
        bail!("drain {host}: {left} machine(s) still in memory; not releasing it");
    }
    Ok(())
}

/// `scale`: decide ([`crate::scale::decide`]), and with `--apply` act through the registry's `vmd_scale`.
async fn scale(
    a: &Args,
    hosts: &[HostCapacity],
    class: &Class,
    policy: Policy,
    now: u64,
) -> Result<serde_json::Value> {
    use crate::scale::Action;
    let path = a.scale_state.as_deref().context("scale needs --state")?;
    let (mut file, mut st) = open_scale_state(path)?;
    let d = crate::scale::decide(hosts, class, policy, a.want, &a.scale, &mut st, now);
    let mut v = serde_json::to_value(&d)?;
    let mut applied = json!(false);
    if a.apply {
        let plan = match a.registry.as_deref().filter(|r| r.is_file()) {
            Some(r) => {
                let text = std::fs::read_to_string(r).with_context(|| r.display().to_string())?;
                let reg: serde_json::Value =
                    serde_json::from_str(&text).with_context(|| r.display().to_string())?;
                crate::scale::plan(&reg, r)
            }
            None => None,
        };
        applied = match (&d.action, plan) {
            (Action::Hold { .. }, _) => json!(false),
            (_, None) => json!({"skipped": "no vmd_scale block in --registry (a registry file)"}),
            (Action::Up { hosts: n }, Some(p)) => {
                let mut got = Vec::new();
                let mut log = Vec::new();
                for _ in 0..*n {
                    let (host, l) = crate::scale::add_one(&p, class).await;
                    log.extend(l);
                    match host {
                        Some(h) => got.push(Some(h)),
                        None => break,
                    }
                }
                // The cooldown starts even when nothing came, so a failing provider is not hammered.
                st.upped(&got, d.host_slots, now);
                json!({"added": got, "providers": log})
            }
            (Action::Down { host }, Some(p)) if p.release.is_some() => {
                let res = async {
                    drain_host(a, host).await?;
                    crate::scale::release(&p, host).await
                }
                .await;
                match res {
                    Ok(()) => {
                        st.downed(host, now);
                        json!({"released": host})
                    }
                    Err(e) => json!({"error": format!("{e:#}")}),
                }
            }
            (Action::Down { .. }, Some(_)) => json!({"skipped": "vmd_scale has no release argv"}),
        };
    }
    crate::set_field(&mut v, "applied", applied);
    {
        use std::io::{Seek as _, Write as _};
        let text = serde_json::to_string_pretty(&st)?;
        file.set_len(0)?;
        file.rewind()?;
        file.write_all(text.as_bytes())?;
        file.sync_data()?;
    }
    Ok(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| (*x).to_owned()).collect()
    }

    #[test]
    fn parses_hosts_tokens_and_classes() {
        let a = parse(s(&[
            "place",
            "2x4",
            "--host",
            "h1=https://h1.example:7070/",
            "--host",
            "h2=http://10.0.0.2:7070@/etc/t",
            "--token-file",
            "/t",
            "--class",
            "4x8",
            "--min-spare",
            "2",
        ]))
        .unwrap();
        assert_eq!(a.place_class.unwrap().name, "2x4");
        assert_eq!(a.hosts[0], ("h1".into(), "https://h1.example:7070".into(), None));
        assert_eq!(a.hosts[1], ("h2".into(), "http://10.0.0.2:7070".into(), Some("/etc/t".into())));
        assert_eq!(a.classes.len(), 1);
        assert_eq!(a.min_spare, 2);
        let f = parse(s(&["fill", "--capacity-file", "x.json"])).unwrap();
        assert_eq!(f.classes, Class::defaults());
        assert!(parse(s(&["fill"])).is_err());
        assert!(parse(s(&["place", "big", "--capacity-file", "x"])).is_err());
        assert!(parse(s(&["grow"])).is_err());
        // `scale` needs its state file; --apply is a switch.
        assert!(parse(s(&["scale", "2x4", "--capacity-file", "x"])).is_err());
        let sc = parse(s(&[
            "scale",
            "2x4",
            "--capacity-file",
            "x",
            "--apply",
            "--state",
            "/s",
            "--want",
            "12",
            "--max-hosts",
            "4",
            "--idle-grace-s",
            "60",
        ]))
        .unwrap();
        assert!(sc.apply);
        assert_eq!((sc.want, sc.scale.max_hosts, sc.scale.idle_grace_ms), (12, 4, 60_000));
        // Reports need a ledger and a host, and nothing else.
        let r =
            parse(s(&["refused", "h1", "--ledger", "/l", "--reason", "429", "--start-id", "x"]))
                .unwrap();
        assert_eq!((r.report_host.as_deref(), r.reason.as_deref()), (Some("h1"), Some("429")));
        assert!(parse(s(&["started", "h1"])).is_err());
        assert!(parse(s(&["started"])).is_err());
        // A ledger turns steering on at the default line; --steer-pct sets it, 0 turns it off.
        assert_eq!(steer_pct(&f), None);
        let l = parse(s(&["fill", "--capacity-file", "x", "--ledger", "/l"])).unwrap();
        assert_eq!(steer_pct(&l), Some(place::DEFAULT_STEER_PCT));
        let off = parse(s(&["fill", "--capacity-file", "x", "--ledger", "/l", "--steer-pct", "0"]))
            .unwrap();
        assert_eq!(steer_pct(&off), None);
    }

    #[tokio::test]
    async fn parallel_places_through_one_ledger_spread_and_learn() {
        let dir = std::env::temp_dir().join(format!("vmd-ledger-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let caps = dir.join("caps.json");
        let ledger = dir.join("ledger.json");
        let hosts = vec![live("a", 64, 0), live("b", 56, 0)];
        std::fs::write(&caps, serde_json::to_string(&hosts).unwrap()).unwrap();
        let place_args = |extra: &[&str]| {
            let mut v = s(&["place", "2x4", "--capacity-file"]);
            v.push(caps.display().to_string());
            v.extend(s(&["--max-age-s", "100000000000", "--ledger"]));
            v.push(ledger.display().to_string());
            v.extend(s(extra));
            v
        };
        for _ in 0..4 {
            run(place_args(&[])).await.unwrap();
        }
        let read = || -> crate::ledger::Ledger {
            serde_json::from_str(&std::fs::read_to_string(&ledger).unwrap()).unwrap()
        };
        let l = read();
        assert_eq!(l.pending.len(), 4);
        // a has 8 GiB more free; the ledger counts its in-flight starts: a, a (tie at 56 GiB, by name), a, then b.
        let order: Vec<&str> = l.pending.iter().map(|p| p.host.as_str()).collect();
        assert_eq!(order, ["a", "a", "a", "b"]);
        let on_a: Vec<String> =
            l.pending.iter().filter(|p| p.host == "a").map(|p| p.id.clone()).collect();
        let mut rep = s(&["refused", "a", "--reason", "429", "--ledger"]);
        rep.push(ledger.display().to_string());
        rep.extend(s(&["--start-id", on_a.last().unwrap()]));
        run(rep).await.unwrap();
        let l = read();
        assert_eq!(l.learned[0].host, "a");
        assert_eq!(l.learned[0].start_limit, u32::try_from(on_a.len() - 1).unwrap().max(1));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn capacities_read_one_or_many_and_check_the_schema() {
        let one = serde_json::to_string(&unread("a")).unwrap();
        assert_eq!(parse_capacities(&one).unwrap().len(), 1);
        assert_eq!(parse_capacities(&format!("[{one},{one}]")).unwrap().len(), 2);
        let wrong = one.replace("vmd-capacity/v1", "vmd-capacity/v9");
        assert!(parse_capacities(&wrong).is_err());
    }

    fn live(name: &str, max_gib: u64, committed_gib: u64) -> HostCapacity {
        HostCapacity {
            accepting: true,
            at_unix_ms: 1,
            mem_total_mib: (max_gib + 2) * 1024,
            reserve_mib: 2048,
            max_mem_mib: max_gib * 1024,
            committed_mib: committed_gib * 1024,
            net_slots_free: 16_000,
            ..unread(name)
        }
    }

    #[test]
    fn the_registry_caps_names_and_holds_hosts() {
        let dir = std::env::temp_dir().join(format!("vmd-fleet-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let block = |enabled: bool| {
            json!({"vmd": {"enabled": enabled, "class": "2vcpu-4gib", "vm_gib": 4, "mem_gib": 126,
                "ci_mem_max_gib": 67, "reserve_gib": 10, "vm_ram_gib": 48, "max_vms": 12}})
        };
        std::fs::write(dir.join("host-a.json"), block(true).to_string()).unwrap();
        std::fs::write(dir.join("host-b.json"), block(false).to_string()).unwrap();
        std::fs::write(dir.join("host-c.json"), block(true).to_string()).unwrap();
        std::fs::write(dir.join("no-vmd.json"), r#"{"name":"no-vmd"}"#).unwrap();
        std::fs::write(dir.join("_order.json"), "[1,2]").unwrap();
        let reg = read_registry(&dir).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(
            reg.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(),
            ["host-a", "host-b", "host-c"]
        );
        assert_eq!(Class::parse(reg[0].1.class.as_deref().unwrap()), Class::parse("2x4"));

        // host-a: the daemon thinks it has 124 GiB, the registry leaves 48 for VMs. host-b: disabled.
        // host-c: no live record. stray: live but not in the registry.
        let mut hosts = vec![live("host-a", 124, 8), live("host-b", 124, 0), live("stray", 124, 0)];
        apply_registry(&mut hosts, &reg);
        let a = &hosts[0];
        assert!(a.accepting);
        assert_eq!(a.max_mem_mib, 48 * 1024);
        assert_eq!(a.committed_mib, 8 * 1024);
        assert_eq!(a.slots_free(&Class::parse("2x4").unwrap()), 10);
        assert!(!hosts[1].accepting);
        assert!(!hosts[2].accepting);
        assert_eq!(hosts[3].host, "host-c");
        assert!(!hosts[3].accepting);
        // One accepting host of 12 slots, 2 used: the placer keeps min_spare and places on it.
        let c = Class::parse("2x4").unwrap();
        assert_eq!(
            place::place(&hosts, &c, Policy::default()),
            place::Decision::Place { host: "host-a".into() }
        );
        let f = place::fill(&hosts, &c, Policy::default(), 0);
        assert_eq!((f.slots_total, f.slots_used, f.slots_free, f.hosts_accepting), (12, 2, 10, 1));
    }

    #[test]
    fn registry_files_read_as_one_object_a_map_or_a_list() {
        let b = json!({"enabled": true, "vm_ram_gib": 8});
        let map = json!({"h1": {"vmd": b}, "h2": {"other": 1}});
        assert_eq!(registry_entries(&map, "x").unwrap().len(), 1);
        let list = json!([{"name": "h1", "vmd": b}, {"vmd": b}]);
        assert_eq!(registry_entries(&list, "x").unwrap().len(), 1);
        let one = json!({"vmd": b});
        assert_eq!(registry_entries(&one, "h9").unwrap()[0].0, "h9");
    }

    #[test]
    fn old_records_stop_accepting() {
        let mut h = unread("a");
        h.accepting = true;
        h.at_unix_ms = 1_000;
        let mut fresh = h.clone();
        fresh.host = "b".into();
        fresh.at_unix_ms = 100_000;
        let mut v = vec![h, fresh];
        age_out(&mut v, 130_000, 120);
        assert!(!v[0].accepting);
        assert!(v[1].accepting);
    }
}
