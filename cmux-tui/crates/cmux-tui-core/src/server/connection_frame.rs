//! One frame of a connection: authentication and pairing frames, a request's
//! dispatch with its cancellation, and the VT-state command reply. Moved out of
//! server.rs unchanged (cx-6so.3).

use crate::server::remote_relay::MuxRemoteRelayExt;
mod command_names;
#[cfg(test)]
mod command_stats_tests;
mod creation_refusals;
#[cfg(unix)]
mod machine_catalog;

use super::tree_reply_text::TreeReply;
use super::*;
use crate::diagnostics::ClientKind;

/// One frame of a connection, counted (`server-stats` section `commands`): under its command
/// name where a handler below counts it, else as `other`.
// perf-hot: <1us command-stats
pub(super) fn handle_connection_frame(
    mux: &Arc<Mux>,
    client: u64,
    transport: ClientTransport,
    message: &str,
    writer: &MessageWriter,
    scheduler: &Arc<ConnectionSurfaceScheduler>,
) -> bool {
    let commands = mux.connection_stats().commands();
    // A connection that no listener counted at its accept is counted at its first line.
    writer.kind.registered(
        commands,
        match transport {
            ClientTransport::Unix => ClientKind::Unknown,
            ClientTransport::WebSocket => ClientKind::WebSocket,
            ClientTransport::Remote => ClientKind::Remote,
        },
    );
    let _counted = commands.start_line(&writer.kind);
    handle_frame(mux, client, transport, message, writer, scheduler)
}

