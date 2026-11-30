//! cmux-platform's own-host contract (cmux-platform `src/server/cloud/ownhost/API.md`, v1), served
//! beside the daemon's own `/v1/machines` API on the same bearer token.
//!
//! ```text
//! POST   /v1/vms                  {request_id, template_id, vcpus, mem_mib, disk_gib, name, tag,
//!                                  edge_rules?: [{domain, destination:{host,port}, headers}]}
//! PUT    /v1/vms/{id}/edge-rules  {request_id, rule}   -> {vm_id, domain, replaced: true}
//!                                  (404 edge_rule_missing: it never adds a domain)
//! GET    /v1/capabilities         {edge_rules, ...}
//! GET    /v1/vms?name=N | ?label=KEY:VALUE&offset=&limit=
//! GET    /v1/vms/{id}
//! DELETE /v1/vms/{id}             {request_id}
//! POST   /v1/vms/{id}/resume      {request_id}
//! POST   /v1/vms/{id}/pause       {request_id}
//! POST   /v1/vms/{id}/snapshot    {request_id, name?}   -> {snapshot_id, receipt}
//! PUT    /v1/vms/{id}/files       {path, mode?, content_b64}      (the bind file)
//! POST   /v1/vms/{id}/exec        {command, stdin_b64?, timeout_ms?}
//! GET    /v1/capacity             {vcpus_free, mem_mib_free, vms, max_vms}
//! PUT    /v1/templates/{name}     {snapshot_id}
//! GET    /v1/templates
//! DELETE /v1/templates/{name}
//! ```
//!
//! A create forks the template's snapshot: `template_id@<vcpus>x<mem_mib>` first (a snapshot
//! made at that size), then `template_id` when its snapshot has that size. A snapshot keeps the
//! size it was taken at, so a size no snapshot has is refused (`size_unavailable`), never served
//! at another size, and every view reports the size the VM really has. Every mutating verb is
//! idempotent on its `request_id`: applied requests are kept in `ownhost/ledger.jsonl` under the
//! daemon root (one line each, compacted on open), so a retry after a daemon restart replays
//! instead of acting twice. The owner tag is stored in the machine's labels as `tag:<key>`.
//!
//! Edge rules ([`crate::edge`]) are served only when the daemon runs with `--edge` (off by
//! default); without it a create that carries rules, or a PUT of one, is refused
//! (`edge_rules_disabled`) and `/v1/capabilities` says `edge_rules: false`. A create's rules are
//! part of its fingerprint, and the guest resolves and trusts them before the 201.

use std::collections::{BTreeMap, BTreeSet};
use std::io::Write as _;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use axum::Json;
use axum::Router;
use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::{get, post, put};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::edge::{self, Edge, EdgeRule};
use crate::host::{
    CreateRequest, ExecRequest, Host, MachineMeta, RunState, SnapshotMeta, VmdError,
};
use crate::net::{Egress, Slot};
use crate::server::{ApiError, ApiResult};
use crate::set_field;

const TAG_PREFIX: &str = "tag:";
/// Applied requests kept for replay; past this the oldest go first.
const LEDGER_CAP: usize = 50_000;
const LIST_MAX: usize = 1000;
const FILE_MAX: usize = 16 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Verb {
    Create,
    Resume,
    Pause,
    Delete,
    Snapshot,
    EdgeRule,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Record {
    request_id: String,
    verb: Verb,
    /// sha256 of the request's canonical body, so a reuse with another body is caught.
    body: String,
    vm_id: String,
    at_ms: u64,
    /// The snapshot a `snapshot` request made, so its replay returns the same one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    snapshot_id: Option<String>,
    /// An `edge_rule` request's domain and whether it replaced a rule, so its replay answers the same.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    edge: Option<(String, bool)>,
}

#[derive(Default)]
struct Ledger {
    requests: BTreeMap<String, Record>,
    /// Request ids and names of creates on their way up.
    creating: BTreeSet<String>,
    creating_names: BTreeSet<String>,
}

pub struct OwnHost {
    host: Arc<Host>,
    /// The edge proxy, when the daemon serves edge rules (`--edge`).
    edge: Option<Arc<Edge>>,
    dir: PathBuf,
    ledger: Mutex<Ledger>,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn rfc3339(ms: u64) -> String {
    chrono::DateTime::from_timestamp_millis(ms as i64)
        .unwrap_or_default()
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

fn bad(msg: impl Into<String>) -> ApiError {
    ApiError(StatusCode::BAD_REQUEST, "invalid_input", msg.into())
}

fn conflict(code: &'static str, msg: impl Into<String>) -> ApiError {
    ApiError(StatusCode::CONFLICT, code, msg.into())
}

fn not_found() -> ApiError {
    ApiError(StatusCode::NOT_FOUND, "vm_not_found", "no such VM".into())
}

/// `[A-Za-z0-9][A-Za-z0-9_-]{0,127}`
pub fn valid_vm_id(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 128
        && b.first().is_some_and(u8::is_ascii_alphanumeric)
        && b.iter().all(|c| c.is_ascii_alphanumeric() || *c == b'_' || *c == b'-')
}

/// `[a-z0-9][a-z0-9-]{0,127}`
pub fn valid_vm_name(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 128
        && b.first().is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
}

/// `[a-z][a-z0-9_]{0,62}`
pub fn valid_tag_key(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 63
        && b.first().is_some_and(u8::is_ascii_lowercase)
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'_')
}

/// Template names: `[a-z0-9][a-z0-9._@-]{0,127}` (the `@` carries a size suffix).
fn valid_template(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 128
        && b.first().is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        && b.iter().all(|c| {
            c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, b'.' | b'_' | b'-' | b'@')
        })
}

fn valid_request_id(s: &str) -> bool {
    !s.is_empty() && s.len() <= 256 && s.bytes().all(|c| c.is_ascii_graphic())
}

fn tag_of(m: &MachineMeta) -> BTreeMap<String, String> {
    m.labels
        .iter()
        .filter_map(|(k, v)| k.strip_prefix(TAG_PREFIX).map(|k| (k.to_owned(), v.clone())))
        .collect()
}

fn digest(value: &impl Serialize) -> String {
    let bytes = serde_json::to_vec(value).unwrap_or_default();
    Sha256::digest(&bytes).iter().map(|b| format!("{b:02x}")).collect()
}

#[derive(Deserialize)]
struct CreateBody {
    request_id: String,
    template_id: String,
    vcpus: u32,
    mem_mib: u32,
    disk_gib: u32,
    name: String,
    #[serde(default)]
    tag: BTreeMap<String, Value>,
    #[serde(default)]
    edge_rules: Vec<EdgeRule>,
}

/// The fields a replay must match, in a fixed order (the tag map is sorted). No rules hash as
/// before rules existed, so a create kept by an older daemon still replays.
#[derive(Serialize)]
struct CreateKey<'a> {
    template_id: &'a str,
    vcpus: u32,
    mem_mib: u32,
    disk_gib: u32,
    name: &'a str,
    tag: &'a BTreeMap<String, String>,
    #[serde(skip_serializing_if = "<[_]>::is_empty")]
    edge_rules: &'a [EdgeRule],
}

