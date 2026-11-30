//! The daemon's HTTP API (bearer token). Every mutating reply carries its timings in ms.
//!
//! ```text
//! POST   /v1/machines                 {name?, image?, vcpus?, mem_mib?, labels?, egress?}
//! GET    /v1/machines
//! GET    /v1/machines/{id}
//! DELETE /v1/machines/{id}
//! POST   /v1/machines/{id}/pause        {to_disk?}: to disk frees its RAM (host default: --pause-to-disk)
//! POST   /v1/machines/{id}/resume | /snapshot
//! GET    /v1/machines/{id}/files?path=P      raw bytes
//! PUT    /v1/machines/{id}/files?path=P      raw bytes (&mode=octal)
//! POST   /v1/machines/{id}/exec       {program, args?, env?, cwd?, stdin? (b64), timeout_ms?}
//! GET    /v1/machines/{id}/ports         open forwards: {ports: [{port, protocol, host_addr, url, ...}]}
//! POST   /v1/machines/{id}/ports         {port, protocol?: "tcp"}: forward a guest port to the host
//! DELETE /v1/machines/{id}/ports/{port}  close that forward
//! POST   /v1/machines/{id}/quarantine   {reason}: drop all its traffic (it keeps running)
//! POST   /v1/machines/{id}/release      undo a quarantine
//! GET    /v1/abuse                    per machine: limits' drop counters, egress IP, quarantine
//! GET    /v1/snapshots
//! DELETE /v1/snapshots/{id}
//! POST   /v1/snapshots/{id}/fork      same body as create (image ignored); pulls it from the cold tier if absent
//! POST   /v1/snapshots/{id}/push      to the cold tier (--r2-env)
//! POST   /v1/snapshots/{id}/pull      from the cold tier onto this host
//! POST   /v1/machines/{id}/push       a machine paused on disk, to the cold tier
//! POST   /v1/machines/{id}/restore    a pushed machine onto this host (any host), paused on disk
//! GET    /v1/placement                counted capacity for cross-host placement (place.rs, vmd-capacity/v1)
//! GET    /v1/leases                   every machine's lease, for the hub's diff (host/lease.rs)
//! POST   /v1/leases/renew             {ids?: [id], all?: bool}: the hub's heartbeat renews what it knows
//! GET    /v1/host                     capacity for placement: memory budget, machines by state, slots, disk, draining
//! POST   /v1/host/drain               {deadline_ms?}: refuse new work, write every machine to disk (reboot prep)
//! POST   /v1/host/undrain             take work again (the drain outlives a reboot)
//! GET    /healthz                     (no token)
//! /v1/vms..., /v1/templates...        cmux-platform's own-host contract (ownhost.rs)
//! GET    /v1/features                 {features: [...]} (FEATURES)
//! /v1/ingress/{hostname}              the front door's rules (ingress.rs)
//! ```

use std::sync::Arc;

use axum::Json;
use axum::Router;
use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Path, Query, Request, State};
use axum::http::{HeaderMap, Method, StatusCode, header};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use serde::Deserialize;
use serde_json::json;

use crate::forward::Forwards;
use crate::host::{CreateRequest, ExecRequest, Host, VmdError};
use crate::ownhost::OwnHost;

/// Largest request body (file uploads).
pub const MAX_BODY: usize = 192 * 1024 * 1024;

#[derive(Clone)]
struct AppState {
    host: Arc<Host>,
    forwards: Arc<Forwards<Arc<Host>>>,
    token: Arc<str>,
}

/// What this daemon offers beyond the base verbs, answered by `GET /v1/features`.
/// One entry per line, so parallel additions merge.
pub const FEATURES: &[&str] = &["ingress"];

/// The API with port forwards listening on loopback only.
pub fn router(host: Arc<Host>, own: Arc<OwnHost>, token: String) -> Router {
    router_with(host, own, None, token, std::net::Ipv4Addr::LOCALHOST.into())
}

/// The API with port forwards listening on `forward_bind` (`--forward-bind`).
pub fn router_with_forward_bind(
    host: Arc<Host>,
    own: Arc<OwnHost>,
    token: String,
    forward_bind: std::net::IpAddr,
) -> Router {
    router_with(host, own, None, token, forward_bind)
}

