//! `agent-session-start` of an app tab (`app_host`, [`super::AGENT_SESSION_START_APP_TAB_CAPABILITY`]):
//! an unbound agent tab of the Mac app's own (`install:<id>`) starts as that app's first send
//! starts it (`agent_session_start.rs` module docs). A phone's first prompt to any agent tab of the
//! Mac starts the chat here, with nothing done on the Mac, whether the Mac app shows the tab, has
//! it in the background, or has never opened it.

use std::path::Path;
use std::sync::Arc;
use std::time::Instant;

use serde_json::{Value, json};

use super::super::{MessageWriter, Refusal, SurfaceId, ok, refuse, refuse_with_data};
use super::{
    AgentSessionStarts, START_PATIENCE, StartParams, StartRefused, StartTimings,
    THREAD_STACK_BYTES, catalog_family, connect_noting, create_session, folder_trusted, ms_since,
    ready_catalog,
};
use crate::mux::Mux;
use crate::state::conversation_tabs_store::{ConversationTabRecord, validate_harness};

/// `install:` and a short id of the app's: what `app_host` may name (also on
/// `agent-session-trust`, agent_session_trust.rs).
pub(in crate::server) fn app_host_valid(host: &str) -> bool {
    host.strip_prefix("install:").is_some_and(|id| {
        (1..=128).contains(&id.len())
            && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.:-".contains(&b))
    })
}

/// The tab's own agent (its record's `harness`) when `surface` is an unbound agent tab of the
/// app `app_host`; else why not: a bound tab says its session (`data.session`), so the caller
/// attaches to it instead. `agent-session-trust` answers for exactly these tabs, bound or not.
pub(in crate::server) fn app_tab_startable(
    mux: &Mux,
    surface: SurfaceId,
    app_host: &str,
) -> Result<Option<String>, (Refusal, Option<Value>)> {
    let runtime = mux.surface(surface).ok_or((Refusal::UnknownTab, None))?;
    match mux.conversation_tab_of(&runtime) {
        Some(ConversationTabRecord::AgentSession { host, session, harness, .. })
            if host == app_host =>
        {
            match session {
                Some(session) => Err((Refusal::Bound, Some(json!({"session": session})))),
                None => Ok(harness),
            }
        }
        _ => Err((Refusal::UnknownTab, None)),
    }
}

/// The store's answer for where a new chat of `surface`'s workspace starts
/// (`workspace.agent_start.get`, cx-9aps), with `seed` as its first candidate.
pub(crate) fn surface_agent_start(
    mux: &Mux,
    surface: SurfaceId,
    seed: Option<&str>,
) -> Option<Value> {
    let workspace = mux.surface_workspace(surface)?;
    let selectors = mux.ordinary_workspace_selectors(workspace)?;
    mux.agent_start(&selectors, seed).ok()
}

/// The folder an app tab's chat starts in, as the Mac's pane picks it: the caller's `cwd` (the
/// home folder only when the person confirmed it), else the store's answer for the tab's
/// workspace. An agent-home answer is made here (0700, marked as made by cmux), as the app makes it.
pub(super) fn app_tab_folder(
    mux: &Mux,
    surface: SurfaceId,
    cwd: Option<&str>,
    home_confirmed: bool,
) -> Result<String, (Refusal, Option<Value>)> {
    let bad_folder = |cwd: &str| (Refusal::BadRequest, Some(json!({"field": "cwd", "cwd": cwd})));
    if let Some(cwd) = cwd {
        // The person's own pick of the home folder, which the pane asks about first.
        if home_confirmed {
            super::super::agent_session_trust::home_rule(cwd, true)
                .map_err(|refusal| (refusal, Some(json!({"cwd": cwd}))))?;
            return Ok(cwd.to_owned());
        }
        let answer = surface_agent_start(mux, surface, Some(cwd));
        let skipped = answer.as_ref().and_then(|answer| answer.pointer("/skipped/reason"));
        return match skipped.and_then(Value::as_str) {
            None => match answer.as_ref().and_then(|answer| answer["cwd"].as_str()) {
                Some(folder) if answer.as_ref().is_some_and(|a| a["kind"] == "seed") => {
                    Ok(folder.to_owned())
                }
                // A tab outside any workspace: the folder as named, under the home rule.
                _ if answer.is_none() => {
                    super::super::agent_session_trust::home_rule(cwd, false)
                        .map_err(|refusal| (refusal, Some(json!({"cwd": cwd}))))?;
                    if !Path::new(cwd).is_dir() {
                        return Err(bad_folder(cwd));
                    }
                    Ok(cwd.to_owned())
                }
                _ => Err(bad_folder(cwd)),
            },
            Some("home") => Err((Refusal::HomeUnconfirmed, Some(json!({"cwd": cwd})))),
            Some("above_home") => Err((Refusal::AboveHome, Some(json!({"cwd": cwd})))),
            // Another workspace's agent-home folder or a folder that is not there.
            Some(_) => Err(bad_folder(cwd)),
        };
    }
    let answer = surface_agent_start(mux, surface, None).ok_or((Refusal::BadRequest, None))?;
    let folder = answer["cwd"].as_str().ok_or((Refusal::BadRequest, None))?.to_owned();
    if answer["kind"] == "agent_home" {
        make_agent_home(Path::new(&folder))
            .map_err(|_| (Refusal::BadRequest, Some(json!({"field": "cwd", "cwd": folder}))))?;
    }
    Ok(folder)
}

