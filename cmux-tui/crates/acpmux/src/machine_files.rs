//! File and command actions this machine runs for another of the person's machines: an agent
//! whose loop runs elsewhere (a VM, say) reads, edits and runs commands on the machine the
//! person sits at, one call at a time, each where its data lives. The actions and their policy
//! are the hand's (`hand/requests.rs`, `hand/policy.rs`); this module is the door to them from
//! the hub carrier's machine-call service (`machine_call_service.rs`), in the daemon: no process
//! is started per call except the command an `exec` names.
//!
//! What a call may do here, default deny:
//!
//! - Only the actions of [`ACTIONS`]: files and one command. No agent sessions, nothing else.
//! - The caller is one of the person's own machines and the person here granted "control for my
//!   other machines signed in to this account" (the service's gate); that grant and this
//!   machine's control consent are read again for every call, before and after its policy
//!   decision, so a grant taken back stops the next call.
//! - The hand's policy for a person's machine decides each call ([`config`]): paths inside the
//!   home folder or the temp folders only; never this machine's cmux, hand or agent-daemon
//!   files; never the destructive commands and paths the hand refuses at every level. The policy
//!   inputs a Cloud sets for a hand (`_level`, `_verdict`) are set here and refused in a request.
//! - A call that touches credentials, startup files or a folder holding them is the owner's to
//!   answer on this machine. It is refused with that reason ([`NEEDS_OWNER`]) and never run, and
//!   the refusal records an owner ask: the app here shows it as a card, and the person's Allow
//!   there lets exactly that call run once when it comes again, within ten minutes. For a command this is a filter on what its command line
//!   names, not a sandbox: a command that builds such a path at run time is not caught, and the
//!   control grant already lets its holder run commands here.
//!
//! - Or, short of that grant, a read grant (`machine_read_grant.rs`): the person lets one machine
//!   read one folder here. It covers `fs.read`, `fs.list`, `fs.glob` and `fs.grep` under that
//!   folder only, resolved here (symlinks, `..`), read again for every call; the hand's policy
//!   still runs after it. A read no grant covers records a read ask naming its folder, which the
//!   app here shows as a card; only the person's Allow there makes the grant.
//!
//! The asking side's own permission prompt (the agent's harness asking the person in their chat
//! before the tool runs) is separate and comes first.

use serde_json::{Value, json};

use crate::hand::HandError;
use crate::hand::agent::Agents;
use crate::hand::config::{HandConfig, Profile};
use crate::hand::requests::{Ctx, handle_with_consent};
use crate::rpc::RpcError;

/// Every action a call may name: the hand's file actions and its one-command run.
pub const ACTIONS: &[&str] =
    &["fs.read", "fs.list", "fs.glob", "fs.grep", "fs.write", "fs.edit", "fs.patch", "exec"];

/// The refusal for a call only the owner of this machine may allow.
pub const NEEDS_OWNER: &str = "policy.needs_owner";

fn refused(code: &str, message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message).with_data(json!({"code": code}))
}

/// The checked parts of a call `{"action": A, "params": {..}}`: an action of [`ACTIONS`] and
/// object params that set none of the policy's own inputs (any `_` key).
pub fn parse(params: &Value) -> Result<(String, Value), RpcError> {
    let action = params.get("action").and_then(Value::as_str).unwrap_or_default();
    if !ACTIONS.contains(&action) {
        return Err(refused("unknown_action", format!("unknown action {action:?}")));
    }
    let inner = match params.get("params") {
        None | Some(Value::Null) => serde_json::Map::new(),
        Some(Value::Object(map)) => map.clone(),
        Some(_) => return Err(refused("invalid_arguments", "params must be an object")),
    };
    if let Some(key) = inner.keys().find(|key| key.starts_with('_')) {
        return Err(refused(
            "machine_call_denied",
            format!("a call never sets the policy's own inputs ({key})"),
        ));
    }
    Ok((action.to_owned(), Value::Object(inner)))
}