/// [`router_with_forward_bind`] plus the front door's rule API when `ingress` is given.
pub fn router_with(
    host: Arc<Host>,
    own: Arc<OwnHost>,
    ingress: Option<Arc<crate::ingress::Ingress>>,
    token: String,
    forward_bind: std::net::IpAddr,
) -> Router {
    let forwards = Forwards::new(host.clone(), forward_bind);
    let state = AppState { host, forwards, token: token.into() };
    let mut api = Router::new()
        .route("/v1/features", get(|| async { Json(json!({"features": FEATURES})) }))
        .route("/v1/machines", post(create).get(list))
        .route("/v1/machines/{id}", get(get_one).delete(remove))
        .route("/v1/host", get(host_capacity))
        .route("/v1/host/drain", post(drain))
        .route("/v1/host/undrain", post(undrain))
        .route("/v1/leases", get(leases))
        .route("/v1/leases/renew", post(renew_leases))
        .route("/v1/machines/{id}/pause", post(pause))
        .route("/v1/machines/{id}/resume", post(resume))
        .route("/v1/machines/{id}/snapshot", post(snapshot))
        .route("/v1/machines/{id}/files", get(read_file).put(write_file))
        .route("/v1/machines/{id}/exec", post(exec))
        .route("/v1/machines/{id}/ports", get(ports).post(open_port))
        .route("/v1/machines/{id}/ports/{port}", delete(close_port))
        .route("/v1/machines/{id}/replace", post(replace))
        .route("/v1/machines/{id}/quarantine", post(quarantine))
        .route("/v1/machines/{id}/release", post(release))
        .route("/v1/abuse", get(abuse))
        .route("/v1/placement", get(placement))
        .route("/v1/snapshots", get(snapshots))
        .route("/v1/snapshots/{id}", delete(remove_snapshot))
        .route("/v1/snapshots/{id}/fork", post(fork))
        .route("/v1/snapshots/{id}/push", post(push_snapshot))
        .route("/v1/snapshots/{id}/pull", post(pull_snapshot))
        .route("/v1/machines/{id}/push", post(push_machine))
        .route("/v1/machines/{id}/restore", post(restore_machine))
        .merge(crate::ownhost::routes(own));
    if let Some(ing) = ingress {
        // A deleted VM's ingress rules go with it.
        let sweep = Arc::clone(&ing);
        api = api.merge(crate::ingress::routes(ing)).layer(middleware::from_fn(
            move |req: Request, next: Next| {
                let sweep = Arc::clone(&sweep);
                async move {
                    let delete = req.method() == Method::DELETE;
                    let resp = next.run(req).await;
                    if delete && resp.status().is_success() {
                        sweep.sweep();
                    }
                    resp
                }
            },
        ));
    }
    let api = api.layer(middleware::from_fn_with_state(state.clone(), auth));
    Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .merge(api)
        .layer(DefaultBodyLimit::max(MAX_BODY))
        .with_state(state)
}

/// Constant-time comparison, so the token cannot be found byte by byte from reply timing.
fn token_matches(given: &[u8], want: &[u8]) -> bool {
    given.len() == want.len() && given.iter().zip(want).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
}

async fn auth(
    State(st): State<AppState>,
    headers: HeaderMap,
    req: Request,
    next: Next,
) -> Response {
    let given = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .unwrap_or("");
    if !token_matches(given.as_bytes(), st.token.as_bytes()) {
        return ApiError(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "missing or wrong bearer token".into(),
        )
        .into_response();
    }
    next.run(req).await
}

pub(crate) struct ApiError(pub(crate) StatusCode, pub(crate) &'static str, pub(crate) String);

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error": {"code": self.1, "message": self.2}}))).into_response()
    }
}

impl From<VmdError> for ApiError {
    fn from(e: VmdError) -> Self {
        let msg = e.to_string();
        match e {
            VmdError::MachineNotFound => Self(StatusCode::NOT_FOUND, "machine_not_found", msg),
            VmdError::SnapshotNotFound => Self(StatusCode::NOT_FOUND, "snapshot_not_found", msg),
            VmdError::InvalidState { .. } => Self(StatusCode::CONFLICT, "invalid_state", msg),
            VmdError::InvalidInput(_) => Self(StatusCode::BAD_REQUEST, "invalid_input", msg),
            VmdError::HostFull(_) => Self(StatusCode::SERVICE_UNAVAILABLE, "host_full", msg),
            VmdError::WorkMachineLost(_) => Self(StatusCode::BAD_GATEWAY, "work_machine_lost", msg),
            VmdError::Backend(_) => Self(StatusCode::INTERNAL_SERVER_ERROR, "backend", msg),
        }
    }
}

pub(crate) type ApiResult = Result<Response, ApiError>;

async fn create(State(st): State<AppState>, Json(req): Json<CreateRequest>) -> ApiResult {
    let (machine, timing) = st.host.create(req).await?;
    Ok((StatusCode::CREATED, Json(json!({"machine": machine, "timing": timing}))).into_response())
}

async fn list(State(st): State<AppState>) -> ApiResult {
    Ok(Json(json!({"machines": st.host.list()})).into_response())
}

