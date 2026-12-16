//! "Run on a bigger machine" (`run_elsewhere.rs`): `_acpmux/run_elsewhere/plan {sessionId,
//! command, cwd?}` says whether a chat's command may run on another machine, which connected
//! machines can take it and exactly what would go (the base commit, every changed file, the
//! secret-looking ones left out, the untracked ones that stay); `_acpmux/run_elsewhere/start
//! {sessionId, command, cwd?, peer, digest, sendSecrets?}` starts it as a background task of the
//! chat (`hub/bg_tasks.rs`), whose output `_acpmux/bg/output` reads.
//!
//! Only the person starts one, from this machine: the methods carry a command, so a remote
//! WebSocket device and a peer are refused before anything is read (as the background-task
//! methods are), and so is the chat's own agent. A start goes only while the tree still has the
//! digest the plan showed.
//!
//! A machine goes one of two ways. An ssh peer runs the script over `ssh <peer> bash -s`. A
//! Cloud or AutoCloud machine (any of the person's machines the hub carrier reaches) gets the
//! script written into a private (0700) folder in its temp folder and run there, all as `_acpmux/machine_files_call`
//! actions (`machine_files_relay.rs`) that its own grant and policy decide; the task's runner is
//! `acpmux run-elsewhere-carrier` (`cli/run_elsewhere_carrier.rs`). That way holds a run to ten
//! minutes and 256 KB of output per stream, and its output comes when the run ends.

use super::{Conn, str_param};
use crate::hub::Hub;
use crate::rpc::{RpcError, method};
use crate::run_elsewhere as re;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::Arc;

/// The reply to a run-elsewhere method, or None for any other method.
pub(super) async fn dispatch(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if !matches!(m, method::MUX_RUN_ELSEWHERE_PLAN | method::MUX_RUN_ELSEWHERE_START) {
        return None;
    }
    if conn.origin.web_class() {
        return Some(Err(RpcError::method_not_found(&format!(
            "{m} (not served to a remote WebSocket connection or a peer)"
        ))));
    }
    if !conn.is_person() {
        return Some(Err(RpcError::invalid_params(
            "only the person starts a run on another machine",
        )));
    }
    Some(handle(hub, m, params).await)
}

/// How a run reaches its machine.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Route {
    /// `ssh <destination> bash -s`.
    Ssh(String),
    /// The machine's name, reached over the hub carrier (`machine_files_relay.rs`).
    Carrier(String),
}

/// The connected machines a run can go to, each with its route, and the others with why not.
fn machines(hub: &Hub) -> Vec<(String, Result<Route, String>)> {
    #[cfg(feature = "hub-carrier")]
    let carrier = Some((hub.hub_carrier.get().is_some(), hub.mesh_book_machines()));
    #[cfg(not(feature = "hub-carrier"))]
    let carrier: Option<(bool, Vec<(String, String)>)> = None;
    routes(&hub.peers(), carrier)
}

/// [`machines`] from the peer rows and, with the hub carrier built in, whether it runs and the
/// person's machines it reaches (`(daemonId, host)`).
pub(super) fn routes(
    peers: &[Value],
    carrier: Option<(bool, Vec<(String, String)>)>,
) -> Vec<(String, Result<Route, String>)> {
    let on_carrier = |name: &str| -> Option<Result<Route, String>> {
        let (up, book) = carrier.as_ref()?;
        // One machine by this name, as `machine_call_service::machine_key` finds it for the call.
        let mut found = book.iter().filter(|(key, host)| host == name || key == name);
        found.next()?;
        if found.next().is_some() {
            return None;
        }
        Some(if *up {
            Ok(Route::Carrier(name.to_owned()))
        } else {
            Err("this machine's hub carrier is off (not signed in?)".to_owned())
        })
    };
    let mut out: Vec<(String, Result<Route, String>)> = peers
        .iter()
        .filter_map(|p| {
            let name = p.get("name")?.as_str()?.to_owned();
            let connected = p.get("connected").and_then(Value::as_bool).unwrap_or(false);
            let ssh = p.get("url").and_then(Value::as_str).map(crate::peer::ssh_target);
            let route = match ssh {
                Some(Ok(t)) if connected => Ok(Route::Ssh(t.destination)),
                _ => match on_carrier(&name) {
                    Some(route) => route,
                    None if !connected => Err("not connected now".to_owned()),
                    None => Err("reached without ssh or the hub carrier".to_owned()),
                },
            };
            Some((name, route))
        })
        .collect();
    // The person's signed-in machines no peer row names (a Cloud or AutoCloud machine): each by
    // its host, or by its id when two share a host.
    if let Some((_, book)) = &carrier {
        for (key, host) in book {
            let shared = book.iter().filter(|(_, other)| other == host).count() > 1;
            let name = if shared { key } else { host };
            if out.iter().any(|(listed, _)| listed == name) {
                continue;
            }
            if let Some(route) = on_carrier(name) {
                out.push((name.clone(), route));
            }
        }
    }
    out
}

/// Offer the run at once: a big fetch that may leave this machine, and a machine that can take
/// it now.
fn offer_now(command: &str, machines: &[(String, Result<Route, String>)]) -> bool {
    re::offer_now(command) && machines.iter().any(|(_, route)| route.is_ok())
}

/// The reply to an `offerOnly` plan call.
fn offer_reply(command: &str, machines: &[(String, Result<Route, String>)]) -> Value {
    let mut reply = serde_json::Map::new();
    reply.insert("offerNow".into(), json!(offer_now(command, machines)));
    if let Some(kind) = re::fetch_kind(command) {
        reply.insert("fetch".into(), json!(kind));
    }
    Value::Object(reply)
}

