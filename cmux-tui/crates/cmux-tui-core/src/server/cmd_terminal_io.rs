//! Terminal input and output command handlers: run, send text or keys,
//! copy, clear history, read scrollback or screen, wait for output, scroll,
//! default colors, image paste and snapshot requests. Each function is one
//! `Command` arm of `handle_command_with_cancellation`.

use crate::Rgb;
use crate::surface::InputReply;

use super::styled_run_json;
use base64::Engine;

use super::ConnectionCancellation;
use super::DeliveryClassifiedError;
use super::MessageWriter;
use super::ProtocolKeyInput;
use super::get_surface;
use super::image_paste;
use super::optional_surface_size;
use super::require_pty;
use super::send_once;
use super::terminal_snapshot;
use crate::Actor;
use crate::DefaultColors;
use crate::Mux;
use crate::PaneId;
use crate::SurfaceId;
use crate::platform;
use crate::stream_interrupt::StreamInterrupt;
use crate::workspace_registry::TerminalLifecycle;
use ghostty_vt::KeyEncoder;
use ghostty_vt::KeyInput;
use ghostty_vt::key_input_from_chord;
use ghostty_vt::rows_to_runs;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;
use std::time::Instant;

#[allow(clippy::too_many_arguments)]
pub(super) fn paste_image(
    mux: &Arc<Mux>,
    client: u64,
    surface: SurfaceId,
    terminal_id: String,
    lease: String,
    upload_id: String,
    op: String,
    mime: Option<String>,
    filename: Option<String>,
    size: Option<usize>,
    offset: Option<usize>,
    data: Option<String>,
) -> anyhow::Result<Value> {
    image_paste::ImagePasteRequest {
        surface,
        terminal_id,
        lease,
        upload_id,
        op,
        mime,
        filename,
        size,
        offset,
        data,
    }
    .handle(mux, client)
}

/// `send-expect-foreground-v1`: `send` takes `expect_foreground`.
pub(super) const SEND_EXPECT_FOREGROUND_CAPABILITY: &str = "send-expect-foreground-v1";

pub(super) const SEND_INPUT_ID_CAPABILITY: &str = "send-input-id-v1";

/// `send-expect-agent-v1`: `send` takes `expect_agent` and `submit`, so a reply typed from
/// somewhere that cannot see the screen (the phone's Feed) reaches only the agent that waits at
/// its prompt, and is submitted by a Return of its own. The PTY writer gives it its own read once
/// the program read the text (`paste_pacing`): sent right behind a paste, an agent TUI took it as
/// part of the paste.
pub(super) const SEND_EXPECT_AGENT_CAPABILITY: &str = "send-expect-agent-v1";

/// `send-typed-submit-v1`: a `send` with `submit` and typed text (no `paste`) writes Return
/// [`TYPED_SUBMIT_GAP`] after the text, in the same request. The phone's composer sends a one-line
/// draft for a full-screen program that way (typed, not pasted: vim takes a bracketed paste as
/// text even in normal mode). It was the text, then Return as a second request 250 ms later from
/// the phone; across a link blip the text arrived and the Return did not (Leo, 2026-11-21: "the
/// text goes through. But then the send doesn't go through"). One keyed request goes once or not
/// at all, and the gap keeps an agent's paste-burst detection (Codex: about 120 ms after a burst
/// of unbracketed characters) from taking the Return for a newline.
pub(super) const SEND_TYPED_SUBMIT_CAPABILITY: &str = "send-typed-submit-v1";

/// How long Return waits after typed text in a `submit` send (`send-typed-submit-v1`): past an
/// agent TUI's paste-burst window, the phone's old typed-Enter delay.
pub(super) const TYPED_SUBMIT_GAP: Duration = Duration::from_millis(250);

/// The wait before a `submit`'s Return: after typed text, [`TYPED_SUBMIT_GAP`]; after a paste
/// (the PTY writer's `paste_pacing` waits for it) or with nothing written, none.
pub(super) fn submit_wait(paste: bool, wrote_text: bool) -> Duration {
    if !paste && wrote_text { TYPED_SUBMIT_GAP } else { Duration::ZERO }
}