/// The made-by-cmux marker of an agent-home folder: acpmux trusts the folder by construction when
/// it holds this as a regular file (acpmux `trust::AGENT_HOME_MARKER`, `made_by_cmux`; the app's
/// `AgentHome.marker`).
const AGENT_HOME_MARKER: &str = ".cmux-agent-home";

/// An agent-home folder as the app makes it (`AgentHome.made`): `path` and its missing parents,
/// the last one owner-only, marked as made by cmux. The marker is written on every start, for a
/// folder already there too (the app marks on every start as well), so acpmux trusts it as it
/// trusts the app's; without it the phone's first prompt in a workspace with no folder was refused
/// as an untrusted folder (`agent_session.untrusted_folder`).
pub(crate) fn make_agent_home(path: &Path) -> std::io::Result<()> {
    if !path.is_dir() {
        std::fs::create_dir_all(path)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
        }
    }
    // A folder that cannot take the marker still starts; acpmux then asks about it as any folder.
    let _ = mark_made_by_cmux(path);
    Ok(())
}

/// Writes [`AGENT_HOME_MARKER`] in `folder` when it is missing, as the app's `AgentHome.mark`
/// does: never through a symlink (neither `folder` nor the marker may be one), owner-only (0600),
/// and an existing marker is kept as it is.
#[cfg(unix)]
fn mark_made_by_cmux(folder: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt as _;
    if !std::fs::symlink_metadata(folder)?.file_type().is_dir() {
        return Err(std::io::ErrorKind::InvalidInput.into());
    }
    match std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(folder.join(AGENT_HOME_MARKER))
    {
        Ok(_) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        Err(error) => Err(error),
    }
}

/// No marker off Unix: acpmux asks about the folder as any folder.
#[cfg(not(unix))]
fn mark_made_by_cmux(_folder: &Path) -> std::io::Result<()> {
    Ok(())
}

/// `agent-session-start` with `app_host` (the parent ran the host gate).
pub(super) fn start_app_tab(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    socket: std::path::PathBuf,
    mut params: StartParams,
    writer: &MessageWriter,
) -> bool {
    let Some(app_host) = params.app_host.clone() else {
        return refuse(writer, id, Refusal::BadRequest);
    };
    // The Mac's own send names none of these: a Cloud credential, route or MCP pick, a person key.
    let foreign = [
        ("credentials", params.credentials.is_some()),
        ("claude_machine_login", params.claude_machine_login),
        ("claude_team_route", params.claude_team_route),
        ("hosted_mcp_servers", params.hosted_mcp_servers.is_some()),
        ("require_person_key", params.require_person_key),
    ]
    .into_iter()
    .find_map(|(field, set)| set.then_some(field));
    if let Some(field) = foreign {
        return super::super::bad_field::refuse_field(writer, id, Some(field));
    }
    let record_harness = match app_tab_startable(mux, params.surface, &app_host) {
        Ok(harness) => harness,
        Err((refusal, data)) => return refuse_or_data(writer, id, refusal, data),
    };
    if params.harness.is_none() {
        params.harness = record_harness.filter(|harness| validate_harness(harness).is_ok());
    }
    let cwd =
        match app_tab_folder(mux, params.surface, params.cwd.as_deref(), params.home_confirmed) {
            Ok(cwd) => cwd,
            Err((refusal, data)) => return refuse_or_data(writer, id, refusal, data),
        };
    params.cwd = Some(cwd);
    let Some(slot) = AgentSessionStarts::reserve(mux, params.surface) else {
        return refuse(writer, id, Refusal::Limit);
    };
    let surface = params.surface;
    let (worker_mux, worker_writer, worker_id) = (mux.clone(), writer.clone(), id.clone());
    let spawned = std::thread::Builder::new()
        .name("mux-agent-start-app".into())
        .stack_size(THREAD_STACK_BYTES)
        .spawn(move || {
            let began = Instant::now();
            let mut timings = StartTimings::default();
            let result = run(&worker_mux, client, &socket, &params, &app_host, &mut timings);
            drop(slot);
            timings.total = Some(ms_since(began));
            match result {
                Ok(mut data) => {
                    if let Value::Object(map) = &mut data {
                        map.insert("timings_ms".into(), timings.wire());
                    }
                    worker_mux.control_clients().remember_started_tab(client, surface);
                    ok(&worker_writer, worker_id, data)
                }
                Err((refusal, data)) => refuse_or_data(
                    &worker_writer,
                    worker_id,
                    refusal,
                    timings.refusal_data(refusal, data),
                ),
            };
        });
    if spawned.is_err() {
        return refuse(writer, id, Refusal::Limit);
    }
    true
}

