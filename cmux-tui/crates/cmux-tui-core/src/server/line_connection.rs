//! The JSON-lines connection loop shared by the local socket and the remote
//! entry: one message per line, every line seen by the connection's
//! admission before anything parses or dispatches it.

use super::*;

pub(super) fn handle_connection_with_permit(
    mux: Arc<Mux>,
    stream: Box<dyn transport::Stream>,
    render_service: Arc<RenderService>,
    connection_permit: Option<ConnectionPermit>,
) {
    serve_line_connection(
        mux,
        stream,
        render_service,
        connection_permit,
        ClientTransport::Unix,
        &admission::LocalAdmission,
    );
}

/// The daemon end of a line connection, read only once the socket says a
/// read will not block ([`transport::Stream::wait_readable`]).
pub(super) struct LineSocket {
    stream: Box<dyn transport::Stream>,
    /// What the waits keep between reads (a kqueue on macOS), closed with
    /// the reader.
    waiter: transport::ReadWaiter,
}

impl LineSocket {
    pub(super) fn new(stream: Box<dyn transport::Stream>) -> Self {
        Self { stream, waiter: transport::ReadWaiter::new() }
    }

    pub(super) fn stream(&self) -> &dyn transport::Stream {
        &*self.stream
    }
}

impl Read for LineSocket {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        self.stream.wait_readable(&mut self.waiter)?;
        self.stream.read(buffer)
    }
}