/// The policy a call runs under here: the hand's rules for a person's machine, over the home
/// folder and the temp folders, with no allow rules and no agent sessions.
#[cfg_attr(not(feature = "hub-carrier"), allow(dead_code))]
pub(crate) fn config() -> HandConfig {
    let mut roots = vec![std::env::temp_dir(), "/tmp".into()];
    roots.extend(dirs::home_dir());
    HandConfig {
        api: String::new(),
        hand: String::new(),
        key: String::new(),
        profile: Profile::Mac,
        roots,
        allow: Vec::new(),
        agent_policy: "deny-all".into(),
    }
}

fn hand_error(e: HandError) -> RpcError {
    RpcError::invalid_params(e.message).with_data(json!({"code": e.code, "detail": e.detail}))
}

/// Run one checked call under `cfg`; `consent` is read before and after the policy's decision.
/// The policy runs at the hand's `auto` level with the asking side's allow, so its hard denies
/// and its asks still hold; an ask is refused ([`NEEDS_OWNER`]) with no owner to ask (tests).
#[cfg(test)]
pub(crate) async fn run_with<C>(
    cfg: &HandConfig,
    action: &str,
    params: Value,
    consent: C,
) -> Result<Value, RpcError>
where
    C: Fn() -> Result<(), HandError>,
{
    run_asking(cfg, action, params, |_| Ok(false), consent).await
}

/// The machine a call came from, as the owner card names it.
#[cfg_attr(not(feature = "hub-carrier"), allow(dead_code))]
#[derive(Clone, Debug)]
pub(crate) struct Asker {
    /// Its hub `daemonId`.
    pub machine: String,
    /// Its name in the hub's book.
    pub name: Option<String>,
}

/// What the policy's owner ask turns into for a call from `asker`: true when the person here
/// already allowed this exact call once (the approval is taken), else an owner ask is recorded
/// for the card and false. Blocking: it reads and writes the store.
#[cfg_attr(not(feature = "hub-carrier"), allow(dead_code))]
pub(crate) fn owner_ask(asker: &Asker, call: &str, summary: &Value) -> Result<bool, String> {
    use crate::machine_read_grant::{Ask, AskKind};
    let strings = |key: &str| -> Vec<String> {
        summary
            .get(key)
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            .unwrap_or_default()
    };
    let paths: Vec<std::path::PathBuf> = strings("paths").into_iter().map(Into::into).collect();
    let argv = summary.get("argv").filter(|a| a.is_array()).map(|_| strings("argv"));
    let action = summary.get("action").and_then(Value::as_str).unwrap_or_default().to_owned();
    with_store(|store, now| {
        if store.take_approval(&asker.machine, call, now) {
            return true;
        }
        let ask = Ask {
            id: new_id(),
            kind: AskKind::Owner,
            machine: asker.machine.clone(),
            name: asker.name.clone(),
            action,
            folder: paths.first().cloned().unwrap_or_default(),
            paths,
            argv,
            call: call.to_owned(),
            at: now,
        };
        store.ask(ask, now);
        false
    })
}

/// Run one checked call under `cfg`, as [`run_with`], with `owner` answering the policy's owner
/// ask for this call (`call_digest`, the policy's summary): true runs it; false refuses it
/// ([`NEEDS_OWNER`]), naming the card the person here can allow it from.
#[cfg_attr(not(feature = "hub-carrier"), allow(dead_code))]
pub(crate) async fn run_asking<O, C>(
    cfg: &HandConfig,
    action: &str,
    mut params: Value,
    owner: O,
    consent: C,
) -> Result<Value, RpcError>
where
    O: FnOnce((String, Value)) -> Result<bool, String> + Send + 'static,
    C: Fn() -> Result<(), HandError>,
{
    let call = crate::machine_read_grant::call_digest(action, &params);
    let Some(fields) = params.as_object_mut().filter(|_| ACTIONS.contains(&action)) else {
        return Err(refused("unknown_action", format!("unknown action {action:?}")));
    };
    fields.insert("_level".to_owned(), json!("auto"));
    fields.insert("_verdict".to_owned(), json!("allow"));
    let agents = Agents::default();
    // No action of ACTIONS sends an event.
    let (sink, _events) = tokio::sync::mpsc::channel(1);
    let ctx = Ctx { cfg, agents: &agents, sink };
    let approve = |summary: Value| async move {
        let answer = tokio::task::spawn_blocking(move || owner((call, summary)))
            .await
            .map_err(|e| e.to_string())
            .and_then(|answer| answer);
        match answer {
            Ok(true) => Ok(true),
            Ok(false) => Err(HandError::new(
                NEEDS_OWNER,
                "this touches credentials, startup files or a folder that holds them: only the \
                 person at that machine may allow it. cmux there asks them now; once they allow \
                 it, make this same call again within ten minutes",
            )),
            Err(why) => Err(HandError::new(
                NEEDS_OWNER,
                format!(
                    "this touches credentials, startup files or a folder that holds them: only \
                     the person at that machine may allow it, and it could not be asked ({why})"
                ),
            )),
        }
    };
    handle_with_consent(&ctx, action, &params, approve, consent).await.map_err(hand_error)
}