/// One frame of a connection. `transport` is the connection's own value
/// (not a registry lookup), so a remote-entry connection always takes the
/// remote path, also after its registry record is gone.
fn handle_frame(
    mux: &Arc<Mux>,
    client: u64,
    transport: ClientTransport,
    message: &str,
    writer: &MessageWriter,
    scheduler: &Arc<ConnectionSurfaceScheduler>,
) -> bool {
    // Keep an idle shutdown requester connected until owner cleanup closes
    // the transport, so lifecycle clients receive authoritative completion.
    // A message after the shutdown began (an accepted `shutdown-daemon`, or a
    // SIGTERM at an update, logout or reboot) must not reach dispatch: it
    // gets the pending handoff's refusal (`daemon_shutdown_pending`, "request
    // was not executed") so its client can send it again to the next daemon
    // without typing anything twice, and returning false makes the connection
    // loop close that client once the refusal is written. A close with no
    // answer left the client unable to tell whether its input arrived.
    if mux.daemon_shutdown_requested() || mux.daemon_handoff_committed() {
        let _ = pending_handoff::reject_message_during_pending_handoff(message, writer);
        return false;
    }
    // The slow request log's record of this line, from here to its reply written
    // (diagnostics/request_log.rs). It ends on this thread, or travels with the queued request.
    let _slow_log = mux.connection_stats().request_log().map(|log| {
        let (name, declared) = mux.control_clients().log_labels(client);
        // The connection of the session's journal plugin has the kind word `plugin`, also when
        // it declared nothing: one load of the connection's kind for each line.
        let plugin = writer.kind.get() == ClientKind::Plugin;
        let kind = if plugin { crate::diagnostics::request_log::Label::plugin() } else { declared };
        log.begin(client, (name, kind), &writer.open, message)
    });
    if matches!(transport, ClientTransport::Remote) || mux.is_remote_client(client) {
        return remote_relay::handle_frame(mux, client, message, writer);
    }
    // A signed-in browser's channel reaches only what the hosted page sends (web_carrier.rs):
    // before every hook, so no line of it states a role, an identity or a grant.
    #[cfg(unix)]
    if let Some(keep_open) = web_carrier::refuse_line(mux, client, message, writer) {
        return keep_open;
    }
    // The hooks below that ask what the line is share its one JSON parse.
    let line = line_value::LineValue::new(message);
    // A carrier stream's signed role, stamped by the session host before the person's first
    // byte (carrier_role.rs).
    #[cfg(unix)]
    if let Some(keep_open) = carrier_role::try_handle(mux, client, &line, writer) {
        return keep_open;
    }
    // The phone the Cloud link's owner check admitted, stamped before the stream declares the
    // phone's capability (owner_phone.rs).
    #[cfg(unix)]
    if let Some(keep_open) = owner_phone::try_handle(mux, client, &line, writer) {
        return keep_open;
    }
    // A phone's channel reaches only what hostd's Cloud ACP adapter sends (phone_carrier.rs).
    #[cfg(unix)]
    if let Some(keep_open) = phone_carrier::refuse_line(mux, client, message, writer) {
        return keep_open;
    }
    // Before the acknowledgement the handoff can still fail (for example
    // while `end_terminals` awaits every host) and this daemon keeps
    // serving. Closing here would drop the requester's pending
    // `shutdown-daemon` reply along with its connection, so a message that
    // arrives meanwhile (a subscriber's snapshot refresh) is refused
    // without being executed and the connection stays open.
    if mux.daemon_handoff_in_progress() {
        return pending_handoff::reject_message_during_pending_handoff(message, writer);
    }
    // An older client's line, upgraded to this daemon's API revision before
    // any parse (server/api_revision_wire.rs); borrowed unchanged otherwise.
    let upgraded = writer.api_revision.upgrade_request(message);
    let upgraded_line;
    let line = match &upgraded {
        std::borrow::Cow::Borrowed(_) => &line,
        std::borrow::Cow::Owned(text) => {
            upgraded_line = line_value::LineValue::new(text);
            &upgraded_line
        }
    };
    let message: &str = &upgraded;
    // A remote device never names an incognito workspace's objects (#31210).
    if let Some(keep_open) = incognito_remote::refuse_line(mux, client, message, writer) {
        return keep_open;
    }
    // Settings > Agents > Agents Can Change cmux on Read Only: an agent's app-changing line is
    // refused before any owner sees it (server/agent_app_control.rs).
    if let Some(keep_open) = agent_app_control::refuse_line(mux, client, message, writer) {
        return keep_open;
    }
    // A helper app's line that its grant does not allow is refused before any owner sees it
    // (server/origin_gate/helper_control.rs).
    if let Some(keep_open) = origin_gate::helper_control::refuse_line(mux, client, message, writer)
    {
        return keep_open;
    }
    // A host proxy's link for a teammate reaches the shared chat's verbs and nothing else the
    // daemon serves (agent_session_proxy.rs).
    #[cfg(unix)]
    if agent_session_attach::proxy_bound(mux, client) {
        return agent_session_attach::handle_bound(mux, client, message, writer);
    }
    if let Some(request) =
        crate::resource_router::parse_resource_line_given(message, || line.value())
    {
        // A v2 line the catalog parse refuses may name a routed namespace
        // operation (page-router-v1): the same JSON parse decides, so every
        // spelling of the line gets one answer.
        if request.is_err()
            && let Some(keep_open) = page_router::try_handle(mux, client, message, writer)
        {
            return keep_open;
        }
        if let Ok(envelope) = &request {
            crate::diagnostics::request_log::decoded_operation(envelope.operation.wire_name());
        }
        // Debug timing marks of a resource create, from the arrival of its
        // line to its reply (`CMUX_TUI_DEBUG_SPANS`; cx-b4sjc).
        let trace_label = request.as_ref().ok().and_then(|envelope| match envelope.operation {
            ResourceOperation::WorkspaceCreate => Some("resource:workspace.create"),
            ResourceOperation::TabCreateTerminal => Some("resource:tab.create_terminal"),
            ResourceOperation::PaneSplit => Some("resource:pane.split"),
            ResourceOperation::PaneCreate => Some("resource:pane.create"),
            ResourceOperation::WorkspaceEnsureHome => Some("resource:workspace.ensure_home"),
            _ => None,
        });
        let traced = trace_label
            .and_then(|label| crate::debug_spans::Trace::start(label, Instant::now()))
            .is_some_and(|trace| {
                crate::debug_spans::install(Some(trace));
                true
            });
        // The count of a v2 method, by its catalog name (`server-stats` section `commands`).
        let _counted = request.as_ref().ok().map(|envelope| {
            if hook_report(envelope) {
                writer.kind.observed(ClientKind::Hook);
            }
            let commands = mux.connection_stats().commands();
            commands.start(envelope.operation.wire_name(), &writer.kind)
        });
        let keep_open = origin_gate::handle_resource_line(mux, client, message, request, writer);
        if traced {
            crate::debug_spans::mark("reply.sent");
            crate::debug_spans::finish(crate::debug_spans::take());
        }
        return keep_open;
    }
    if let Some(keep_open) = loopback_forward::try_handle(mux, client, message, writer) {
        return keep_open;
    }
    #[cfg(unix)]
    if let Some(keep_open) = browser_runtime::try_handle(mux, client, message, writer) {
        return keep_open;
    }
    #[cfg(unix)]
    if let Some(keep_open) = agent_session_attach::try_handle(mux, client, message, writer)
        .or_else(|| chief_work::try_handle(mux, client, message, writer))
        .or_else(|| mobile_chat::try_handle(mux, client, message, writer))
        .or_else(|| agent_transfer::try_handle(mux, client, message, writer))
        .or_else(|| agent_inventory::try_handle(mux, client, message, writer))
        .or_else(|| agent_cli_job::try_handle(mux, client, message, writer))
        .or_else(|| agent_cli_intents::try_handle(mux, client, message, writer))
        .or_else(|| agent_inventory::watch::try_handle(mux, client, message, writer))
    {
        return keep_open;
    }
    #[cfg(unix)]
    if let Some(keep_open) = machine_catalog::try_handle(mux, client, message, writer) {
        return keep_open;
    }
    #[cfg(unix)]
    if let Some(keep_open) = apps::try_handle(mux, client, message, writer) {
        return keep_open;
    }
    #[cfg(unix)]
    if let Some(keep_open) = scripts::try_handle(mux, client, message, writer) {
        return keep_open;
    }
    #[cfg(unix)]
    if let Some(keep_open) = fs_wire::try_handle(mux, client, message, writer) {
        return keep_open;
    }
    #[cfg(unix)]
    if let Some(keep_open) = cloud_repos::try_handle(mux, client, line, writer) {
        return keep_open;
    }
    let mut request = match serde_json::from_str::<Request>(message) {
        Ok(request) => request,
        Err(error) => return send_bad_request(writer, message, &error),
    };
    // Opt-in usage patterns: the command's wire name (it parsed as a `Command`, so it is one of
    // the enum's names), never its params. One atomic load when off.
    if cmux_usage_patterns::enabled()
        && let Some(name) = command_wire_name(message)
    {
        cmux_usage_patterns::count("command", &name);
    }
    request.remote_line = incognito_remote::line_to_recheck(mux, client, message);
    // The command is counted under its name where it runs, here or on the connection's
    // dispatch thread (`handle_request_with_cancellation`).
    crate::diagnostics::line_is_named();
    crate::diagnostics::request_log::decoded_command();
    // Key-press flows: the reader parsed the key's line. With `daemon.send.write` on the dispatcher it separates the
    // wait in the connection's queue from the wait before the line was read (`CMUX_TRACE_FLOWS` only).
    if let Command::Send(send) = &request.cmd
        && let Some(flow) = send.flow
    {
        cmux_flow_trace::hop("daemon.send.read", flow, "");
    }
    // A liveness or identity ask is answered here, on the connection's reader: queued, it waited
    // behind every slower request the connection sent before it (a Cloud start, a terminal
    // create), and the app's read barrier and heartbeat timed out on a loaded Mac (#32724).
    if request.cmd.answers_before_queue() {
        return handle_request(mux, client, request, writer);
    }
    let mut pending = Some(request);
    match scheduler.dispatch(mux.clone(), client, &mut pending, message.len(), writer.clone()) {
        Some(keep_open) => keep_open,
        None => match pending.take() {
            Some(request) => handle_request(mux, client, request, writer),
            None => true,
        },
    }
}

