//! `cloud.vm.*`, `cloud.runs.*`, `cloud.owner.*`, `cloud.previews.*` and `cloud.machine.io`
//! (capability `cloud-api-v1`): the Cloud API calls of the `cmux-cloud-api` crate as
//! `cmux.protocol/2` operations, for the app and the `cmux` CLI (`cmux cloud api`). Each
//! operation's wire name is `cloud.` and one name of `cmux_cloud_api::CALLS`.
//!
//! Fields (spec/resource-operations-v2.json): `api` (the API's base URL), `auth`
//! (`stack|owner|worker`), `access_token` (empty only for `cloud.owner.flags`, which the app
//! reads signed out), and optionally `refresh_token`, `team`, `app_version`,
//! `local_only`, `args` (the call's object) and `key_base64` (`cloud.owner.acpmux_keyed_start`'s
//! person key, decoded into a buffer the request body owns and wipes). The daemon keeps no
//! credential and grants none: the call runs with the request's own. Only a local socket client
//! may call, so a remote device cannot use the daemon to reach the Mac's loopback services.
//!
//! A read answers the call's body; a mutation answers it as a mutation result (revision `0`,
//! never replayed: the daemon keeps no ledger of Cloud calls, and a call that must not run twice
//! carries its own idempotency key in `args`, as `cloud.runs.create` does). `cloud.runs.*` are the
//! daemon's own sandboxed Runs (`cloud_runs.rs`): a Cloud chat on a machine made for the task,
//! never a classic call (an incognito send's create is refused: `run_incognito_unavailable`). A refusal
//! is `operation.failed` with `reason` the failure's kind (`timed_out`, `transport`, `no_backend`,
//! `http`, `plan_required`, `decoding`) and `extra.failure` the library's failure object; neither
//! credential is ever in it. Calls run as async tasks on a shared multi-thread Tokio runtime
//! (synchronous `cloud.runs.*` calls run on its blocking pool), so long-polling waits never
//! starve short RPCs or spawn an OS thread per call.

use super::{MessageWriter, Mux, ResourceOperation, send_resource_response};
use crate::resource_router::ParsedResourceRequest;
use std::sync::Arc;

use ResourceOperation as Op;

/// `identify` advertises it: the daemon answers every operation of [`handles`].
pub(super) const CAPABILITY: &str = "cloud-api-v1";