/// `send` `expect_agent`: the terminal's agent must wait at its prompt (`idle`, never `working`,
/// `blocked` on an approval or a question, or `done`), in this harness session.
#[derive(serde::Deserialize)]
pub(super) struct ExpectAgent {
    /// The harness's own session id (`list-agents` `agent_session_id`, the `notification`
    /// event's `session`): a restarted agent in the same terminal is another session. Required:
    /// a send without it is refused.
    #[serde(default)]
    pub(super) session: Option<String>,
}

/// The params of `send`.
#[derive(serde::Deserialize)]
pub(super) struct SendParams {
    /// Opaque id of this batch, stable across connections and distinct from the request id.
    #[serde(default)]
    pub(super) input_id: Option<String>,
    /// The terminal surface; or `terminal_id` (exactly one).
    #[serde(default)]
    pub(super) surface: Option<SurfaceId>,
    /// `terminal-input-while-creating-v1`: the host terminal id, also of a terminal still
    /// being created (the input is queued for it, `mux::creating_input`).
    #[serde(default)]
    pub(super) terminal_id: Option<String>,
    #[serde(default)]
    pub(super) text: Option<String>,
    /// Base64-encoded raw bytes, written verbatim to the pty.
    #[serde(default)]
    pub(super) bytes: Option<String>,
    #[serde(default)]
    pub(super) paste: bool,
    /// `send-expect-foreground-v1`: write only while the terminal's foreground executable is
    /// still this one (`process-info`'s `foreground_executable`), checked just before the write.
    #[serde(default)]
    pub(super) expect_foreground: Option<String>,
    /// `send-expect-agent-v1`: write only while the terminal's agent waits at its prompt,
    /// checked just before the write with `expect_foreground`.
    #[serde(default)]
    pub(super) expect_agent: Option<ExpectAgent>,
    /// `send-expect-agent-v1`: Return as its own key right after the text, under the same checks.
    #[serde(default)]
    pub(super) submit: bool,
    /// The app's id of the key press this input carries (`CMUX_TRACE_FLOWS`, trace.py key-press
    /// flows); only recorded, never acted on. An older daemon ignores it.
    #[serde(default)]
    pub(super) flow: Option<u64>,
    /// `send-key-v1`: an id for this input. A `send` whose key the daemon already applied is
    /// answered with the same success reply and writes nothing (`send_once`), so a client that
    /// lost the reply can send it again safely. Applies to `text` and `bytes` alike. An older
    /// daemon ignores it.
    #[serde(default)]
    pub(super) key: Option<String>,
}

/// The terminal a key (`send`, `send-key`) goes to. A client attached to it (the app's terminal view) keeps its handle
/// from the first key on, so the person's typing never waits for the session lock that the lists, snapshots and
/// durable mutations of agents, the CLI and MCP hold (TYPING UNDER LOAD F4: a key waited up to 475 ms there). Anyone
/// else looks it up.
///
/// A key from a client that can type into its terminal (attached, not only through read-only views) is the person's:
/// its connection's threads then run at user-interactive QoS (server/input_qos.rs, TYPING FIX 2 F7). A read-only
/// viewer's keys are automation's and keep the default QoS.
///
/// Also how the write answers on the input lane (R-DAEMON-STATE S1.6b): the person's key returns when the terminal's
/// input port took it ([`InputReply::Accepted`]); anyone else's write answers when the port wrote it, with its error
/// ([`InputReply::Written`]), as the old path answered. Off the lane the write answers after the write either way.
pub(super) fn input_surface(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    id: SurfaceId,
) -> anyhow::Result<(Arc<crate::Surface>, InputReply)> {
    if mux.input_lane.on() {
        // R-DAEMON-STATE stage S1: the session's published routes give the terminal `id` routes to now (a respawn,
        // close or move included) and the client registry's published facts say whether the client types into it.
        // Neither takes a lock, so nothing is kept and nothing has to be invalidated.
        let surface = get_surface(mux, id)?;
        if mux.control_clients().types_into(client, id) {
            writer.input_lane.mark_person_input();
            return Ok((surface, InputReply::Accepted));
        }
        return Ok((surface, InputReply::Written));
    }
    if let Some((surface, can_type)) =
        mux.control_clients().attached_input_surface(client, id, &mux.route_generations)
    {
        if can_type {
            writer.input_lane.mark_person_input();
        }
        return Ok((surface, InputReply::Written));
    }
    let generation = mux.route_generations.of(id);
    let surface = get_surface(mux, id)?;
    if mux.control_clients().remember_attached_input(client, id, &surface, generation) {
        writer.input_lane.mark_person_input();
    }
    Ok((surface, InputReply::Written))
}