/// One JSON line per message. `admission` sees every line before anything
/// parses or dispatches it, and may answer it instead (the remote entry).
pub(super) fn serve_line_connection(
    mux: Arc<Mux>,
    stream: Box<dyn transport::Stream>,
    render_service: Arc<RenderService>,
    connection_permit: Option<ConnectionPermit>,
    transport: ClientTransport,
    admission: &dyn admission::LineAdmission,
) {
    let Ok(mut write_half) = stream.try_clone_box() else { return };
    let Ok(control) = write_half.try_clone_box() else { return };
    // Every descriptor of the daemon's end: `stream` (this reader),
    // `write_half` (the writer thread) and `control` (the sink, for a kick).
    // All three close before this returns, also while a clone of `writer`
    // lives on elsewhere: a peer blocked in a read sees the end only then.
    let control = SinkControl::unix(control);
    // Set when the connection went to a new owner (server/takeover.rs): the
    // socket is theirs now, so nothing here shuts it down.
    let handed_away = Arc::new(AtomicBool::new(false));
    let writer_keeps_socket = handed_away.clone();
    if write_half.set_write_timeout(Some(STREAM_WRITE_TIMEOUT)).is_err() {
        return;
    }
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new_with_render_service(
        QueuedSink { outbound: outbound.clone(), control: Some(control.clone()) },
        render_service,
    );
    if let Some(permit) = &connection_permit {
        writer.long.attach(permit);
    }
    let writer_outbound = outbound;
    let writer_close = writer.clone();
    let Ok(writer_thread) =
        std::thread::Builder::new().name("mux-line-out".into()).spawn(move || {
            while let Some(item) = writer_outbound.recv() {
                writer_close.input_lane.raise_this_thread_if_marked();
                input_qos::note_thread_qos("mux-line-out");
                if write_line_outbound_item(&mut *write_half, item).is_err() {
                    writer_outbound.close();
                    if !writer_keeps_socket.load(Ordering::Acquire) {
                        let _ = write_half.shutdown(Shutdown::Both);
                    }
                    break;
                }
            }
            writer_close.close();
            if !writer_keeps_socket.load(Ordering::Acquire) {
                let _ = write_half.shutdown(Shutdown::Both);
            }
        })
    else {
        writer.close();
        control.close();
        return;
    };
    let peer_key = stream.peer_process_key();
    let peer_token = stream.peer_token();
    // Before it registers, so the orphan exit never sees the owner's own
    // plugin as a client (orphan_shutdown.rs).
    let owner_plugin = orphan_shutdown::is_owner_plugin_peer(&mux, peer_key.as_deref());
    let client = mux.control_clients().register_classified(transport, writer.clone(), owner_plugin);
    let peer_kind = origin_gate::set_peer_identity_at_accept(&mux, client, peer_key, peer_token);
    // The connection is accepted: counted under what the daemon knows of its peer now
    // (`server-stats` section `commands`); `set-client-info` can say more later.
    writer.kind.registered(
        mux.connection_stats().commands(),
        match transport {
            _ if owner_plugin => crate::diagnostics::ClientKind::Plugin,
            ClientTransport::Remote => crate::diagnostics::ClientKind::Remote,
            ClientTransport::WebSocket => crate::diagnostics::ClientKind::WebSocket,
            ClientTransport::Unix => peer_kind,
        },
    );
    if !admission.registered(&mux, client) {
        // Refused before its first frame (the remote entry's revocation
        // limits): nothing is read or dispatched.
        disconnect_client(&mux, client, false);
        let _ = writer_thread.join();
        control.close();
        return;
    }
    // Until its first request a local connection may go to a new owner
    // (server/takeover.rs `first_line`).
    // Its first request is served here: say when its answer is queued.
    #[cfg(unix)]
    let mut takeover_asked = false;
    #[cfg(unix)]
    let mut takeover_fresh = matches!(transport, ClientTransport::Unix)
        && takeover::fresh(&mux, client, stream.raw_fd());
    let mut hello = client_hello::HelloGate::new(transport);
    let surface_scheduler = Arc::new(ConnectionSurfaceScheduler::new_inner(
        mux.surface_operation_admission.clone(),
        connection_permit.clone(),
    ));
    let mut reader = BufReader::new(LineSocket::new(stream));
    let mut drain_accepted = true;
    #[cfg(unix)]
    let mut first_line_done = false;
    loop {
        let mut line = String::new();
        // read_line includes the trailing LF. Read one byte beyond the largest
        // valid payload plus its delimiter so an oversized payload is visible.
        let read = match reader.by_ref().take((MAX_JSON_LINE_BYTES + 2) as u64).read_line(&mut line)
        {
            Ok(read) => read,
            Err(_) => {
                drain_accepted = false;
                break;
            }
        };
        if read == 0 {
            break;
        }
        if json_line_payload_len(&line) > MAX_JSON_LINE_BYTES {
            drain_accepted = false;
            break;
        }
        if line.trim().is_empty() {
            zeroize_string(&mut line);
            // A blank line is a line too: a proxy's bind must be the very first.
            #[cfg(unix)]
            if !first_line_done {
                first_line_done = true;
                mux.control_clients().agent_sessions.first_line_done(client);
            }
            continue;
        }
        #[cfg(unix)]
        if std::mem::take(&mut takeover_fresh) {
            let mut read = line.as_bytes().to_vec();
            read.extend_from_slice(reader.buffer());
            let handed =
                takeover::first_line(&mux, client, reader.get_ref().stream(), &read, || {
                    handed_away.store(true, Ordering::Release);
                    control.release();
                });
            read.fill(0);
            takeover_asked = !handed;
            if handed {
                zeroize_string(&mut line);
                let _ = surface_scheduler.close_and_wait(CONNECTION_SURFACE_SHUTDOWN_TIMEOUT);
                mux.control_clients().git_lane.abandon(client);
                disconnect_client(&mux, client, false);
                let _ = writer_thread.join();
                takeover::forget(&mux, client);
                drop(connection_permit);
                return;
            }
        }
        // A projection's dial carried here by the Cloud carrier: the rest of the stream is its
        // manifest and the Mac's answers, raw (fs_wire.rs `serve_local_projection`).
        #[cfg(unix)]
        if matches!(transport, ClientTransport::Unix)
            && crate::projection::frame_command(&line).is_some()
        {
            let leftover = reader.buffer().to_vec();
            let socket = reader.into_inner();
            fs_wire::serve_local_projection(&mux, client, line.trim_end(), leftover, socket.stream);
            let _ = surface_scheduler.close_and_wait(CONNECTION_SURFACE_SHUTDOWN_TIMEOUT);
            mux.control_clients().git_lane.abandon(client);
            disconnect_client(&mux, client, false);
            let _ = writer_thread.join();
            control.close();
            #[cfg(unix)]
            takeover::forget(&mux, client);
            drop(connection_permit);
            return;
        }
        // A forwarded loopback connection of the session host's tunnel (loopback_splice.rs):
        // its answer, then the connection's bytes, raw.
        #[cfg(unix)]
        if matches!(transport, ClientTransport::Unix)
            && loopback_forward::splice::frame_command(&line).is_some()
        {
            let leftover = reader.buffer().to_vec();
            let socket = reader.into_inner();
            // A splice can live long: it answers no takeover question, so a takeover never
            // waits for it (and the asked set does not keep one id per forwarded connection).
            takeover::forget(&mux, client);
            loopback_forward::splice::serve(&mux, client, line.trim_end(), leftover, socket.stream);
            let _ = surface_scheduler.close_and_wait(CONNECTION_SURFACE_SHUTDOWN_TIMEOUT);
            mux.control_clients().git_lane.abandon(client);
            disconnect_client(&mux, client, false);
            let _ = writer_thread.join();
            control.close();
            drop(connection_permit);
            return;
        }
        // A live folder sync's dial (fs_wire.rs `serve_local_sync_live`): its answer, then the
        // cmux-live-sync frames both ways, raw.
        #[cfg(unix)]
        if matches!(transport, ClientTransport::Unix)
            && crate::live_sync::frame_command(&line).is_some()
        {
            let leftover = reader.buffer().to_vec();
            let socket = reader.into_inner();
            fs_wire::serve_local_sync_live(&mux, client, line.trim_end(), leftover, socket.stream);
            let _ = surface_scheduler.close_and_wait(CONNECTION_SURFACE_SHUTDOWN_TIMEOUT);
            mux.control_clients().git_lane.abandon(client);
            disconnect_client(&mux, client, false);
            let _ = writer_thread.join();
            control.close();
            #[cfg(unix)]
            takeover::forget(&mux, client);
            drop(connection_permit);
            return;
        }
        writer.input_lane.raise_this_thread_if_marked();
        input_qos::note_thread_qos("mux-conn");
        let keep_open = match admission.refusal(&line) {
            Some(refusal) => {
                // A refused line still counts as a line: the window closes.
                hello.close();
                writer.send_control(&refusal).is_ok()
            }
            None => {
                let peer = || {
                    let stream = reader.get_ref().stream();
                    client_hello::Peer {
                        key: stream.peer_process_key(),
                        token: stream.peer_token(),
                    }
                };
                // A handler that panics on this reader ends the connection
                // through the normal close below (its registration, writer
                // and queued requests go) instead of unwinding past it.
                let handled =
                    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        match hello.observe(&mux, client, &line, peer) {
                            Some(reply) => writer.send_control(&reply).is_ok(),
                            None => {
                                #[cfg(test)]
                                connection_scheduler::panic_seam::check(
                                    &mux,
                                    client,
                                    connection_scheduler::panic_seam::Site::Reader,
                                );
                                handle_connection_frame(
                                    &mux,
                                    client,
                                    transport,
                                    &line,
                                    &writer,
                                    &surface_scheduler,
                                )
                            }
                        }
                    }));
                handled.unwrap_or_else(|_| {
                    eprintln!(
                        "cmux-tui: a request on connection {client} panicked; closing the \
                         connection"
                    );
                    false
                })
            }
        };
        zeroize_string(&mut line);
        #[cfg(unix)]
        if std::mem::take(&mut takeover_asked) {
            takeover::answered(&mux, client);
        }
        // A host proxy binds a teammate only on its first line (agent_session_proxy.rs).
        #[cfg(unix)]
        if !first_line_done {
            first_line_done = true;
            mux.control_clients().agent_sessions.first_line_done(client);
        }
        if !keep_open {
            drain_accepted = false;
            break;
        }
    }
    if drain_accepted {
        surface_scheduler.finish_and_wait();
        // A client that only ended its writes still reads: the git requests
        // it sent answer before it closes. One that closed its whole end reads
        // nothing, so nothing waits for it (server/git_lane.rs). Asked once.
        if !reader.get_ref().stream().peer_gone() {
            git_lane::GitLane::drain(&mux, client, &writer);
        }
    } else {
        let _ = surface_scheduler.close_and_wait(CONNECTION_SURFACE_SHUTDOWN_TIMEOUT);
    }
    // Nobody reads a reply now: the reads that still wait start no git.
    mux.control_clients().git_lane.abandon(client);
    disconnect_client(&mux, client, false);
    let _ = writer_thread.join();
    control.close();
    #[cfg(unix)]
    takeover::forget(&mux, client);
    drop(connection_permit);
}

#[cfg(all(test, target_os = "macos"))]
#[path = "line_connection_close_tests.rs"]
mod close_tests;

#[cfg(all(test, unix))]
#[path = "line_connection_read_tests.rs"]
mod read_tests;