/// Whether `operation` is one of this module's.
pub(super) const fn handles(operation: ResourceOperation) -> bool {
    matches!(
        operation,
        Op::CloudVmScpEndpoint
            | Op::CloudVmTunnelEnroll
            | Op::CloudVmTunnelRevoke
            | Op::CloudVmTunnelAttach
            | Op::CloudVmTunnelDetach
            | Op::CloudVmTunnelRotateKey
            | Op::CloudVmFirewallList
            | Op::CloudVmFirewallGet
            | Op::CloudVmFirewallCreate
            | Op::CloudVmFirewallDelete
            | Op::CloudVmNetworks
            | Op::CloudVmDomains
            | Op::CloudVmPublications
            | Op::CloudVmProvisionApi
            | Op::CloudVmPublicationApiKeys
            | Op::CloudVmRevokePublicationApiKey
            | Op::CloudVmAgentKeyCreate
            | Op::CloudRunsCreate
            | Op::CloudRunsStart
            | Op::CloudRunsWait
            | Op::CloudRunsCancel
            | Op::CloudRunsSandbox
            | Op::CloudOwnerAcpmuxPersonHolds
            | Op::CloudOwnerAcpmuxKeyedStart
            | Op::CloudOwnerForkRun
            | Op::CloudOwnerHandoffWait
            | Op::CloudOwnerHandoffs
            | Op::CloudOwnerHandoffOpen
            | Op::CloudOwnerHandoffBeginTurn
            | Op::CloudOwnerHarnessLoginCopy
            | Op::CloudOwnerGithubApp
            | Op::CloudOwnerGithubRepos
            | Op::CloudOwnerGithubConnect
            | Op::CloudOwnerOp
            | Op::CloudOwnerGithubComplete
            | Op::CloudOwnerGithubList
            | Op::CloudOwnerGithubCloneToken
            | Op::CloudOwnerSlack
            | Op::CloudOwnerSlackAwake
            | Op::CloudOwnerAccount
            | Op::CloudOwnerFlags
            | Op::CloudOwnerTurnCheckpoint
            | Op::CloudOwnerTurnRewind
            | Op::CloudOwnerTurns
            | Op::CloudPreviewsRefresh
            | Op::CloudPreviewsCreateLink
            | Op::CloudPreviewsRevokeLink
            | Op::CloudArtifactsRead
            | Op::CloudMachineIo
            | Op::CloudMachineChatAccess
            | Op::CloudMachinePersonalRead
            | Op::CloudMachinePersonalChange
            | Op::CloudMachineShareChat
            | Op::CloudMachineChatSecrets
            | Op::CloudMachineChiefStart
            | Op::CloudMachineChiefResize
            | Op::CloudMachineSetupDesktop
            | Op::CloudMachineFork
    )
}
pub(super) fn handle(
    mux: &Arc<Mux>,
    client: u64,
    request: ParsedResourceRequest,
    writer: &MessageWriter,
) -> bool {
    let id = request.envelope.id.clone();
    let operation = request.envelope.operation;
    if let Err(error) = super::resource_trust::trusted_local_resource_client(mux, client, operation)
    {
        return send_resource_response(writer, id, operation, Err(error));
    }
    if operation == Op::CloudMachineChiefStart && !crate::chief_policy::multiple_chiefs_enabled() {
        return send_resource_response(
            writer,
            id,
            operation,
            Err(crate::chief_policy::disabled_error(operation)),
        );
    }
    #[cfg(unix)]
    {
        // Only the verified app's own read may change the team layer: the `api` URL is the
        // caller's, so an agent or another local client could otherwise answer it.
        let app = super::apps::user_origin_allowed(mux, client);
        calls::start(mux, request, writer, app)
    }
    #[cfg(not(unix))]
    {
        let _ = request;
        let error = super::ResourceError::operation_failed(
            operation.wire_name(),
            "unsupported",
            serde_json::json!({"platform": std::env::consts::OS}),
        );
        send_resource_response(writer, id, operation, Err(error))
    }
}

/// A `team.device.policy` read the verified app made through `cloud.owner.op` (the install
/// principal's `POST /v1/read`) becomes the settings owner's team layer (RFD 0211): the owner
/// enforces it in every effective read and saves it for the next start. An unmanaged answer
/// clears it; any other call, and a refused read, changes nothing. True when the layer was set.
#[cfg(unix)]
pub(super) fn learn_team_policy(
    mux: &Arc<Mux>,
    args: &serde_json::Map<String, serde_json::Value>,
    answer: &serde_json::Value,
) -> bool {
    let schema = cmux_config::Schema::embedded();
    let Some(layer) = cmux_config::TeamPolicyLayer::from_owner_op(args, answer, schema) else {
        return false;
    };
    match mux.settings_apply(cmux_config::Op::TeamPolicySet { layer }) {
        Ok(_) => true,
        Err(refusal) => {
            eprintln!("cmux-tui: team policy not applied: {refusal:?}");
            false
        }
    }
}

/// How often the daemon reads the team policy again, at most (RFD 0211).
#[cfg(unix)]
pub(super) const TEAM_POLICY_EVERY_SECS: u64 = 15 * 60;
/// When the daemon last read it (Unix seconds; 0: not yet since this daemon started).
#[cfg(unix)]
static TEAM_POLICY_READ_AT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Claims this read when the last one is `TEAM_POLICY_EVERY_SECS` old (or none ran yet).
#[cfg(unix)]
pub(super) fn team_policy_due(clock: &std::sync::atomic::AtomicU64, now: u64) -> bool {
    use std::sync::atomic::Ordering;
    clock
        .fetch_update(Ordering::AcqRel, Ordering::Acquire, |last| {
            (last == 0 || now.saturating_sub(last) >= TEAM_POLICY_EVERY_SECS).then_some(now.max(1))
        })
        .is_ok()
}

/// Whether `token` is an install token (cmux-cloud-api's, which `owner.account` refuses too).
/// `team.device.policy` answers for the install principal only.
#[cfg(unix)]
pub(super) use cmux_cloud_api::is_install_token;