#[derive(Deserialize)]
struct EdgeRuleBody {
    request_id: String,
    rule: EdgeRule,
}

/// The fields an edge rule replay must match.
#[derive(Serialize)]
struct EdgeRuleKey<'a> {
    vm_id: &'a str,
    rule: &'a EdgeRule,
}

#[derive(Deserialize, Default)]
struct PowerBody {
    #[serde(default)]
    request_id: String,
}

#[derive(Deserialize, Default)]
struct SnapshotBody {
    #[serde(default)]
    request_id: String,
    /// Optional template name to point at the new snapshot once it is written.
    #[serde(default)]
    name: Option<String>,
}

/// The fields a snapshot replay must match.
#[derive(Serialize)]
struct SnapshotKey<'a> {
    vm_id: &'a str,
    name: Option<&'a str>,
}

#[derive(Deserialize)]
struct ListQuery {
    name: Option<String>,
    label: Option<String>,
    #[serde(default)]
    offset: usize,
    limit: Option<usize>,
}

#[derive(Deserialize)]
struct FileBody {
    path: String,
    mode: Option<u32>,
    content_b64: String,
}

#[derive(Deserialize)]
struct ExecBody {
    command: String,
    #[serde(default)]
    stdin_b64: String,
    #[serde(default)]
    timeout_ms: u64,
}

#[derive(Deserialize)]
struct TemplateBody {
    snapshot_id: String,
}

impl OwnHost {
    /// Load the ledger (compacting it) from `<root>/ownhost`.
    pub async fn open(host: Arc<Host>) -> anyhow::Result<Arc<Self>> {
        Self::open_with_edge(host, None).await
    }