pub(super) fn send(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    mut params: SendParams,
) -> anyhow::Result<Value> {
    let Some(key) = params.key.take() else {
        return send_unkeyed(mux, client, writer, params);
    };
    if key.is_empty() || key.len() > send_once::MAX_KEY_LEN {
        return Err(DeliveryClassifiedError::known_not_delivered(anyhow::anyhow!(
            "bad request: key must be 1 to {} bytes",
            send_once::MAX_KEY_LEN
        )));
    }
    let claimed = send_once::sent_keys()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .claim(&key, Instant::now());
    if !claimed {
        // Applied already (the client lost the first reply): the same success, nothing written.
        return Ok(json!({}));
    }
    let result = send_unkeyed(mux, client, writer, params);
    if let Err(error) = &result
        && known_not_delivered(error)
    {
        send_once::sent_keys()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .forget(&key);
    }
    result
}

/// The error says nothing was written (a refused check), so the same key may write later.
fn known_not_delivered(error: &anyhow::Error) -> bool {
    error.downcast_ref::<DeliveryClassifiedError>().is_some_and(|classified| {
        matches!(classified.delivery, super::ResponseErrorDelivery::KnownNotDelivered)
    })
}

fn send_unkeyed(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    params: SendParams,
) -> anyhow::Result<Value> {
    let SendParams {
        input_id,
        surface,
        terminal_id,
        text,
        bytes,
        paste,
        expect_foreground,
        expect_agent,
        submit,
        flow,
        key: _,
    } = params;
    if let Some(id) = &input_id {
        anyhow::ensure!(
            (1..=crate::input_ids::MAX_ID_BYTES).contains(&id.len()),
            "bad request: input_id must be 1 to 128 UTF-8 bytes"
        );
    }
    let surface = match (surface, terminal_id) {
        (Some(surface), None) => surface,
        (None, Some(_)) if expect_foreground.is_some() || expect_agent.is_some() || submit => {
            return Err(DeliveryClassifiedError::known_not_delivered(anyhow::anyhow!(
                "bad request: expect_foreground, expect_agent and submit need surface, not terminal_id"
            )));
        }
        (None, Some(terminal_id)) => {
            return super::creating_input::send_to_terminal(
                mux,
                client,
                writer,
                &terminal_id,
                text,
                bytes,
                paste,
                input_id,
            );
        }
        _ => anyhow::bail!("bad request: send takes exactly one of surface and terminal_id"),
    };
    let (surface, reply) = input_surface(mux, client, writer, surface)?;
    require_pty(&surface)?;
    // Bytes queued for this terminal while it was being created go first.
    mux.wait_for_creating_input_flush(&surface);
    // A reply meant for the program that asked must not reach the shell that took the foreground
    // back after it exited: checked here, right before the write, not a round trip earlier.
    if let Some(expected) = expect_foreground {
        let found = surface.process_id().and_then(platform::foreground_process_name);
        if found.as_deref() != Some(expected.as_str()) {
            return Err(DeliveryClassifiedError::known_not_delivered(anyhow::anyhow!(
                "foreground changed: the expected program no longer runs in the foreground"
            )));
        }
    }
    if let Some(expected) = expect_agent {
        // While the start's roster replay runs in the background, the roster holds older states
        // (an `idle` from before the agent's last prompt) next to the current session id, so the
        // check below could pass for an agent that works or asks. Refused until the replay and its
        // reconcile are done: nothing was written, and the same send succeeds then.
        if mux.agent_roster_settling() {
            return Err(DeliveryClassifiedError::known_not_delivered(anyhow::anyhow!(
                "agent roster replay in progress: agent states are still being restored; retry \
                 the send shortly"
            )));
        }
        // A direct report of this terminal whose journal echo the roster has not folded (being
        // appended, retried after a failed append, or past the roster's cursor), or whose echo was
        // given up: the roster may hold the agent's state from before the report.
        if surface.terminal_public_id().is_some_and(|terminal| mux.agent_report_unsettled(terminal))
        {
            return Err(DeliveryClassifiedError::known_not_delivered(anyhow::anyhow!(
                "agent state not recorded yet: the terminal's last agent report is not in the \
                 agent roster yet; retry the send shortly"
            )));
        }
        // Only this surface's own terminal's record: a surface with no terminal id fails closed
        // (an unfiltered roster would name another terminal's agent).
        let agent = surface.terminal_public_id().cloned().and_then(|terminal| {
            mux.list_agents(Some(surface.id), None)
                .into_iter()
                .find(|record| record.terminal_id == terminal)
        });
        // Idle only: `done` is an agent that ended, whose terminal is back at its shell or exiting.
        // A session is required: without one a restarted agent would pass.
        let waiting = agent.as_ref().is_some_and(|agent| {
            agent.state == crate::AgentState::Idle
                && expected
                    .session
                    .as_deref()
                    .is_some_and(|session| agent.agent_session_id.as_deref() == Some(session))
        });
        if !waiting {
            return Err(DeliveryClassifiedError::known_not_delivered(anyhow::anyhow!(
                "agent not waiting: the terminal's agent is working, asking, or another session"
            )));
        }
    }
    let params = SendParams {
        input_id,
        surface: None,
        terminal_id: None,
        text,
        bytes,
        paste,
        expect_foreground: None,
        expect_agent: None,
        submit,
        flow,
        key: None,
    };
    if let Some(id) = params.input_id.as_deref() {
        let crate::Surface::Pty(pty) = surface.as_ref() else {
            anyhow::bail!("browser surface does not support PTY/VT socket commands");
        };
        if pty.input_ids.run(id, || write_send(&surface, reply, params, true))? {
            return Ok(json!({"duplicate": true}));
        }
    } else {
        write_send(&surface, reply, params, false)?;
    }
    mux.note_terminal_input(&surface, client);
    mux.control_clients().last_inputs.note(surface.id, client);
    Ok(json!({}))
}