/// The arguments of the daemon's own `owner.op` read of `team.device.policy`.
#[cfg(unix)]
pub(super) fn team_policy_read_args(
    client_version: Option<&serde_json::Value>,
) -> serde_json::Map<String, serde_json::Value> {
    let mut args = serde_json::Map::new();
    args.insert("route".into(), "read".into());
    args.insert("body".into(), serde_json::json!({"op": "team.device.policy", "params": {}}));
    if let Some(version) = client_version {
        args.insert("client_version".into(), version.clone());
    }
    args
}

#[cfg(unix)]
mod calls {
    use super::super::{
        MessageWriter, Mux, ResourceError, ResourceOperation, send_resource_response,
    };
    use crate::resource_router::ParsedResourceRequest;
    use base64::Engine as _;
    use cmux_cloud_api::{Auth, Failure, Request};
    use serde_json::{Map, Value, json};
    use std::sync::{Arc, OnceLock};
    use zeroize::Zeroizing;

    /// Worker threads for the shared async Cloud API runtime. All async HTTP calls (`owner.op`,
    /// `handoff_wait`, `machine.io`, ...) multiplex onto these threads without an OS thread or
    /// concurrency cap per call; synchronous `runs.*` calls run via `spawn_blocking`.
    const RUNTIME_THREADS: usize = 4;
    static RUNTIME: OnceLock<Result<tokio::runtime::Runtime, String>> = OnceLock::new();
    /// The largest answer a call sends: what a `cmux.protocol/2` client reads (16 MiB), less
    /// room for the envelope.
    const MAX_REPLY_BYTES: usize = 16_711_680;

    fn runtime() -> Result<&'static tokio::runtime::Runtime, &'static str> {
        RUNTIME
            .get_or_init(|| {
                tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(RUNTIME_THREADS)
                    .thread_name("cloud-api")
                    .enable_all()
                    .build()
                    .map_err(|error| error.to_string())
            })
            .as_ref()
            .map_err(String::as_str)
    }

    /// Parses `request` and runs it as an async task on the shared Cloud API runtime.
    pub(super) fn start(
        mux: &Arc<Mux>,
        request: ParsedResourceRequest,
        writer: &MessageWriter,
        app: bool,
    ) -> bool {
        let id = request.envelope.id.clone();
        let operation = request.envelope.operation;
        if operation == ResourceOperation::CloudVmScpEndpoint
            && cmux_config::managed::locked("DisableFileTransfer")
        {
            let error = ResourceError::operation_failed(
                operation.wire_name(),
                "policy.file_transfer_disabled",
                json!({"message": "File transfer is turned off by your organization"}),
            );
            return send_resource_response(writer, id, operation, Err(error));
        }
        let (call, key) = match parse(operation, &request.fields) {
            Ok(parsed) => parsed,
            Err(error) => return send_resource_response(writer, id, operation, Err(error)),
        };
        if call.call == "owner.op"
            && cmux_config::managed::locked("DisableAICredentialUpload")
            && owner_op_saves_ai_credential(&call.args)
        {
            let error = ResourceError::operation_failed(
                operation.wire_name(),
                "policy.credential_upload_disabled",
                json!({"message": "AI credentials are not allowed by your organization"}),
            );
            return send_resource_response(writer, id, operation, Err(error));
        }
        // A hand-off wait outlives its request (`message_writer/long_connection.rs`): a terminal's
        // connection leaves the short lane first, or 48 waiting agents keep every hook and typed
        // command out. A one-shot check (`timeoutMs` 0) ends at once and is no long work.
        let waits = call.call == "owner.handoff_wait"
            && call.args.get("timeoutMs").and_then(Value::as_i64) != Some(0);
        if waits && let Err(full) = writer.long.hold() {
            let name = operation.wire_name();
            let error = super::super::message_writer::long_connection::long_connections_full_error(
                name, full,
            );
            return send_resource_response(writer, id, operation, Err(error));
        }
        let rt = match runtime() {
            Ok(rt) => rt,
            Err(message) => {
                let error = ResourceError::operation_failed(
                    operation.wire_name(),
                    "transport",
                    json!({"message": message}),
                );
                return send_resource_response(writer, id, operation, Err(error));
            }
        };
        let worker_mux = Arc::clone(mux);
        let worker_writer = writer.clone();
        let worker_id = id;
        rt.spawn(async move {
            let result = answer(&worker_mux, operation, &call, key).await;
            let learned = app && call.call == "owner.op" && {
                // The reply as the call answered it (a mutation's wraps it in `value`).
                let body = result.as_ref().ok().map(|reply| {
                    reply.get("value").filter(|_| operation.is_mutation()).unwrap_or(reply)
                });
                body.is_some_and(|body| super::learn_team_policy(&worker_mux, &call.args, body))
            };
            send_resource_response(&worker_writer, worker_id, operation, result);
            if app && !learned {
                read_team_policy(&worker_mux, &call).await;
            }
        });
        true
    }