    /// [`OwnHost::open`] serving edge rules through `edge`: the listeners of VMs that kept rules
    /// start again (a VM gone since is forgotten).
    pub async fn open_with_edge(
        host: Arc<Host>,
        edge: Option<Arc<Edge>>,
    ) -> anyhow::Result<Arc<Self>> {
        let dir = host.config().root.join("ownhost");
        tokio::fs::create_dir_all(dir.join("templates")).await?;
        let mut ledger = Ledger::default();
        if let Ok(text) = tokio::fs::read_to_string(dir.join("ledger.jsonl")).await {
            for line in text.lines() {
                if let Ok(r) = serde_json::from_str::<Record>(line) {
                    ledger.requests.insert(r.request_id.clone(), r);
                }
            }
        }
        prune(&mut ledger.requests);
        let own = Arc::new(Self { host, edge, dir, ledger: Mutex::new(ledger) });
        own.compact()?;
        if let Some(edge) = &own.edge {
            for vm in edge.vms() {
                match own.host.get(&vm) {
                    Ok(m) => {
                        if let Err(e) = own.open_edge(edge, &vm, m.slot).await {
                            eprintln!("cmux-vmd: edge path for {vm} not reopened: {e:#}");
                        }
                    }
                    Err(_) => edge.forget(&vm),
                }
            }
        }
        Ok(own)
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Ledger> {
        self.ledger.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn compact(&self) -> anyhow::Result<()> {
        let mut out = Vec::new();
        for r in self.lock().requests.values() {
            serde_json::to_writer(&mut out, r)?;
            out.push(b'\n');
        }
        let tmp = self.dir.join("ledger.jsonl.tmp");
        std::fs::write(&tmp, out)?;
        std::fs::rename(tmp, self.dir.join("ledger.jsonl"))?;
        Ok(())
    }

    /// Keep an applied request; on disk before its reply goes out.
    fn record(&self, r: Record) -> Result<(), ApiError> {
        let mut line = serde_json::to_vec(&r).map_err(|e| backend(e.into()))?;
        line.push(b'\n');
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.dir.join("ledger.jsonl"))
            .map_err(|e| backend(e.into()))?;
        f.write_all(&line).and_then(|()| f.sync_data()).map_err(|e| backend(e.into()))?;
        let mut l = self.lock();
        l.requests.insert(r.request_id.clone(), r);
        prune(&mut l.requests);
        Ok(())
    }

    /// The template's snapshot at exactly this size, or why there is none. A snapshot keeps the
    /// size it was taken at, so the bare template serves only a create that asks for its size: a
    /// fork at any other size would come back at the template's, and the platform's spares claimed
    /// a 4x8192 VM for every default 2x4096 chat start.
    fn template_snapshot(
        &self,
        template: &str,
        vcpus: u32,
        mem_mib: u32,
    ) -> Result<String, String> {
        let found = [format!("{template}@{vcpus}x{mem_mib}"), template.to_owned()]
            .into_iter()
            .filter_map(|t| {
                let sid = std::fs::read_to_string(self.dir.join("templates").join(&t)).ok()?;
                let meta = self.host.snapshot_meta(sid.trim())?;
                Some((t, meta))
            })
            .collect::<Vec<_>>();
        choose(&found, vcpus, mem_mib)
    }

    fn view(&self, m: &MachineMeta) -> Value {
        let disk = self.host.disk_bytes(&m.id).div_ceil(1 << 30).max(1);
        json!({
            "vm_id": m.id,
            "state": match m.state { RunState::Running => "running", RunState::Paused => "paused" },
            "name": m.name,
            "tag": tag_of(m),
            "vcpus": m.vcpus,
            "mem_mib": m.mem_mib,
            "disk_gib": disk,
            "created_at": rfc3339(m.created_unix_ms),
        })
    }

    /// The VM's view now (state `deleted` once it is gone), with this request's receipt.
    fn answer(&self, r: &Record, outcome: &str, status: StatusCode) -> axum::response::Response {
        let mut v = match self.host.get(&r.vm_id) {
            Ok(m) => self.view(&m),
            Err(_) => json!({"vm_id": r.vm_id, "state": "deleted"}),
        };
        set_field(
            &mut v,
            "receipt",
            json!({
                "request_id": r.request_id,
                "verb": r.verb,
                "vm_id": r.vm_id,
                "at": rfc3339(r.at_ms),
                "outcome": outcome,
            }),
        );
        (status, Json(v)).into_response()
    }

    /// A request id seen before: its replay when it asked the same thing, else 409.
    fn seen(&self, request_id: &str, verb: Verb, body: &str) -> Result<Option<Record>, ApiError> {
        match self.lock().requests.get(request_id) {
            None => Ok(None),
            Some(r) if r.verb == verb && r.body == body => Ok(Some(r.clone())),
            Some(_) => Err(conflict("request_conflict", "request_id was used with another body")),
        }
    }
}

impl OwnHost {
    /// Open `vm`'s path to the proxy (DNAT, host input) and its listener on `slot`.
    async fn open_edge(&self, edge: &Arc<Edge>, vm: &str, slot: u16) -> anyhow::Result<()> {
        let slot = Slot { n: slot };
        crate::net::apply_edge(&slot).await?;
        let host = Arc::downgrade(&self.host);
        let alive: edge::Alive = Arc::new(move |vm, n| {
            host.upgrade().is_some_and(|h| h.get(vm).is_ok_and(|m| m.slot == n))
        });
        edge.listen(vm, &slot, alive).await
    }

    /// Make the guest resolve `domains` to the proxy and trust the host's edge CA.
    async fn guest_edge(&self, edge: &Edge, vm: &str, domains: &[&str]) -> Result<(), ApiError> {
        let dir = std::path::Path::new(edge::GUEST_CA_PATH)
            .parent()
            .map(|p| p.display().to_string())
            .unwrap_or_default();
        // The CA goes in through the script (PEM is base64 and dashes: no quoting needed in a
        // quoted heredoc), so one guest call sets it all up.
        let script = format!(
            "mkdir -p {dir}\ncat > {path} <<'CMUX_VMD_EDGE_CA'\n{pem}CMUX_VMD_EDGE_CA\nchmod 0644 {path}\n{rest}",
            path = edge::GUEST_CA_PATH,
            pem = edge.ca_pem(),
            rest = edge::guest_script(domains),
        );
        let req = ExecRequest {
            program: "/bin/sh".into(),
            args: vec!["-c".into(), script],
            timeout_ms: 60_000,
            ..ExecRequest::default()
        };
        let (code, _out, err, _facts) = self.host.exec(vm, req).await?;
        if code != 0 {
            return Err(backend(anyhow::anyhow!(
                "guest edge setup exited {code}: {}",
                String::from_utf8_lossy(&err).trim()
            )));
        }
        Ok(())
    }

    fn edge_or_refuse(&self) -> Result<&Arc<Edge>, ApiError> {
        self.edge.as_ref().ok_or_else(|| {
            ApiError(
                StatusCode::UNPROCESSABLE_ENTITY,
                "edge_rules_disabled",
                "this daemon does not serve edge rules (start it with --edge)".into(),
            )
        })
    }
}

fn backend(e: anyhow::Error) -> ApiError {
    ApiError::from(VmdError::Backend(e))
}

fn prune(requests: &mut BTreeMap<String, Record>) {
    if requests.len() <= LEDGER_CAP {
        return;
    }
    let mut by_age: Vec<(u64, String)> =
        requests.values().map(|r| (r.at_ms, r.request_id.clone())).collect();
    by_age.sort();
    for (_, id) in by_age.into_iter().take(requests.len() - LEDGER_CAP) {
        requests.remove(&id);
    }
}

pub fn routes<S: Clone + Send + Sync + 'static>(own: Arc<OwnHost>) -> Router<S> {
    Router::new()
        .route("/v1/vms", post(create).get(list))
        .route("/v1/vms/{id}", get(get_one).delete(remove))
        .route("/v1/vms/{id}/resume", post(resume))
        .route("/v1/vms/{id}/pause", post(pause))
        .route("/v1/vms/{id}/snapshot", post(snapshot))
        .route("/v1/vms/{id}/files", put(write_file))
        .route("/v1/vms/{id}/exec", post(exec))
        .route("/v1/vms/{id}/edge-rules", put(put_edge_rule))
        .route("/v1/capabilities", get(capabilities))
        .route("/v1/capacity", get(capacity))
        .route("/v1/templates", get(templates))
        .route("/v1/templates/{name}", put(put_template).delete(delete_template))
        .with_state(own)
}