async fn handle(hub: &Arc<Hub>, m: &str, params: &Value) -> Result<Value, RpcError> {
    let key = str_param(params, "sessionId")
        .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?;
    let session = hub.resolve(key)?;
    let meta = session.meta();
    if meta.remote_origin {
        return Err(RpcError::invalid_params("a remote chat's commands run where it runs"));
    }
    let command = str_param(params, "command")
        .ok_or_else(|| RpcError::invalid_params("command is required"))?;
    let cwd = str_param(params, "cwd").filter(|c| !c.is_empty()).map(PathBuf::from);
    let cwd = cwd.unwrap_or(meta.cwd.clone());
    let machines = machines(hub);
    // Only the early-offer answer: no git read, so a caller can ask as a command starts.
    if m == method::MUX_RUN_ELSEWHERE_PLAN
        && params.get("offerOnly").and_then(Value::as_bool) == Some(true)
    {
        return Ok(offer_reply(command, &machines));
    }
    let plan = re::plan(&cwd).await;
    let refusal = re::command_refusal(command);
    if m == method::MUX_RUN_ELSEWHERE_PLAN {
        let list: Vec<Value> = machines
            .iter()
            .map(|(name, route)| match route {
                Ok(_) => json!({"name": name, "ok": true}),
                Err(why) => json!({"name": name, "ok": false, "why": why}),
            })
            .collect();
        let why = refusal.or_else(|| plan.as_ref().err().cloned());
        let mut reply = serde_json::Map::new();
        reply.insert("eligible".into(), json!(why.is_none()));
        reply.insert("machines".into(), json!(list));
        if let Some(why) = why {
            reply.insert("why".into(), json!(why));
        }
        if let Some(kind) = re::fetch_kind(command) {
            reply.insert("fetch".into(), json!(kind));
        }
        reply.insert("offerNow".into(), json!(offer_now(command, &machines)));
        if let Ok(plan) = &plan {
            reply.insert("tree".into(), plan.view());
        }
        return Ok(Value::Object(reply));
    }
    if let Some(why) = refusal {
        return Err(RpcError::invalid_params(format!("this command stays here: {why}")));
    }
    let plan = plan.map_err(RpcError::invalid_params)?;
    let digest = str_param(params, "digest")
        .ok_or_else(|| RpcError::invalid_params("digest is required (from the plan)"))?;
    if plan.digest() != digest {
        return Err(RpcError::invalid_params(
            "the files changed since you looked; check what goes again",
        ));
    }
    let peer =
        str_param(params, "peer").ok_or_else(|| RpcError::invalid_params("peer is required"))?;
    let route = match machines.into_iter().find(|(name, _)| name == peer) {
        Some((_, Ok(route))) => route,
        Some((_, Err(why))) => return Err(RpcError::invalid_params(format!("{peer}: {why}"))),
        None => return Err(RpcError::invalid_params(format!("{peer} is not a connected machine"))),
    };
    let send_secrets: Vec<String> = params
        .get("sendSecrets")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default();
    let left_out = plan.left_out(&send_secrets);
    // What goes is cut from the diff the digest covers, so it is exactly what the person saw.
    let patch = if left_out.is_empty() {
        plan.patch.clone()
    } else {
        re::patch_without(&plan.patch, &left_out)
    };
    let run_id = uuid::Uuid::now_v7().simple().to_string();
    let script = re::remote_script(&plan, &patch, &left_out, command, &run_id)
        .map_err(RpcError::invalid_params)?;
    let path = write_script(&run_id, &script)
        .map_err(|e| RpcError::internal(format!("save the run's script: {e}")))?;
    let task = match &route {
        Route::Ssh(destination) => re::task_command("ssh", destination, &path),
        Route::Carrier(machine) => {
            if script.len() as u64 > crate::hand::fsops::MAX_FILE_BYTES {
                let _ = crate::home_fs::remove_file(&path);
                return Err(RpcError::invalid_params(format!(
                    "{peer}: the changes are too big to send to a Cloud machine (over 8 MB); commit and push them first"
                )));
            }
            let me = crate::self_command::SelfCommand::current()
                .map_err(|e| RpcError::internal(format!("find this acpmux: {e}")))?;
            re::carrier_task_command(&me, machine, &path)
        }
    };
    let description = format!("{} on {peer}", crate::bg_run::label(None, command));
    // The task's own shell removes the script when the run ends; a start acpmux refuses (a stopped
    // chat, too many tasks) leaves it here, readable only by this user.
    let started = hub
        .bg_start(
            &session,
            &task,
            Some(plan.root.clone()),
            Some(description),
            false,
            false,
            None,
            // by_person: only the person starts a run elsewhere (refused to the chat's agent
            // above), and its ssh or carrier runner needs to reach outside the chat's sandbox.
            true,
            None,
            Default::default(),
            None,
        )
        .await?;
    Ok(json!({
        "task": started,
        "machine": peer,
        "base": plan.base,
        "sent": plan.files.len().saturating_sub(left_out.len()),
        "leftOut": left_out,
    }))
}

/// The run's script, readable only by this user, in `<ACPMUX_HOME>/run-elsewhere/`; the task
/// removes it when the run ends.
fn write_script(run_id: &str, script: &str) -> std::io::Result<PathBuf> {
    use std::io::Write as _;
    let dir = crate::config::home().join("run-elsewhere");
    crate::home_fs::create_dirs(&dir)?;
    let path = dir.join(format!("{run_id}.sh"));
    let mut options = crate::home_fs::OpenOptions::new();
    options.write(true).create_new(true).mode(0o600);
    options.open(&path)?.write_all(script.as_bytes())?;
    Ok(path)
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "run_elsewhere_tests.rs"]
mod tests;