    /// RFD 0211: the app signs in and its feed calls `owner.op` with this Mac's install token; at
    /// most every `TEAM_POLICY_EVERY_SECS`, the daemon reads `team.device.policy` with that same
    /// request's credential (kept for no longer than this read) and applies the answer, so a
    /// policy the team changes reaches the settings owner without the app asking.
    async fn read_team_policy(mux: &Arc<Mux>, call: &Request) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| since.as_secs());
        if call.call != "owner.op"
            || !super::is_install_token(&call.credential)
            || !super::team_policy_due(&super::TEAM_POLICY_READ_AT, now)
        {
            return;
        }
        let mut read = call.clone();
        read.args = super::team_policy_read_args(call.args.get("client_version"));
        if let Ok(answer) = cmux_cloud_api::perform(&read, Zeroizing::new(Vec::new())).await {
            super::learn_team_policy(mux, &read.args, &answer);
        }
    }

    fn invalid(field: &str, reason: &str) -> ResourceError {
        ResourceError::validation_invalid(Some(field), reason)
    }

    fn owner_op_saves_ai_credential(args: &Map<String, Value>) -> bool {
        let body = args
            .get("body")
            .or_else(|| args.get("body_json"))
            .and_then(|body| match body {
                Value::Object(body) => Some(body.clone()),
                Value::String(body) => serde_json::from_str(body).ok(),
                _ => None,
            });
        body.and_then(|body| {
            body.get("op").and_then(Value::as_str).map(|op| op == "team.agent_key.set")
        })
        .unwrap_or(false)
    }

    fn text(fields: &Map<String, Value>, name: &str) -> Option<String> {
        fields.get(name).and_then(Value::as_str).map(str::to_owned)
    }

    /// The library's request and the keyed start's key. Errors never echo a field's value.
    pub(super) fn parse(
        operation: ResourceOperation,
        fields: &Map<String, Value>,
    ) -> Result<(Request, Zeroizing<Vec<u8>>), ResourceError> {
        let call = operation
            .wire_name()
            .strip_prefix("cloud.")
            .filter(|call| cmux_cloud_api::CALLS.contains(call))
            .ok_or_else(|| invalid("operation", "not a Cloud API call"))?;
        let auth: Auth = fields
            .get("auth")
            .cloned()
            .and_then(|auth| serde_json::from_value(auth).ok())
            .ok_or_else(|| invalid("auth", "auth is stack, owner or worker"))?;
        let api = text(fields, "api").ok_or_else(|| invalid("api", "api is the API's base URL"))?;
        // Every call takes a credential but the feature flags', which the app reads signed out
        // (first-launch onboarding is gated by them): an empty one sends no Authorization.
        let credential = text(fields, "access_token")
            .map(|token| token.trim().to_owned())
            .filter(|token| !token.is_empty() || operation == ResourceOperation::CloudOwnerFlags)
            .ok_or_else(|| invalid("access_token", "access_token is required"))?;
        let args = match fields.get("args") {
            None | Some(Value::Null) => Map::new(),
            Some(Value::Object(args)) => args.clone(),
            Some(_) => return Err(invalid("args", "args is an object")),
        };
        let encoded = Zeroizing::new(text(fields, "key_base64").unwrap_or_default());
        let key = Zeroizing::new(
            base64::engine::general_purpose::STANDARD
                .decode(encoded.as_bytes())
                .map_err(|_| invalid("key_base64", "key_base64 is not base64"))?,
        );
        let api_trimmed = api.trim().to_owned();
        let chosen_backend = text(fields, "cloud_backend");
        let cloud_backend =
            cmux_cloud_api::effective_cloud_backend(chosen_backend.as_deref(), &api_trimmed, call)
                .map(str::to_owned);
        let request = Request {
            call: call.to_owned(),
            api: api_trimmed,
            auth,
            credential,
            refresh: text(fields, "refresh_token"),
            team: text(fields, "team"),
            app_version: text(fields, "app_version"),
            local_only: fields.get("local_only").and_then(Value::as_bool).unwrap_or(false),
            cloud_backend,
            args,
        };
        // With the choice as it was made: `request` no longer has it for an address that is told no
        // backend, and a build that chose v3 must hear that.
        match cmux_cloud_api::refused_on_cloud_v3(chosen_backend.as_deref(), &request.api, call) {
            Some(failure) => Err(refusal(operation, &request, &failure)),
            None => Ok((request, key)),
        }
    }

    /// Runs one call asynchronously: its result, or its refusal scrubbed of both credentials.
    async fn answer(
        mux: &Arc<Mux>,
        operation: ResourceOperation,
        request: &Request,
        key: Zeroizing<Vec<u8>>,
    ) -> Result<Value, ResourceError> {
        let (result, diagnostics) = if request.call.starts_with("runs.") {
            (Err(Failure::Transport("cloud.runs.* is retired".to_owned())), None)
        } else {
            cmux_cloud_api::perform_with_diagnostics(request, key).await
        };
        let result = result.and_then(|body| {
            let size = crate::json_bytes::json_bytes(&body);
            if size <= MAX_REPLY_BYTES {
                Ok(body)
            } else {
                Err(Failure::Transport(format!(
                    "the answer is larger than the reply limit ({MAX_REPLY_BYTES} bytes)"
                )))
            }
        });
        match result {
            Ok(body) if operation.is_mutation() => {
                let (_, generation) = mux.registry_identity();
                let mut reply = json!({"value": body, "generation": generation, "revision": "0",
                    "replayed": false});
                if let (Some(diagnostics), Value::Object(object)) = (diagnostics, &mut reply) {
                    object.insert("cloud_backend_diagnostics".into(), json!(diagnostics));
                }
                Ok(reply)
            }
            Ok(body) => match diagnostics {
                Some(diagnostics) if request.cloud_backend.is_some() => Ok(json!({
                    "__cmux_cloud_api_envelope": true,
                    "value": body,
                    "cloud_backend_diagnostics": diagnostics,
                })),
                _ => Ok(body),
            },
            Err(failure) => {
                Err(refusal_with_diagnostics(operation, request, &failure, diagnostics.as_ref()))
            }
        }
    }

    pub(super) fn refusal(
        operation: ResourceOperation,
        request: &Request,
        failure: &Failure,
    ) -> ResourceError {
        refusal_with_diagnostics(operation, request, failure, None)
    }

    fn refusal_with_diagnostics(
        operation: ResourceOperation,
        request: &Request,
        failure: &Failure,
        diagnostics: Option<&cmux_cloud_api::CloudBackendDiagnostics>,
    ) -> ResourceError {
        let refresh = request.refresh.as_deref().unwrap_or_default();
        let scrub =
            |text: &str| cmux_cloud_api::session::redact(text, refresh, &request.credential);
        let detail = scrub(&failure.json().to_string());
        let detail = serde_json::from_str::<Value>(&detail)
            .unwrap_or_else(|_| json!({"kind": failure.kind()}));
        let mut extra = json!({"failure": detail});
        if let (Some(diagnostics), Value::Object(object)) = (diagnostics, &mut extra) {
            object.insert("cloud_backend_diagnostics".into(), json!(diagnostics));
        }
        let mut error =
            ResourceError::operation_failed(operation.wire_name(), failure.kind(), extra);
        error.message = scrub(&failure.to_string());
        error
    }
}

#[cfg(all(test, unix))]
#[path = "cloud_api_tests.rs"]
mod tests;