fn write_send(
    surface: &crate::Surface,
    reply: InputReply,
    params: SendParams,
    identified: bool,
) -> anyhow::Result<()> {
    let SendParams { text, bytes, paste, submit, flow, .. } = params;
    let bytes = bytes.map(|b64| base64::engine::general_purpose::STANDARD.decode(b64));
    let bytes = match bytes {
        Some(Err(error)) if identified => return Err(error.into()),
        bytes => bytes,
    };
    let mut wrote_prefix = false;
    let write = || -> anyhow::Result<()> {
        if paste {
            let mut payload = text.unwrap_or_default().into_bytes();
            if let Some(raw) = bytes {
                payload.extend(raw?);
            }
            surface.write_paste_replying(&payload, reply)?;
            wrote_prefix = !payload.is_empty();
        } else {
            if let Some(text) = text {
                surface.write_bytes_replying(text.as_bytes(), reply)?;
                wrote_prefix = !text.is_empty();
            }
            if let Some(raw) = bytes {
                let raw = raw?;
                cmux_flow_trace::hop(
                    "daemon.send.write",
                    flow.unwrap_or(0),
                    surface.flow_terminal_id(),
                );
                surface.write_bytes_replying(&raw, reply)?;
                wrote_prefix |= !raw.is_empty();
                cmux_flow_trace::hop(
                    "daemon.send.written",
                    flow.unwrap_or(0),
                    surface.flow_terminal_id(),
                );
            }
        }
        if submit {
            let wrote_text = wrote_prefix;
            let wait = submit_wait(paste, wrote_text);
            if !wait.is_zero() {
                std::thread::sleep(wait);
            }
            surface.write_bytes_replying(b"\r", reply).map_err(|error| {
                if identified {
                    anyhow::Error::from(error).context("submit failed")
                } else {
                    anyhow::anyhow!("submit failed after the text was written: {error}")
                }
            })?;
        }
        Ok(())
    };
    if identified {
        write().map_err(|error| crate::input_ids::write_error(error, wrote_prefix))
    } else {
        write()
    }
}