async fn get_one(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    Ok(Json(json!({"machine": st.host.get(&id)?})).into_response())
}

async fn remove(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    st.host.delete(&id).await?;
    st.forwards.close_machine(&id);
    Ok(StatusCode::NO_CONTENT.into_response())
}

async fn host_capacity(State(st): State<AppState>) -> ApiResult {
    Ok(Json(json!({"host": st.host.capacity()})).into_response())
}

#[derive(serde::Deserialize, Default)]
struct DrainBody {
    #[serde(default)]
    deadline_ms: Option<u64>,
}

async fn drain(State(st): State<AppState>, body: Bytes) -> ApiResult {
    let body = if body.is_empty() {
        DrainBody::default()
    } else {
        serde_json::from_slice::<DrainBody>(&body)
            .map_err(|e| VmdError::InvalidInput(format!("drain body: {e}")))?
    };
    let deadline = std::time::Duration::from_millis(body.deadline_ms.unwrap_or(300_000));
    Ok(Json(json!({"host": st.host.drain(deadline).await?})).into_response())
}

async fn undrain(State(st): State<AppState>) -> ApiResult {
    Ok(Json(json!({"host": st.host.undrain().await?})).into_response())
}

async fn leases(State(st): State<AppState>) -> ApiResult {
    Ok(Json(st.host.leases()).into_response())
}

#[derive(Deserialize)]
struct RenewBody {
    #[serde(default)]
    ids: Option<Vec<String>>,
    #[serde(default)]
    all: bool,
}

async fn renew_leases(State(st): State<AppState>, Json(b): Json<RenewBody>) -> ApiResult {
    let renewed = match (b.all, b.ids) {
        (true, None) => st.host.renew_leases(None),
        (false, Some(ids)) => st.host.renew_leases(Some(&ids)),
        _ => {
            return Err(
                VmdError::InvalidInput("give exactly one of ids or all: true".into()).into()
            );
        }
    };
    Ok(Json(json!({"renewed": renewed})).into_response())
}

#[derive(Deserialize)]
struct PauseBody {
    #[serde(default)]
    to_disk: Option<bool>,
}

async fn pause(State(st): State<AppState>, Path(id): Path<String>, body: Bytes) -> ApiResult {
    // No body (or an empty one) takes the host default, as before this field existed.
    let to_disk = if body.iter().all(u8::is_ascii_whitespace) {
        None
    } else {
        serde_json::from_slice::<PauseBody>(&body)
            .map_err(|e| VmdError::InvalidInput(format!("pause body: {e}")))?
            .to_disk
    };
    let timing = match to_disk {
        Some(d) => st.host.pause_to(&id, d).await?,
        None => st.host.pause(&id).await?,
    };
    Ok(Json(json!({"timing": timing})).into_response())
}

async fn resume(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    Ok(Json(json!({"timing": st.host.resume(&id).await?})).into_response())
}

async fn snapshot(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    let (snapshot, timing) = st.host.snapshot(&id).await?;
    Ok((StatusCode::CREATED, Json(json!({"snapshot": snapshot, "timing": timing}))).into_response())
}

async fn placement(State(st): State<AppState>) -> ApiResult {
    let facts = crate::place::HostFacts {
        name: crate::place::kernel_hostname(),
        accepting: !st.host.config().root.join(crate::place::DRAIN_FILE).exists(),
        mem_total_mib: crate::place::mem_total_mib(),
        threads: std::thread::available_parallelism().map_or(1, |n| n.get() as u64),
        at_unix_ms: crate::fleet::now_ms(),
    };
    let record = crate::place::HostCapacity::from_books(
        &st.host.capacity(),
        &st.host.contract_capacity(),
        &facts,
    );
    Ok(Json(record).into_response())
}

async fn snapshots(State(st): State<AppState>) -> ApiResult {
    Ok(Json(json!({"snapshots": st.host.snapshots()})).into_response())
}