/// The top-level `cmd` member of a line that parsed as a [`Request`] (so it is one of the
/// `Command` enum's wire names), never a nested one. Parsed only while usage patterns count.
fn command_wire_name(message: &str) -> Option<String> {
    #[derive(Deserialize)]
    struct CmdName<'a> {
        #[serde(borrow)]
        cmd: std::borrow::Cow<'a, str>,
    }
    serde_json::from_str::<CmdName<'_>>(message).ok().map(|name| name.cmd.into_owned())
}

/// Whether a v2 request is an agent hook's report (`session.journal.append` of the agent hook
/// producer): its connection is a hook child. Reads the producer's fixed word, keeps nothing.
fn hook_report(envelope: &crate::resource::RequestEnvelope) -> bool {
    envelope.operation == ResourceOperation::SessionJournalAppend
        && envelope
            .params
            .get("event")
            .and_then(|event| event.get("producer_id"))
            .and_then(Value::as_str)
            == Some(crate::AGENT_HOOK_PRODUCER_ID)
}

impl Command {
    /// Commands that read nothing a request on the same connection changes, so they need not wait
    /// for the connection's queue: `ping` and a plain `identify`. `identify` with `machine_metadata`
    /// stays in order: the handshake sends it after `client-hello`'s proof.
    pub(super) fn answers_before_queue(&self) -> bool {
        matches!(self, Self::Ping | Self::Identify { machine_metadata: false, .. })
    }
}