fn refuse_or_data(
    writer: &MessageWriter,
    id: Option<Value>,
    refusal: Refusal,
    data: Option<Value>,
) -> bool {
    match data {
        Some(data) => refuse_with_data(writer, id, refusal, data),
        None => refuse(writer, id, refusal),
    }
}

/// The Mac's first-send start on this machine's acpmux, then the bind.
fn run(
    mux: &Arc<Mux>,
    client: u64,
    socket: &Path,
    params: &StartParams,
    app_host: &str,
    timings: &mut StartTimings,
) -> Result<Value, (Refusal, Option<Value>)> {
    let began = Instant::now();
    timings.at("acpmux_connect");
    let (link, started) = connect_noting(mux, socket).map_err(|refusal| (refusal, None))?;
    (timings.acpmux_connect, timings.acpmux_started) = (Some(ms_since(began)), started);
    let checks = Instant::now();
    let until = checks + START_PATIENCE.ceiling;
    let cwd = params.cwd.as_deref().ok_or((Refusal::BadRequest, None))?;
    timings.at("catalog");
    let (mut link, catalog) = ready_catalog(socket, link, cwd, params.harness.as_deref(), until)
        .map_err(|refusal| (refusal, None))?;
    let result = start_and_bind(
        mux, client, socket, &mut link, &catalog, params, app_host, checks, until, timings,
    );
    link.close();
    result.map_err(|StartRefused(refusal, data)| (refusal, data))
}

#[allow(clippy::too_many_arguments)]
fn start_and_bind(
    mux: &Arc<Mux>,
    client: u64,
    socket: &Path,
    link: &mut Arc<super::AcpmuxLink>,
    catalog: &Value,
    params: &StartParams,
    app_host: &str,
    checks: Instant,
    until: Instant,
    timings: &mut StartTimings,
) -> Result<Value, StartRefused> {
    let cwd = params.cwd.as_deref().ok_or(Refusal::BadRequest)?;
    let family = catalog_family(catalog, params.harness.as_deref());
    // The folder's trust, as the Mac's pane checks it before its first send. The caller asks the
    // person about an untrusted one (`data.cwd`) and answers with acpmux `acp.trust.set`.
    timings.at("trust");
    let trust = super::ask_again(socket, link, until, "acp.trust.get", json!({"cwd": cwd}))?;
    if !folder_trusted(&trust, family.as_deref().or(params.harness.as_deref())) {
        let shown = trust.get("cwd").and_then(Value::as_str).unwrap_or(cwd);
        return Err(StartRefused(Refusal::UntrustedFolder, Some(json!({"cwd": shown}))));
    }
    let cwd = trust.get("cwd").and_then(Value::as_str).unwrap_or(cwd).to_owned();
    // The Mac's own `session/new` (webviews `hostConfig.ts` `newSessionParams`): no policy, so
    // acpmux's start level (the person's default permission mode) decides, as for the Mac.
    let mut meta = serde_json::Map::new();
    if let Some(harness) = &params.harness {
        meta.insert("harness".into(), json!(harness));
    }
    if let Some(model) = &params.model {
        meta.insert("model".into(), json!(model));
    }
    if let Some(workspace) = mux.surface_workspace_key(params.surface) {
        meta.insert("workspaceId".into(), json!(workspace));
    }
    let new = json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": meta}});
    timings.checks = Some(ms_since(checks));
    let spawn = Instant::now();
    timings.at("session_new");
    let created = create_session(socket, link, new, until)
        .map_err(|error| StartRefused::of_session_new(error).naming(params.harness.as_deref()));
    timings.session_new = Some(ms_since(spawn));
    let created = created?;
    timings.session_new_warm = super::session_new_warm(&created);
    let session = created
        .get("sessionId")
        .and_then(Value::as_str)
        .filter(|session| !session.is_empty())
        .ok_or(Refusal::Refused)?
        .to_owned();
    let harness = [
        created.pointer("/_meta/acpmux/harness").and_then(Value::as_str),
        params.harness.as_deref(),
        family.as_deref(),
    ]
    .into_iter()
    .flatten()
    .filter_map(|harness| harness.rsplit('/').next())
    .find(|harness| validate_harness(harness).is_ok())
    .map(str::to_owned);
    let bind = Instant::now();
    timings.at("bind");
    let actor = super::super::super::origin_gate::connection_actor(mux, client);
    let _rebinding = mux.control_clients().agent_sessions.rebinding();
    let bound = mux.bind_conversation_tab_session_as(
        &actor,
        params.surface,
        &session,
        None,
        harness.as_deref(),
    );
    timings.bind = Some(ms_since(bind));
    match bound {
        Ok((record, _)) => Ok(json!({
            "surface": params.surface,
            "session": session,
            "harness": harness,
            "conversation": record.wire(),
        })),
        Err(_) => {
            // The tab closed, or the Mac's own send bound it first: this session is no one's.
            let _ = link.call(
                "_acpmux/kill",
                json!({"sessionId": session, "purge": true}),
                super::CALL_TIMEOUT,
            );
            match app_tab_startable(mux, params.surface, app_host) {
                Err((refusal, data)) => Err(StartRefused(refusal, data)),
                Ok(_) => Err(Refusal::Refused.into()),
            }
        }
    }
}