/// A call from another of the person's machines, as the machine-call service admitted it.
#[cfg(feature = "hub-carrier")]
pub(crate) async fn run_from(asker: Asker, params: &Value) -> Result<Value, RpcError> {
    let (action, inner) = parse(params)?;
    let owner = move |(call, summary): (String, Value)| owner_ask(&asker, &call, &summary);
    run_asking(&config(), &action, inner, owner, || {
        crate::machine_record::require_joined_consent("control")
            .map_err(|_| HandError::new("consent_required", "local control consent is required"))?;
        let consent = crate::cloud_join::consent_status_for(&json!({}));
        let account = crate::cloud_join::machine_user_id();
        crate::machine_call_service::decide(&consent, account.as_deref())
            .map_err(|(refusal, _)| HandError::new(&refusal.reason, refusal.message))
    })
    .await
}

/// Where this machine keeps its read grants: beside its consent record, owner-only.
#[cfg_attr(not(feature = "hub-carrier"), allow(dead_code))]
pub(crate) fn read_grants_path() -> Option<std::path::PathBuf> {
    crate::machine_consent::Authority::current(std::path::PathBuf::new())
        .ok()
        .map(|authority| authority.root().join("read-grants.json"))
}

/// A short random id for a grant or an ask.
pub(crate) fn new_id() -> String {
    let id = uuid::Uuid::new_v4().simple().to_string();
    id.get(..12).unwrap_or(&id).to_owned()
}

/// Change this machine's read-grant store, under its consent authority's write lock (waiting a
/// moment for another change), and save it when `f` changed it. Blocking.
pub(crate) fn with_store<T>(
    f: impl FnOnce(&mut crate::machine_read_grant::Store, u64) -> T,
) -> Result<T, String> {
    let authority = crate::machine_consent::Authority::current(std::path::PathBuf::new())
        .map_err(|e| format!("this machine's consent folder: {e}"))?;
    let root = authority.root().to_owned();
    #[cfg(unix)]
    {
        crate::home_fs::create_dir_all(&root, 0o700)
            .map_err(|e| format!("cannot make {}: {e}", root.display()))?;
    }
    let _lock = crate::consent_grant::lock_waiting(&authority)
        .map_err(|e| format!("another change is in progress: {e}"))?;
    let path = root.join("read-grants.json");
    let mut store = crate::machine_read_grant::load_store(&path);
    let before = store.clone();
    let out = f(&mut store, unix_now());
    if store != before {
        crate::machine_read_grant::save_store(&path, &store)
            .map_err(|e| format!("cannot save {}: {e}", path.display()))?;
    }
    Ok(out)
}