pub(super) fn handle_request(
    mux: &Arc<Mux>,
    client: u64,
    request: Request,
    writer: &MessageWriter,
) -> bool {
    handle_request_with_cancellation(mux, client, request, writer, None)
}

/// One decoded legacy command, counted under its wire name from here to its reply queued
/// (`server-stats` section `commands`). The direct path and the connection's dispatch
/// thread both come through here.
// perf-hot: <1us command-stats
pub(super) fn handle_request_with_cancellation(
    mux: &Arc<Mux>,
    client: u64,
    request: Request,
    writer: &MessageWriter,
    cancellation: Option<&ConnectionCancellation>,
) -> bool {
    // Freed memory goes back to the system once requests stop (malloc_quiet_trim.rs). The app's
    // liveness ask (`identify`, `ping`) is no activity: it would wake the trim on every ask.
    if !request.cmd.answers_before_queue() {
        cmux_tui_platform::malloc_quiet_trim::note_activity();
    }
    let commands = mux.connection_stats().commands();
    // What the client says it is, for the counters only (never a trust decision), before its
    // reply: the client's next line already counts under it.
    if let Some(kind) = request.cmd.declared_kind() {
        writer.kind.declare(kind);
    }
    let _counted = commands.start(request.cmd.wire_name(), &writer.kind);
    handle_request_uncounted(mux, client, request, writer, cancellation)
}