type St = State<Arc<OwnHost>>;

/// Clears a create's in-flight marks however it ends.
struct Creating<'a> {
    own: &'a OwnHost,
    request_id: String,
    name: String,
}

impl Drop for Creating<'_> {
    fn drop(&mut self) {
        let mut l = self.own.lock();
        l.creating.remove(&self.request_id);
        l.creating_names.remove(&self.name);
    }
}

async fn create(State(own): St, Json(b): Json<CreateBody>) -> ApiResult {
    if !valid_request_id(&b.request_id) {
        return Err(bad("bad request_id"));
    }
    if !valid_vm_name(&b.name) {
        return Err(bad("bad name"));
    }
    if !valid_template(&b.template_id) {
        return Err(bad("bad template_id"));
    }
    if b.vcpus == 0 || b.mem_mib == 0 || b.disk_gib == 0 {
        return Err(bad("vcpus, mem_mib and disk_gib must be positive"));
    }
    if b.tag.len() > 16 {
        return Err(bad("at most 16 tag keys"));
    }
    let mut tag = BTreeMap::new();
    for (k, v) in &b.tag {
        let Some(v) = v.as_str() else { return Err(bad(format!("tag {k} is not a string"))) };
        if !valid_tag_key(k) || v.len() > 1024 {
            return Err(bad(format!("bad tag key {k:?} or value")));
        }
        tag.insert(k.clone(), v.to_owned());
    }
    edge::validate_rules(&b.edge_rules).map_err(bad)?;
    let edge = if b.edge_rules.is_empty() { None } else { Some(Arc::clone(own.edge_or_refuse()?)) };
    let key = digest(&CreateKey {
        template_id: &b.template_id,
        vcpus: b.vcpus,
        mem_mib: b.mem_mib,
        disk_gib: b.disk_gib,
        name: &b.name,
        tag: &tag,
        edge_rules: &b.edge_rules,
    });
    let _creating = {
        if let Some(r) = own.seen(&b.request_id, Verb::Create, &key)? {
            return Ok(own.answer(&r, "replayed", StatusCode::OK));
        }
        let mut l = own.lock();
        if l.creating.contains(&b.request_id) {
            return Err(ApiError(
                StatusCode::SERVICE_UNAVAILABLE,
                "in_flight",
                "this request is still being applied".into(),
            ));
        }
        if l.creating_names.contains(&b.name) || own.host.list().iter().any(|m| m.name == b.name) {
            return Err(conflict("name_taken", "another VM holds the name"));
        }
        l.creating.insert(b.request_id.clone());
        l.creating_names.insert(b.name.clone());
        Creating { own: &own, request_id: b.request_id.clone(), name: b.name.clone() }
    };
    let sid = match own.template_snapshot(&b.template_id, b.vcpus, b.mem_mib) {
        Ok(sid) => sid,
        Err(sizes) if sizes.is_empty() => {
            return Err(ApiError(
                StatusCode::UNPROCESSABLE_ENTITY,
                "template_not_found",
                "no snapshot for the template".into(),
            ));
        }
        Err(sizes) => {
            return Err(ApiError(
                StatusCode::UNPROCESSABLE_ENTITY,
                "size_unavailable",
                format!(
                    "no snapshot of the template at {}x{} ({sizes}); snapshot one and PUT /v1/templates/{}@{}x{}",
                    b.vcpus, b.mem_mib, b.template_id, b.vcpus, b.mem_mib
                ),
            ));
        }
    };
    let labels = tag.iter().map(|(k, v)| (format!("{TAG_PREFIX}{k}"), v.clone())).collect();
    let req = CreateRequest {
        name: b.name.clone(),
        labels,
        // The own-host transport never asks for a machine without the internet (API.md).
        egress: Some(Egress::Internet),
        ..CreateRequest::default()
    };
    let (m, _timing) = own.host.fork(&sid, req).await?;
    if let Some(edge) = &edge {
        let domains: Vec<&str> = b.edge_rules.iter().map(|r| r.domain.as_str()).collect();
        let ready = async {
            edge.set_rules(&m.id, b.edge_rules.clone()).map_err(|e| backend(e.into()))?;
            own.open_edge(edge, &m.id, m.slot).await.map_err(backend)?;
            own.guest_edge(edge, &m.id, &domains).await
        }
        .await;
        if let Err(e) = ready {
            // No VM whose rules do not work: the caller retries a create, not a half one.
            edge.forget(&m.id);
            let _ = own.host.delete(&m.id).await;
            return Err(e);
        }
    }
    let r = Record {
        request_id: b.request_id,
        verb: Verb::Create,
        body: key,
        vm_id: m.id,
        at_ms: now_ms(),
        snapshot_id: None,
        edge: None,
    };
    own.record(r.clone())?;
    Ok(own.answer(&r, "applied", StatusCode::CREATED))
}