async fn remove_snapshot(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    st.host.delete_snapshot(&id).await?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

async fn push_snapshot(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    Ok(Json(st.host.push_snapshot(&id).await?).into_response())
}

async fn pull_snapshot(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    let pulled = st.host.ensure_snapshot_local(&id).await?;
    Ok(Json(json!({"pulled": pulled.is_some(), "timing": pulled})).into_response())
}

async fn push_machine(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    Ok(Json(st.host.push_machine(&id).await?).into_response())
}

async fn restore_machine(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    let (machine, timing) = st.host.restore_machine(&id).await?;
    Ok((StatusCode::CREATED, Json(json!({"machine": machine, "timing": timing}))).into_response())
}

async fn fork(
    State(st): State<AppState>,
    Path(id): Path<String>,
    body: Option<Json<CreateRequest>>,
) -> ApiResult {
    let req = body.map(|Json(r)| r).unwrap_or_default();
    let (machine, timing) = st.host.fork(&id, req).await?;
    Ok((StatusCode::CREATED, Json(json!({"machine": machine, "timing": timing}))).into_response())
}

#[derive(Deserialize)]
struct FileQuery {
    path: String,
    #[serde(default)]
    mode: Option<String>,
}

async fn read_file(
    State(st): State<AppState>,
    Path(id): Path<String>,
    Query(q): Query<FileQuery>,
) -> ApiResult {
    let data = st.host.read_file(&id, &q.path).await?;
    Ok(([(header::CONTENT_TYPE, "application/octet-stream")], data).into_response())
}

async fn write_file(
    State(st): State<AppState>,
    Path(id): Path<String>,
    Query(q): Query<FileQuery>,
    body: Bytes,
) -> ApiResult {
    let mode = match q.mode.as_deref() {
        None => None,
        Some(m) => Some(u32::from_str_radix(m, 8).map_err(|_| {
            ApiError(StatusCode::BAD_REQUEST, "invalid_input", format!("bad mode {m:?}"))
        })?),
    };
    st.host.write_file(&id, &q.path, &body, mode).await?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

async fn exec(
    State(st): State<AppState>,
    Path(id): Path<String>,
    Json(req): Json<ExecRequest>,
) -> ApiResult {
    let (exit_code, stdout, stderr, facts) = st.host.exec(&id, req).await?;
    let mut out =
        json!({"exit_code": exit_code, "stdout": B64.encode(stdout), "stderr": B64.encode(stderr)});
    merge_facts(&mut out, &facts);
    Ok(Json(out).into_response())
}

/// Add an exec's facts (signal, oom_killed, disk_full, note) beside its exit code, when any.
pub(crate) fn merge_facts(out: &mut serde_json::Value, facts: &crate::health::ExecFacts) {
    if let (Some(o), Ok(serde_json::Value::Object(f))) =
        (out.as_object_mut(), serde_json::to_value(facts))
    {
        o.extend(f);
    }
}

/// A new machine in place of a lost (or unwanted) one: same image, size, labels and egress.
async fn replace(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    let (machine, lost, timing) = st.host.replace(&id).await?;
    let body = json!({
        "machine": machine,
        "replaced": id,
        "reason": lost.as_ref().map(|l| l.reason.as_str()),
        "timing": timing,
    });
    Ok((StatusCode::CREATED, Json(body)).into_response())
}

async fn ports(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    st.host.get(&id)?;
    Ok(Json(json!({"ports": st.forwards.list(&id)})).into_response())
}

#[derive(Deserialize)]
struct OpenPort {
    port: u16,
    #[serde(default)]
    protocol: Option<String>,
}

async fn open_port(
    State(st): State<AppState>,
    Path(id): Path<String>,
    Json(req): Json<OpenPort>,
) -> ApiResult {
    match req.protocol.as_deref() {
        None | Some("tcp") => {}
        Some(p) => {
            return Err(VmdError::InvalidInput(format!("only tcp is forwarded, not {p}")).into());
        }
    }
    let info = st.forwards.open(&id, req.port).await?;
    Ok((StatusCode::CREATED, Json(info)).into_response())
}

async fn close_port(
    State(st): State<AppState>,
    Path((id, port)): Path<(String, u16)>,
) -> ApiResult {
    st.host.get(&id)?;
    if st.forwards.close(&id, port) {
        Ok(StatusCode::NO_CONTENT.into_response())
    } else {
        Err(ApiError(
            StatusCode::NOT_FOUND,
            "forward_not_found",
            format!("no forward of port {port}"),
        ))
    }
}

#[derive(Deserialize)]
struct QuarantineBody {
    reason: String,
}

async fn quarantine(
    State(st): State<AppState>,
    Path(id): Path<String>,
    Json(body): Json<QuarantineBody>,
) -> ApiResult {
    let m = st.host.quarantine(&id, &body.reason).await?;
    Ok(Json(m).into_response())
}

async fn release(State(st): State<AppState>, Path(id): Path<String>) -> ApiResult {
    let m = st.host.release(&id).await?;
    Ok(Json(m).into_response())
}

async fn abuse(State(st): State<AppState>) -> ApiResult {
    Ok(Json(st.host.abuse().await?).into_response())
}

#[cfg(test)]
mod tests {
    use super::token_matches;

    #[test]
    fn token_comparison() {
        assert!(token_matches(b"abc", b"abc"));
        assert!(!token_matches(b"abd", b"abc"));
        assert!(!token_matches(b"ab", b"abc"));
        assert!(!token_matches(b"", b"abc"));
    }
}