fn handle_request_uncounted(
    mux: &Arc<Mux>,
    client: u64,
    request: Request,
    writer: &MessageWriter,
    cancellation: Option<&ConnectionCancellation>,
) -> bool {
    let Request { id, cmd, remote_line } = request;
    // Queued since it arrived: the Mac may have opened or switched to an
    // incognito workspace meanwhile (#31210).
    if let Some(error) = remote_line.and_then(|line| incognito_remote::recheck(mux, &line)) {
        return send_request_error(writer, id, &error);
    }
    if let Command::UrlOpen { terminal_id, url } = cmd {
        return url_open::start(mux, client, id, terminal_id, url, writer);
    }
    if let Command::ChiefInspect(params) = cmd {
        return chief_inspect::start(mux, client, id, params, writer);
    }
    if let Command::ShellRead(params) = cmd {
        return shell_wire::read(mux, client, id, params, writer);
    }
    if cloud_conversations::is_network(&cmd) {
        return cloud_conversations::start(mux, client, id, cmd, writer);
    }
    if let Some(target) = cloud_conversations::subscribe_target(mux, &cmd) {
        return cloud_conversations::subscribe_then_announce(mux, client, id, cmd, target, writer);
    }
    if matches!(&cmd, Command::ShutdownDaemon { .. } | Command::ReloadConfig)
        && !mux.server_lifecycle_ready()
    {
        return send_request_error(writer, id, "server lifecycle is not ready");
    }
    if let Command::VtState { surface } = &cmd {
        return match send_vt_state_command_response(mux, id.clone(), *surface, writer) {
            Ok(()) => true,
            Err(error) => send_request_error(writer, id, &error.to_string()),
        };
    }

    let detach_self = match &cmd {
        Command::DetachClient { client: target, by, surface }
            if target.whole_client() == Some(client)
                && own_view_detach_target(mux, target, *surface).is_none() =>
        {
            Some(detach_actor(mux, client, by.clone()))
        }
        _ => None,
    };
    let shutdown_daemon = matches!(&cmd, Command::ShutdownDaemon { .. });
    // Its wire name, for the log line of a refused creation (creation_refusals.rs).
    let wire_name = cmd.wire_name();
    let (mut reason, mut retryable, mut details) = (None, None, None);
    let result = if matches!(
        cmd,
        Command::ListWorkspaces {
            known: None,
            limit: None,
            after: None,
            since: None,
            snapshot: None,
            have: None
        }
    ) && writer.row_shape() == tree_json::RowShape::Full
        && reads_the_built_tree(mux, client)
    {
        // The readers of one build share its tree's text (tree_reply_text.rs). A `known` or
        // `limit` request answers from its own reply (cmd_workspaces::list_workspaces).
        cmd_workspaces::list_workspaces_text(mux, writer).map(ReplyData::Tree)
    } else {
        run_command(mux, client, cmd, writer, cancellation).map(ReplyData::Value)
    };
    let mut tree = None;
    let response = match result {
        Ok(reply) => Response {
            id,
            ok: true,
            data: match reply {
                ReplyData::Value(data) => Some(data),
                ReplyData::Tree(text) => {
                    tree = Some(text);
                    None
                }
            },
            error: None,
            error_code: None,
            error_delivery: None,
        },
        Err(error) => {
            reason = conversations::error_reason(&error)
                .or_else(|| cloud_conversations::error_reason(&error));
            retryable = cloud_conversations::error_retryable(&error);
            details = renderer_grant::error_details(&error)
                .or_else(|| conversations::error_details(&error))
                .or_else(|| stop_if_idle::error_details(&error));
            let error_code = response_error_code(&error)
                .or_else(|| creation_refusals::code(wire_name, &error).map(str::to_owned));
            creation_refusals::log(wire_name, client, error_code.as_deref(), &error.to_string());
            let error_delivery =
                error.downcast_ref::<DeliveryClassifiedError>().map(|error| error.delivery);
            Response {
                id,
                ok: false,
                data: None,
                error: Some(error.to_string()),
                error_code,
                error_delivery,
            }
        }
    };
    let (response, reason) = remote_relay::redact_response(mux, client, response, reason);
    let details = details.filter(|_| !mux.is_remote_client(client));
    let response_ok = response.ok;
    let sent = match &tree {
        // A tree reply is a success, which `redact_response` keeps as it is.
        Some(tree) if response.ok => responses::send_tree_reply(writer, response, tree),
        _ => responses::send_response_with_details(writer, response, reason, retryable, details),
    };
    // The reply is out; the request's registry commits (already in the WAL)
    // go to disk now, in one flush that none of them waited for.
    mux.request_registry_flush();
    // Flush the successful acknowledgement before making the owning loop
    // leave, so process teardown cannot race the response writer.
    if shutdown_daemon && response_ok {
        if sent {
            return complete_daemon_shutdown_after_ack(mux, client, writer);
        } else {
            mux.cancel_daemon_handoff(client);
        }
    }
    if let Some(by) = detach_self
        && response_ok
        && sent
    {
        kick_client(mux, client, by);
        return false;
    }
    sent
}

/// A command's reply data: a value, or a `list-workspaces` tree as its build's shared text.
enum ReplyData {
    Value(Value),
    Tree(TreeReply),
}

/// Whether `client`'s `list-workspaces` reply is the tree as its build made it, so the reply can
/// be written from the build's shared text. The command path changes it only for a remote client
/// (`remote_relay::intercept`) and a remote device (`incognito_remote::prune_reply`).
fn reads_the_built_tree(mux: &Mux, client: u64) -> bool {
    !mux.is_remote_client(client) && !incognito_remote::is_remote_device(mux, client)
}