async fn power(own: Arc<OwnHost>, id: String, b: PowerBody, verb: Verb) -> ApiResult {
    if !valid_vm_id(&id) {
        return Err(not_found());
    }
    if !valid_request_id(&b.request_id) {
        return Err(bad("bad request_id"));
    }
    if let Some(r) = own.seen(&b.request_id, verb, &id)? {
        return Ok(own.answer(&r, "replayed", StatusCode::OK));
    }
    let want = if verb == Verb::Pause { RunState::Paused } else { RunState::Running };
    let m = own.host.get(&id).map_err(|_| not_found())?;
    let r = Record {
        request_id: b.request_id,
        verb,
        body: id.clone(),
        vm_id: id.clone(),
        at_ms: now_ms(),
        snapshot_id: None,
        edge: None,
    };
    if m.state == want {
        return Ok(own.answer(&r, "replayed", StatusCode::OK));
    }
    let done =
        if verb == Verb::Pause { own.host.pause(&id).await } else { own.host.resume(&id).await };
    match done {
        Ok(_) => {}
        // Another request got there first: this one finds the VM as it asked.
        Err(VmdError::InvalidState { .. }) if own.host.get(&id).is_ok_and(|m| m.state == want) => {
            return Ok(own.answer(&r, "replayed", StatusCode::OK));
        }
        Err(VmdError::MachineNotFound) => return Err(not_found()),
        Err(e) => return Err(e.into()),
    }
    own.record(r.clone())?;
    Ok(own.answer(&r, "applied", StatusCode::OK))
}

async fn resume(State(own): St, Path(id): Path<String>, b: Option<Json<PowerBody>>) -> ApiResult {
    power(own, id, b.map(|Json(b)| b).unwrap_or_default(), Verb::Resume).await
}

async fn pause(State(own): St, Path(id): Path<String>, b: Option<Json<PowerBody>>) -> ApiResult {
    power(own, id, b.map(|Json(b)| b).unwrap_or_default(), Verb::Pause).await
}

/// A full snapshot of the VM (it keeps its state: a running VM pauses for the write and resumes),
/// optionally named as a template. Replays return the snapshot the first request made.
async fn snapshot(
    State(own): St,
    Path(id): Path<String>,
    b: Option<Json<SnapshotBody>>,
) -> ApiResult {
    if !valid_vm_id(&id) {
        return Err(not_found());
    }
    let b = b.map(|Json(b)| b).unwrap_or_default();
    if !valid_request_id(&b.request_id) {
        return Err(bad("bad request_id"));
    }
    if let Some(n) = &b.name
        && !valid_template(n)
    {
        return Err(bad("bad template name"));
    }
    let body = digest(&SnapshotKey { vm_id: &id, name: b.name.as_deref() });
    if let Some(r) = own.seen(&b.request_id, Verb::Snapshot, &body)? {
        return Ok(snapshot_answer(&r, "replayed"));
    }
    let (snap, _timing) = match own.host.snapshot(&id).await {
        Ok(s) => s,
        Err(VmdError::MachineNotFound) => return Err(not_found()),
        Err(e) => return Err(e.into()),
    };
    if let Some(n) = &b.name {
        write_template(&own, n, &snap.id).await?;
    }
    let r = Record {
        request_id: b.request_id,
        verb: Verb::Snapshot,
        body,
        vm_id: id,
        at_ms: now_ms(),
        snapshot_id: Some(snap.id),
        edge: None,
    };
    own.record(r.clone())?;
    Ok(snapshot_answer(&r, "applied"))
}

fn snapshot_answer(r: &Record, outcome: &str) -> axum::response::Response {
    (
        StatusCode::CREATED,
        Json(json!({
            "snapshot_id": r.snapshot_id,
            "receipt": {
                "request_id": r.request_id, "verb": r.verb, "vm_id": r.vm_id,
                "at": rfc3339(r.at_ms), "outcome": outcome,
            },
        })),
    )
        .into_response()
}

async fn remove(State(own): St, Path(id): Path<String>, b: Option<Json<PowerBody>>) -> ApiResult {
    if !valid_vm_id(&id) {
        return Err(not_found());
    }
    let b = b.map(|Json(b)| b).unwrap_or_default();
    let request_id = if b.request_id.is_empty() { format!("delete:{id}") } else { b.request_id };
    if !valid_request_id(&request_id) {
        return Err(bad("bad request_id"));
    }
    if let Some(r) = own.seen(&request_id, Verb::Delete, &id)? {
        return Ok(own.answer(&r, "replayed", StatusCode::OK));
    }
    let m = own.host.get(&id).map_err(|_| not_found())?;
    match own.host.delete(&id).await {
        Ok(()) | Err(VmdError::MachineNotFound) => {}
        Err(e) => return Err(e.into()),
    }
    if let Some(edge) = &own.edge {
        edge.forget(&id);
    }
    let r = Record {
        request_id,
        verb: Verb::Delete,
        body: id.clone(),
        vm_id: id,
        at_ms: now_ms(),
        snapshot_id: None,
        edge: None,
    };
    own.record(r.clone())?;
    let mut v = json!({"vm_id": m.id, "state": "deleted", "name": m.name, "tag": tag_of(&m)});
    set_field(
        &mut v,
        "receipt",
        json!({
            "request_id": r.request_id, "verb": r.verb, "vm_id": r.vm_id,
            "at": rfc3339(r.at_ms), "outcome": "applied",
        }),
    );
    Ok(Json(v).into_response())
}