/// A read from `asker` that no read grant covers and no control grant allows: records a read ask
/// for the folder it would need, for the app's card. The refusal the caller gets.
#[cfg(feature = "hub-carrier")]
pub(crate) async fn ask_read(asker: Asker, params: &Value) -> RpcError {
    use crate::machine_read_grant::{Ask, AskKind, NOT_GRANTED, asked_path, suggest_folder};
    let Ok((action, inner)) = parse(params) else {
        return parse(params).err().unwrap_or_else(|| refused(NOT_GRANTED, "not a read"));
    };
    let home = dirs::home_dir().unwrap_or_default();
    let folder = asked_path(&action, &inner).and_then(|path| suggest_folder(&path, &home));
    let Some(folder) = folder else {
        return refused(
            NOT_GRANTED,
            "no read grant covers this for this machine, and it names no folder the person at \
             that machine could grant (a folder inside the home folder): read a path inside one",
        );
    };
    let shown = folder.display().to_string();
    let asked = tokio::task::spawn_blocking(move || {
        with_store(|store, now| {
            if store.covering(&asker.machine, &folder, now).is_some() {
                return None;
            }
            // Not Now a moment ago: the same card again would be noise; the call is refused.
            if store.quieted(&asker.machine, &folder, now) {
                return Some(None);
            }
            let ask = Ask {
                id: new_id(),
                kind: AskKind::Read,
                machine: asker.machine,
                name: asker.name,
                action,
                folder,
                paths: Vec::new(),
                argv: None,
                call: String::new(),
                at: now,
            };
            Some(Some(store.ask(ask, now)))
        })
    })
    .await
    .map_err(|e| e.to_string())
    .and_then(|asked| asked);
    match asked {
        Ok(None) => refused(
            NOT_GRANTED,
            format!(
                "a read grant already covers {shown} for this machine, but the path this call \
                 names does not resolve inside it here (not there yet, or a link out of it): \
                 nothing new to ask the person there"
            ),
        ),
        Ok(Some(None)) => refused(
            NOT_GRANTED,
            format!(
                "the person at that machine answered Not Now to reading {shown} a moment ago: \
                 do without it, or ask them in the conversation"
            ),
        ),
        Ok(Some(Some(_))) => refused(
            NOT_GRANTED,
            format!(
                "no read grant covers this for this machine. cmux on that machine now asks the \
                 person there to let this machine read {shown}; call again once they allow it"
            ),
        ),
        Err(why) => refused(
            NOT_GRANTED,
            format!(
                "no read grant covers this for this machine, and it could not be asked ({why})"
            ),
        ),
    }
}

#[cfg_attr(not(feature = "hub-carrier"), allow(dead_code))]
fn unix_now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(u64::MAX)
}

/// This machine's read grants now: none when they cannot be read.
#[cfg_attr(not(feature = "hub-carrier"), allow(dead_code))]
fn read_grants() -> Vec<crate::machine_read_grant::ReadGrant> {
    read_grants_path().map(|path| crate::machine_read_grant::load(&path)).unwrap_or_default()
}

/// Whether the call `params` asks for is a read (`fs.read`, `fs.list`, `fs.glob`, `fs.grep`).
#[cfg(feature = "hub-carrier")]
pub(crate) fn is_read(params: &Value) -> bool {
    parse(params)
        .is_ok_and(|(action, _)| crate::machine_read_grant::READ_ACTIONS.contains(&action.as_str()))
}

/// Whether a live read grant of `machine`'s covers the call `params` asks for.
#[cfg(feature = "hub-carrier")]
pub(crate) fn read_grant_covers(machine: &str, params: &Value) -> bool {
    parse(params).is_ok_and(|(action, inner)| {
        crate::machine_read_grant::admit(&read_grants(), machine, unix_now(), &action, &inner)
            .is_ok()
    })
}

/// A read from `machine` that one of its read grants covers, run on the path as resolved here,
/// without the control grant. The grant is read again before and after the policy's decision.
#[cfg(feature = "hub-carrier")]
pub(crate) async fn run_read_granted(asker: Asker, params: &Value) -> Result<Value, RpcError> {
    let (action, inner) = parse(params)?;
    let machine = asker.machine.clone();
    let admit = |inner: &Value| {
        crate::machine_read_grant::admit(&read_grants(), &machine, unix_now(), &action, inner)
    };
    let resolved = admit(&inner).map_err(|(code, message)| refused(code, message))?;
    let checked = resolved.clone();
    let owner = move |(call, summary): (String, Value)| owner_ask(&asker, &call, &summary);
    run_asking(&config(), &action, resolved, owner, || {
        admit(&checked).map(drop).map_err(|(code, message)| HandError::new(code, message))
    })
    .await
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "machine_files_tests.rs"]
mod tests;