fn run_command(
    mux: &Arc<Mux>,
    client: u64,
    cmd: Command,
    writer: &MessageWriter,
    cancellation: Option<&ConnectionCancellation>,
) -> anyhow::Result<Value> {
    // Under `dx serve --hot-patch` every request runs the newest patched code.
    #[cfg(feature = "hotpatch")]
    return crate::hotpatch::call(
        handle_command_with_cancellation,
        (mux, client, cmd, writer, cancellation),
    )
    .and_then(|result| result);
    #[cfg(not(feature = "hotpatch"))]
    handle_command_with_cancellation(mux, client, cmd, writer, cancellation)
}

fn send_vt_state_command_response(
    mux: &Mux,
    id: Option<Value>,
    surface: SurfaceId,
    writer: &MessageWriter,
) -> anyhow::Result<()> {
    // Reserve the entire wire-frame allowance before copying a replay or
    // starting its base64 encoder. The writer allocates only for actual
    // output and releases unused logical quota before the response is queued.
    let mut output = writer.render_service.reserved_control_writer()?;
    let surface = get_surface(mux, surface)?;
    require_pty(&surface)?;
    let (cols, rows, replay) = surface.try_with_terminal(|terminal| {
        terminal
            .vt_replay_bounded(crate::surface::VT_REPLAY_MAX_BYTES)
            .map(|replay| (terminal.cols(), terminal.rows(), replay))
    })??;

    write_vt_state_command_json(
        &mut output,
        id.as_ref(),
        cols,
        rows,
        &replay.self_contained_bytes(),
        &replay.kitty_image_aliases,
        replay.kitty_state,
    )?;
    writer.send_serialized_control(output.finish())?;
    Ok(())
}

pub(super) fn write_vt_state_command_json(
    output: &mut BudgetedJsonWriter,
    id: Option<&Value>,
    cols: u16,
    rows: u16,
    replay: &[u8],
    kitty_image_aliases: &[ghostty_vt::KittyImageAlias],
    kitty_state: KittyReplayState,
) -> std::io::Result<()> {
    output.write_all(b"{")?;
    if let Some(id) = id {
        output.write_all(b"\"id\":")?;
        serde_json::to_writer(&mut *output, id).map_err(json_error_to_io)?;
        output.write_all(b",")?;
    }
    write!(output, "\"ok\":true,\"data\":{{\"cols\":{cols},\"rows\":{rows},\"data\":\"")?;
    {
        let mut encoder = base64::write::EncoderWriter::new(
            &mut *output,
            &base64::engine::general_purpose::STANDARD,
        );
        encoder.write_all(replay)?;
        encoder.finish()?;
    }
    output.write_all(b"\",\"kitty_image_aliases\":")?;
    write_kitty_image_aliases_json(output, kitty_image_aliases)?;
    output.write_all(b",\"kitty_graphics_state\":")?;
    write_kitty_replay_state_json(output, kitty_state)?;
    output.write_all(b"}}")?;
    Ok(())
}

pub(super) fn auth_token(message: &str) -> Option<String> {
    let value: Value = serde_json::from_str(message).ok()?;
    let object = value.as_object()?;
    if object.len() != 1 {
        return None;
    }
    let auth = object.get("auth")?.as_object()?;
    if auth.len() != 1 {
        return None;
    }
    auth.get("token")?.as_str().map(str::to_string)
}

pub(super) fn pairing_request(message: &str) -> bool {
    let Ok(value) = serde_json::from_str::<Value>(message) else { return false };
    let Some(object) = value.as_object() else { return false };
    if object.len() != 1 {
        return false;
    }
    let Some(pair) = object.get("pair").and_then(Value::as_object) else { return false };
    pair.len() == 1 && pair.get("request").and_then(Value::as_bool) == Some(true)
}

pub(super) fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    let mut difference = a.len() ^ b.len();
    let length = a.len().max(b.len());
    for index in 0..length {
        difference |=
            usize::from(a.get(index).copied().unwrap_or(0) ^ b.get(index).copied().unwrap_or(0));
    }
    difference == 0
}

pub(super) fn zeroize_string(value: &mut str) {
    // NUL remains valid UTF-8, so decoded control frames can be cleared in
    // place immediately after dispatch.
    value.zeroize();
}