pub(super) fn read_screen(mux: &Arc<Mux>, surface: SurfaceId) -> anyhow::Result<Value> {
    let surface = get_surface(mux, surface)?;
    require_pty(&surface)?;
    let text = surface.try_with_terminal(|t| t.active_text())??;
    Ok(json!({ "text": text }))
}

pub(super) fn clear_history(
    mux: &Arc<Mux>,
    surface: SurfaceId,
    fallback_key: Option<ProtocolKeyInput>,
) -> anyhow::Result<Value> {
    let surface =
        get_surface(mux, surface).map_err(DeliveryClassifiedError::known_not_delivered)?;
    require_pty(&surface).map_err(DeliveryClassifiedError::known_not_delivered)?;
    let fallback_key = fallback_key
        .map(KeyInput::try_from)
        .transpose()
        .map_err(DeliveryClassifiedError::known_not_delivered)?;
    // Bytes queued for this terminal while it was being created go before the clear or its key.
    mux.wait_for_creating_input_flush(&surface);
    surface
        .clear_history_or_encode_key_classified(fallback_key.as_ref())
        .map_err(DeliveryClassifiedError::from)?;
    Ok(json!({}))
}

pub(super) fn read_scrollback(
    mux: &Arc<Mux>,
    surface: SurfaceId,
    start: u32,
    count: u32,
) -> anyhow::Result<Value> {
    let surface = get_surface(mux, surface)?;
    require_pty(&surface)?;
    let count = u16::try_from(count).map_err(|_| anyhow::anyhow!("count out of range"))?;
    let (start, total, epoch, rows) = surface.try_with_terminal(|term| {
        let total = term.history_rows();
        let start = start.min(total);
        let epoch = term.history_epoch();
        term.styled_history_rows(start, count).map(|rows| (start, total, epoch, rows))
    })??;
    let runs = rows_to_runs(&rows);
    let rows = runs
        .iter()
        .enumerate()
        .map(|(row, runs)| {
            json!({
                "row": row as u16,
                "runs": runs.iter().map(styled_run_json).collect::<Vec<_>>(),
            })
        })
        .collect::<Vec<_>>();
    Ok(json!({ "rows": rows, "start": start, "total": total, "epoch": epoch }))
}