async fn get_one(State(own): St, Path(id): Path<String>) -> ApiResult {
    let m = own.host.get(&id).map_err(|_| not_found())?;
    Ok(Json(own.view(&m)).into_response())
}

async fn list(State(own): St, Query(q): Query<ListQuery>) -> ApiResult {
    let all = own.host.list();
    if let Some(name) = q.name {
        let vms: Vec<Value> =
            all.iter().filter(|m| m.name == name).take(1).map(|m| own.view(m)).collect();
        return Ok(Json(json!({"vms": vms})).into_response());
    }
    let selected: Vec<&MachineMeta> = match &q.label {
        None => all.iter().collect(),
        Some(sel) => {
            let Some((k, v)) = sel.split_once(':') else { return Err(bad("label is KEY:VALUE")) };
            if !valid_tag_key(k) || v.is_empty() {
                return Err(bad("label is KEY:VALUE"));
            }
            let key = format!("{TAG_PREFIX}{k}");
            all.iter().filter(|m| m.labels.get(&key).is_some_and(|x| x == v)).collect()
        }
    };
    let limit = q.limit.unwrap_or(100).clamp(1, LIST_MAX);
    let vms: Vec<Value> = selected.iter().skip(q.offset).take(limit).map(|m| own.view(m)).collect();
    Ok(Json(json!({"vms": vms, "total": selected.len()})).into_response())
}

async fn write_file(State(own): St, Path(id): Path<String>, Json(b): Json<FileBody>) -> ApiResult {
    if !b.path.starts_with('/') || b.path.split('/').any(|c| c == "..") {
        return Err(bad("path must be absolute"));
    }
    let data =
        B64.decode(b.content_b64.as_bytes()).map_err(|_| bad("content_b64 is not base64"))?;
    if data.len() > FILE_MAX {
        return Err(bad("file too large"));
    }
    if b.mode.is_some_and(|m| m > 0o7777) {
        return Err(bad("bad mode"));
    }
    own.host.get(&id).map_err(|_| not_found())?;
    own.host.write_file(&id, &b.path, &data, b.mode).await?;
    Ok(Json(json!({"vm_id": id, "path": b.path, "bytes": data.len()})).into_response())
}

async fn exec(State(own): St, Path(id): Path<String>, Json(b): Json<ExecBody>) -> ApiResult {
    own.host.get(&id).map_err(|_| not_found())?;
    B64.decode(b.stdin_b64.as_bytes()).map_err(|_| bad("stdin_b64 is not base64"))?;
    let req = ExecRequest {
        program: "/bin/sh".into(),
        args: vec!["-c".into(), b.command],
        stdin: b.stdin_b64,
        timeout_ms: b.timeout_ms,
        ..ExecRequest::default()
    };
    let (exit_code, stdout, stderr, facts) = own.host.exec(&id, req).await?;
    let mut out = json!({
        "exit_code": exit_code,
        "stdout_b64": B64.encode(stdout),
        "stderr_b64": B64.encode(stderr),
    });
    crate::server::merge_facts(&mut out, &facts);
    Ok(Json(out).into_response())
}

async fn put_edge_rule(
    State(own): St,
    Path(id): Path<String>,
    Json(b): Json<EdgeRuleBody>,
) -> ApiResult {
    if !valid_vm_id(&id) {
        return Err(not_found());
    }
    if !valid_request_id(&b.request_id) {
        return Err(bad("bad request_id"));
    }
    b.rule.validate().map_err(bad)?;
    let edge = Arc::clone(own.edge_or_refuse()?);
    let key = digest(&EdgeRuleKey { vm_id: &id, rule: &b.rule });
    let answer = |vm: &str, (domain, replaced): &(String, bool)| {
        Json(json!({"vm_id": vm, "domain": domain, "replaced": replaced})).into_response()
    };
    if let Some(r) = own.seen(&b.request_id, Verb::EdgeRule, &key)?
        && let Some(e) = &r.edge
    {
        return Ok(answer(&r.vm_id, e));
    }
    own.host.get(&id).map_err(|_| not_found())?;
    let domain = b.rule.domain.clone();
    // Only a rule the create named is replaced (cmux-platform API.md "Edge rules"): the guest
    // resolves only those domains to the proxy. A miss changes nothing and keeps no record, so
    // its replay answers the same 404.
    if !edge.put(&id, b.rule).map_err(bad)? {
        return Err(ApiError(
            StatusCode::NOT_FOUND,
            "edge_rule_missing",
            "this VM has no edge rule for that domain".into(),
        ));
    }
    let r = Record {
        request_id: b.request_id,
        verb: Verb::EdgeRule,
        body: key,
        vm_id: id,
        at_ms: now_ms(),
        snapshot_id: None,
        edge: Some((domain, true)),
    };
    own.record(r.clone())?;
    Ok(answer(&r.vm_id, r.edge.as_ref().unwrap_or(&(String::new(), true))))
}

/// What this daemon serves beyond the base contract.
async fn capabilities(State(own): St) -> ApiResult {
    Ok(Json(json!({
        "edge_rules": own.edge.is_some(),
        "edge_rules_max": edge::MAX_RULES,
    }))
    .into_response())
}

async fn capacity(State(own): St) -> ApiResult {
    Ok(Json(own.host.contract_capacity()).into_response())
}

async fn templates(State(own): St) -> ApiResult {
    let mut out = BTreeMap::new();
    let mut dir =
        tokio::fs::read_dir(own.dir.join("templates")).await.map_err(|e| backend(e.into()))?;
    while let Ok(Some(e)) = dir.next_entry().await {
        if let (Some(name), Ok(sid)) =
            (e.file_name().to_str().map(str::to_owned), tokio::fs::read_to_string(e.path()).await)
        {
            out.insert(name, sid.trim().to_owned());
        }
    }
    Ok(Json(json!({"templates": out})).into_response())
}

async fn put_template(
    State(own): St,
    Path(name): Path<String>,
    Json(b): Json<TemplateBody>,
) -> ApiResult {
    if !valid_template(&name) {
        return Err(bad("bad template name"));
    }
    if own.host.snapshot_meta(&b.snapshot_id).is_none() {
        return Err(ApiError::from(VmdError::SnapshotNotFound));
    }
    write_template(&own, &name, &b.snapshot_id).await?;
    Ok(Json(json!({"template": name, "snapshot_id": b.snapshot_id})).into_response())
}

/// Point template `name` at snapshot `sid` (atomic rename).
async fn write_template(own: &OwnHost, name: &str, sid: &str) -> Result<(), ApiError> {
    let path = own.dir.join("templates").join(name);
    let tmp = own.dir.join("templates").join(format!(".{name}.tmp"));
    tokio::fs::write(&tmp, sid).await.map_err(|e| backend(e.into()))?;
    tokio::fs::rename(&tmp, &path).await.map_err(|e| backend(e.into()))?;
    Ok(())
}

async fn delete_template(State(own): St, Path(name): Path<String>) -> ApiResult {
    if !valid_template(&name) {
        return Err(bad("bad template name"));
    }
    match tokio::fs::remove_file(own.dir.join("templates").join(&name)).await {
        Ok(()) => Ok(StatusCode::NO_CONTENT.into_response()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            Err(ApiError(StatusCode::NOT_FOUND, "template_not_found", "no such template".into()))
        }
        Err(e) => Err(backend(e.into())),
    }
}

/// A fork of `meta` has exactly the asked vcpus and memory.
fn fits(meta: &SnapshotMeta, vcpus: u32, mem_mib: u32) -> bool {
    u32::from(meta.vcpus) == vcpus && meta.mem_mib == mem_mib
}