/// Runs on a wait worker (`connection_wait`), not the connection's
/// dispatcher; the connection's cancellation and its writer's close end it.
pub(super) fn wait_for(
    mux: &Arc<Mux>,
    writer: &MessageWriter,
    cancellation: Option<&ConnectionCancellation>,
    surface: SurfaceId,
    pattern: String,
    timeout_ms: u64,
) -> anyhow::Result<Value> {
    let cancelled =
        || cancellation.is_some_and(ConnectionCancellation::is_cancelled) || !writer.is_open();
    if cancelled() {
        anyhow::bail!("connection closed while waiting for pattern");
    }
    let surface = get_surface(mux, surface)?;
    require_pty(&surface)?;
    let regex = crate::wait_pattern::compile(&pattern)
        .map_err(|err| anyhow::anyhow!("bad regex: {err}"))?;
    let start = Instant::now();
    let check = || -> anyhow::Result<Option<String>> {
        let text = surface.try_with_terminal(|t| t.active_text())??;
        Ok(regex.is_match(&text).then_some(text))
    };
    if timeout_ms == 0 {
        if let Some(text) = check()? {
            return Ok(json!({
                "matched": true,
                "text": text,
                "elapsed_ms": start.elapsed().as_millis() as u64,
            }));
        }
        anyhow::bail!("timeout waiting for pattern");
    }
    let deadline = start
        .checked_add(Duration::from_millis(timeout_ms))
        .ok_or_else(|| anyhow::anyhow!("timeout_ms is too large"))?;
    let attach = surface.attach_stream()?;
    // The wait ends on output, the deadline, or the connection
    // closing; it used to wake every 100 ms to check the last.
    let interrupt = StreamInterrupt::new();
    if let Some(cancellation) = cancellation {
        cancellation.register_interrupt(&interrupt);
    }
    writer.register_interrupt(&interrupt);
    attach.stream.wake_on(&interrupt);
    if let Some(text) = check()? {
        return Ok(json!({
            "matched": true,
            "text": text,
            "elapsed_ms": start.elapsed().as_millis() as u64,
        }));
    }
    loop {
        if cancelled() {
            anyhow::bail!("connection closed while waiting for pattern");
        }
        let now = Instant::now();
        if now >= deadline {
            anyhow::bail!("timeout waiting for pattern");
        }
        match attach.stream.recv_interruptible(&interrupt, Some(deadline)) {
            Ok(_) => {
                if let Some(text) = check()? {
                    return Ok(json!({
                        "matched": true,
                        "text": text,
                        "elapsed_ms": start.elapsed().as_millis() as u64,
                    }));
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                if Instant::now() >= deadline {
                    anyhow::bail!("timeout waiting for pattern");
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                anyhow::bail!("timeout waiting for pattern");
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn run(
    mux: &Arc<Mux>,
    actor: Actor,
    argv: Option<Vec<String>>,
    command: Option<String>,
    cwd: Option<String>,
    pane: Option<PaneId>,
    new_workspace: bool,
    key: Option<String>,
    name: Option<String>,
    cols: Option<u16>,
    rows: Option<u16>,
) -> anyhow::Result<Value> {
    if argv.is_some() && command.is_some() {
        anyhow::bail!("argv and command are mutually exclusive");
    }
    let argv = match (argv, command) {
        (Some(argv), None) if !argv.is_empty() => argv,
        (None, Some(command)) if !command.is_empty() => {
            vec![platform::default_shell(), "-lc".to_string(), command]
        }
        _ => anyhow::bail!("argv or command is required"),
    };
    if new_workspace && pane.is_some() {
        anyhow::bail!("pane and new_workspace are mutually exclusive");
    }
    if key.is_some() && !new_workspace {
        anyhow::bail!("key requires new_workspace");
    }
    let result = mux.run_command_result_with_options_as(
        &actor,
        argv,
        crate::mux::RunCommandOptions {
            pane,
            new_workspace,
            workspace_key: key,
            cwd,
            name,
            size: optional_surface_size(cols, rows),
        },
    )?;
    let placement = result.placement;
    let already_exited = result.terminal.lifecycle == TerminalLifecycle::Exited;
    Ok(json!({
        "surface": placement.as_ref().map(|placement| placement.surface),
        "terminal_id": result.terminal.terminal_id,
        "terminal_incarnation": result.terminal.incarnation,
        "pane": placement.as_ref().map(|placement| placement.pane),
        "screen": placement.as_ref().map(|placement| placement.screen),
        "workspace": placement.as_ref().map(|placement| placement.workspace),
        "lifecycle": result.terminal.lifecycle,
        "exit": result.terminal.exit,
        "terminal_revision": result.terminal_revision,
        "already_exited": already_exited,
    }))
}

pub(super) fn send_key(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    surface: SurfaceId,
    keys: Vec<String>,
) -> anyhow::Result<Value> {
    // The same kept terminal and route rules as `send`: a named key takes no session lock (TYPING FIX 2).
    let (surface, reply) = input_surface(mux, client, writer, surface)?;
    require_pty(&surface).map_err(|_| anyhow::anyhow!("surface does not support key input"))?;
    if keys.is_empty() {
        anyhow::bail!("bad request: keys must be non-empty");
    }
    let mut encoder = KeyEncoder::new()?;
    let mut encoded = Vec::new();
    surface.scroll_to_bottom()?;
    surface.try_with_terminal(|term| {
        encoder.sync_from_terminal(term);
        for key in &keys {
            let Some(input) = key_input_from_chord(key) else {
                return Err(anyhow::anyhow!("unknown key {key}"));
            };
            encoder.encode(&input, &mut encoded).map_err(anyhow::Error::from)?;
        }
        Ok::<(), anyhow::Error>(())
    })??;
    mux.wait_for_creating_input_flush(&surface);
    surface.write_bytes_replying(&encoded, reply)?;
    mux.note_terminal_input(&surface, client);
    mux.control_clients().last_inputs.note(surface.id, client);
    Ok(json!({}))
}

pub(super) fn copy(mux: &Arc<Mux>, surface: SurfaceId, mode: String) -> anyhow::Result<Value> {
    let surface = get_surface(mux, surface)?;
    require_pty(&surface)?;
    let text = match mode.as_str() {
        "screen" => surface.try_with_terminal(|t| t.active_text())??,
        "scrollback" => surface.try_with_terminal(|t| t.plain_text())??,
        "selection" => surface.selection_text().ok_or_else(|| anyhow::anyhow!("no selection"))?,
        other => anyhow::bail!("bad mode {other}"),
    };
    Ok(json!({ "text": text, "mode": mode }))
}

#[allow(clippy::too_many_arguments)]
pub(super) fn set_default_colors(
    mux: &Arc<Mux>,
    fg: Option<String>,
    bg: Option<String>,
    cursor: Option<String>,
    selection_bg: Option<String>,
    selection_fg: Option<String>,
    cursor_style: Option<String>,
    cursor_blink: Option<bool>,
    palette: Option<BTreeMap<String, String>>,
    complete: bool,
) -> anyhow::Result<Value> {
    let current = mux.default_colors();
    let base = if complete { DefaultColors::default() } else { current };
    let palette = match palette {
        Some(entries) => {
            let mut palette = [None; 256];
            for (index, value) in entries {
                let index = index
                    .parse::<u8>()
                    .map_err(|_| anyhow::anyhow!("invalid palette index {index}"))?;
                let color = parse_hex_color(&value)?;
                if let Some(slot) = palette.get_mut(usize::from(index)) {
                    *slot = Some(color);
                }
            }
            palette
        }
        None => base.palette,
    };
    let colors = DefaultColors {
        fg: match fg {
            Some(value) => Some(parse_hex_color(&value)?),
            None => base.fg,
        },
        bg: match bg {
            Some(value) => Some(parse_hex_color(&value)?),
            None => base.bg,
        },
        cursor: match cursor {
            Some(value) => Some(parse_hex_color(&value)?),
            None => base.cursor,
        },
        selection_bg: match selection_bg {
            Some(value) => Some(parse_hex_color(&value)?),
            None => base.selection_bg,
        },
        selection_fg: match selection_fg {
            Some(value) => Some(parse_hex_color(&value)?),
            None => base.selection_fg,
        },
        cursor_style: match cursor_style.as_deref() {
            Some("block") => Some(ghostty_vt::CursorShape::Block),
            Some("underline") => Some(ghostty_vt::CursorShape::Underline),
            Some("bar") => Some(ghostty_vt::CursorShape::Bar),
            Some(value) => anyhow::bail!("invalid cursor style {value}"),
            None => base.cursor_style,
        },
        cursor_blink: cursor_blink.or(base.cursor_blink),
        palette,
    };
    mux.set_default_colors(colors);
    Ok(json!({}))
}

pub(super) fn snapshot_request(
    mux: &Arc<Mux>,
    client: u64,
    params: terminal_snapshot::SnapshotRequestParams,
) -> anyhow::Result<Value> {
    terminal_snapshot::handle_request(mux, client, params)
}

pub(super) fn scroll_surface(
    mux: &Arc<Mux>,
    surface: SurfaceId,
    delta: isize,
) -> anyhow::Result<Value> {
    let surface = get_surface(mux, surface)?;
    require_pty(&surface)?;
    mux.scroll_surface_viewport(&surface, delta)?;
    Ok(json!({}))
}

fn parse_hex_color(value: &str) -> anyhow::Result<Rgb> {
    let bad = || anyhow::anyhow!("bad color {value:?} (want \"#rrggbb\")");
    let Some(bytes) = value.as_bytes().strip_prefix(b"#").filter(|bytes| bytes.len() == 6) else {
        return Err(bad());
    };
    let nibble = |b: u8| -> anyhow::Result<u8> {
        match b {
            b'0'..=b'9' => Ok(b - b'0'),
            b'a'..=b'f' => Ok(b - b'a' + 10),
            b'A'..=b'F' => Ok(b - b'A' + 10),
            _ => anyhow::bail!("bad color {value:?} (want \"#rrggbb\")"),
        }
    };
    let hex = |idx: usize| -> anyhow::Result<u8> {
        let (Some(&high), Some(&low)) = (bytes.get(idx), bytes.get(idx + 1)) else {
            return Err(bad());
        };
        Ok((nibble(high)? << 4) | nibble(low)?)
    };
    Ok(Rgb { r: hex(0)?, g: hex(2)?, b: hex(4)? })
}