/// The first found template (name, snapshot) whose snapshot fits, by id; else the sizes there
/// are (empty when no template was found), for `size_unavailable`.
fn choose(found: &[(String, SnapshotMeta)], vcpus: u32, mem_mib: u32) -> Result<String, String> {
    if let Some((_, meta)) = found.iter().find(|(_, m)| fits(m, vcpus, mem_mib)) {
        return Ok(meta.id.clone());
    }
    let sizes = found.iter().map(|(t, m)| format!("{t} is {}x{}", m.vcpus, m.mem_mib));
    Err(sizes.collect::<Vec<_>>().join(", "))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_snapshot_record_keeps_its_snapshot_and_old_records_still_load() {
        let old = r#"{"request_id":"r1","verb":"pause","body":"vm-1","vm_id":"vm-1","at_ms":5}"#;
        let r: Record = serde_json::from_str(old).unwrap();
        assert_eq!(r.snapshot_id, None);
        assert!(!serde_json::to_string(&r).unwrap().contains("snapshot_id"));
        let snap = Record {
            request_id: "r2".into(),
            verb: Verb::Snapshot,
            body: digest(&SnapshotKey { vm_id: "vm-1", name: Some("autocloud@2x4096") }),
            vm_id: "vm-1".into(),
            at_ms: 6,
            snapshot_id: Some("snap-1".into()),
            edge: None,
        };
        let back: Record = serde_json::from_str(&serde_json::to_string(&snap).unwrap()).unwrap();
        assert_eq!(back.verb, Verb::Snapshot);
        assert_eq!(back.snapshot_id.as_deref(), Some("snap-1"));
        // Another name under the same request id is another body: a conflict, not a replay.
        assert_ne!(back.body, digest(&SnapshotKey { vm_id: "vm-1", name: None }));
    }

    // Run 45882763507 (2026-11-26): a default 2x4096 create on the bare `autocloud` template, snapshotted
    // at 4x8192, came back 4x8192 and the platform claimed it as a default-size spare.
    fn snap(id: &str, vcpus: u8, mem_mib: u32) -> SnapshotMeta {
        SnapshotMeta {
            id: id.into(),
            source_machine: "m".into(),
            image: "i".into(),
            vcpus,
            mem_mib,
            egress: Egress::default(),
            created_unix_ms: 0,
            last_used_unix_ms: 0,
        }
    }

    #[test]
    fn only_a_snapshot_at_the_asked_size_is_chosen() {
        let bare = ("autocloud".to_owned(), snap("s-bare", 4, 8192));
        // Only the bare template, at 4x8192: a 2x4096 create is refused and told the size there is.
        assert_eq!(choose(std::slice::from_ref(&bare), 2, 4096), Err("autocloud is 4x8192".into()));
        // The bare template still serves a create at its own size.
        assert_eq!(choose(std::slice::from_ref(&bare), 4, 8192), Ok("s-bare".into()));
        // A sized template wins; one PUT at the wrong size is named, never used.
        let sized = ("autocloud@2x4096".to_owned(), snap("s-2x4", 2, 4096));
        assert_eq!(choose(&[sized, bare.clone()], 2, 4096), Ok("s-2x4".into()));
        let wrong = ("autocloud@2x4096".to_owned(), snap("s-wrong", 4, 8192));
        assert_eq!(
            choose(&[wrong, bare], 2, 4096),
            Err("autocloud@2x4096 is 4x8192, autocloud is 4x8192".into())
        );
        // No template at all is template_not_found (an empty list), not size_unavailable.
        assert_eq!(choose(&[], 2, 4096), Err(String::new()));
    }

    #[test]
    fn contract_patterns() {
        assert!(valid_vm_id("vm-0123abcd"));
        assert!(!valid_vm_id("-vm"));
        assert!(!valid_vm_id("vm/1"));
        assert!(valid_vm_name("cmux-next-abc-1"));
        assert!(!valid_vm_name("Upper"));
        assert!(!valid_vm_name(&"a".repeat(129)));
        assert!(valid_tag_key("cmux_next_team"));
        assert!(!valid_tag_key("1team"));
        assert!(valid_template("autocloud@2x4096"));
        assert!(!valid_template("../x"));
        assert!(!valid_template(".x"));
    }

    #[test]
    fn create_key_ignores_tag_order() {
        let a: BTreeMap<String, String> =
            [("b".into(), "2".into()), ("a".into(), "1".into())].into_iter().collect();
        let k = |tag: &BTreeMap<String, String>| {
            digest(&CreateKey {
                template_id: "t",
                vcpus: 2,
                mem_mib: 4096,
                disk_gib: 10,
                name: "n",
                tag,
                edge_rules: &[],
            })
        };
        let mut b = BTreeMap::new();
        b.insert("a".to_owned(), "1".to_owned());
        b.insert("b".to_owned(), "2".to_owned());
        assert_eq!(k(&a), k(&b));
        b.insert("a".to_owned(), "9".to_owned());
        assert_ne!(k(&a), k(&b));
    }

    fn key_with(rules: &[EdgeRule]) -> String {
        digest(&CreateKey {
            template_id: "t",
            vcpus: 2,
            mem_mib: 4096,
            disk_gib: 10,
            name: "n",
            tag: &BTreeMap::new(),
            edge_rules: rules,
        })
    }

    fn rule(domain: &str, token: &str) -> EdgeRule {
        serde_json::from_value(json!({
            "domain": domain,
            "destination": {"host": "gateway.example.com", "port": 443},
            "headers": {"x-edge-auth": token},
        }))
        .unwrap()
    }

    #[test]
    fn create_fingerprint_covers_edge_rules_and_keeps_old_keys() {
        // No rules: the same digest as a create from before edge rules (no `edge_rules` key).
        #[derive(Serialize)]
        struct OldKey<'a> {
            template_id: &'a str,
            vcpus: u32,
            mem_mib: u32,
            disk_gib: u32,
            name: &'a str,
            tag: &'a BTreeMap<String, String>,
        }
        let old = digest(&OldKey {
            template_id: "t",
            vcpus: 2,
            mem_mib: 4096,
            disk_gib: 10,
            name: "n",
            tag: &BTreeMap::new(),
        });
        assert_eq!(key_with(&[]), old);
        let a = key_with(&[rule("coderouter.cmux.internal", "one")]);
        assert_ne!(a, old);
        assert_eq!(a, key_with(&[rule("coderouter.cmux.internal", "one")]));
        // Another header value (a fresh token) is another request.
        assert_ne!(a, key_with(&[rule("coderouter.cmux.internal", "two")]));
    }

    #[test]
    fn a_create_body_reads_its_edge_rules() {
        let b: CreateBody = serde_json::from_value(json!({
            "request_id": "r", "template_id": "t", "vcpus": 2, "mem_mib": 4096, "disk_gib": 10,
            "name": "n",
            "edge_rules": [{"domain": "platform.cmux.internal",
                            "destination": {"host": "platform.example.com", "port": 443},
                            "headers": {"x-cmux-machine-authorization": "Bearer t"}}],
        }))
        .unwrap();
        assert_eq!(b.edge_rules.len(), 1);
        assert!(edge::validate_rules(&b.edge_rules).is_ok());
        let none: CreateBody = serde_json::from_value(json!({
            "request_id": "r", "template_id": "t", "vcpus": 2, "mem_mib": 4096, "disk_gib": 10, "name": "n",
        }))
        .unwrap();
        assert!(none.edge_rules.is_empty());
    }

    #[test]
    fn an_edge_rule_record_replays_its_answer() {
        let r = Record {
            request_id: "r3".into(),
            verb: Verb::EdgeRule,
            body: digest(&EdgeRuleKey { vm_id: "vm-1", rule: &rule("a.example.com", "t") }),
            vm_id: "vm-1".into(),
            at_ms: 7,
            snapshot_id: None,
            edge: Some(("a.example.com".into(), true)),
        };
        let line = serde_json::to_string(&r).unwrap();
        assert!(!line.contains("\"t\""), "a header value is never kept in the ledger: {line}");
        let back: Record = serde_json::from_str(&line).unwrap();
        assert_eq!(back.verb, Verb::EdgeRule);
        assert_eq!(back.edge, Some(("a.example.com".into(), true)));
    }

    #[test]
    fn prune_drops_oldest() {
        let mut m = BTreeMap::new();
        for i in 0..(LEDGER_CAP + 3) {
            let id = format!("r{i}");
            m.insert(
                id.clone(),
                Record {
                    request_id: id,
                    verb: Verb::Pause,
                    body: String::new(),
                    vm_id: "v".into(),
                    at_ms: i as u64,
                    snapshot_id: None,
                    edge: None,
                },
            );
        }
        prune(&mut m);
        assert_eq!(m.len(), LEDGER_CAP);
        assert!(!m.contains_key("r0") && !m.contains_key("r2") && m.contains_key("r3"));
    }

    #[test]
    fn times_are_rfc3339() {
        assert_eq!(rfc3339(0), "1970-01-01T00:00:00.000Z");
    }
}
