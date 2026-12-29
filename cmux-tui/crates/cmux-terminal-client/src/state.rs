//! `ClientState`: the terminal client's decoded screen, its frame handling and its diagnostics.

use super::*;
use cmux_terminal_host_protocol::terminal_host_protocol::{
    HEADER_LEN, PROTOCOL_VERSION, input_frame_header,
};

/// Bytes of a `cmux.protocol/2` request id or idempotency key.
pub(super) fn random_token() -> Result<String, String> {
    const HEX: [u8; 16] = *b"0123456789abcdef";
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|error| error.to_string())?;
    let mut out = String::with_capacity(32);
    for byte in bytes {
        if let Some(&hi) = HEX.get(usize::from(byte >> 4)) {
            out.push(char::from(hi));
        }
        if let Some(&lo) = HEX.get(usize::from(byte & 0x0f)) {
            out.push(char::from(lo));
        }
    }
    Ok(out)
}

pub(super) fn lock_unpoisoned<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Encodes a zero-sequence, zero-request-id frame (`Input` or `Paste`) directly
/// into one contiguous wire buffer, avoiding the intermediate `Frame` payload copy.
pub(super) fn encode_direct_frame(kind: MessageKind, payload: &[u8]) -> Option<Bytes> {
    if payload.len() > MAX_FRAME_PAYLOAD {
        return None;
    }
    let payload_len = u32::try_from(payload.len()).ok()?;
    let header = input_frame_header(PROTOCOL_VERSION, kind, payload_len);
    let mut encoded = Vec::with_capacity(HEADER_LEN.saturating_add(payload.len()));
    encoded.extend_from_slice(&header);
    encoded.extend_from_slice(payload);
    Some(Bytes::from(encoded))
}

impl ClientState {
    pub(super) fn new(
        provider: String,
        path: String,
        generation: u64,
        terminal_id: TerminalPublicId,
    ) -> Result<Self, String> {
        Ok(Self {
            raw_mode: false,
            terminal: None,
            key_encoder: KeyEncoder::new().map_err(|error| error.to_string())?,
            key_buf: Vec::new(),
            render: RenderState::new().map_err(|error| error.to_string())?,
            frame_text: String::new(),
            frame_rows: Vec::new(),
            frame_dirty_rows: Vec::new(),
            diagnostics_buf: Vec::new(),
            render_dirty: false,
            status: "bootstrap".into(),
            transport_provider: provider,
            transport_path: path,
            generation,
            terminal_id,
            snapshot_boundary: 0,
            snapshot_applied: false,
            snapshot_bytes: 0,
            bootstrap_frames: 0,
            bootstrap_committed: false,
            ready: false,
            exited: false,
            raw_bytes: 0,
            raw_frames: 0,
            local_parser_cursor: 0,
            source_cursor: 0,
            resync_count: 0,
            expected_sequence: None,
            cols: 0,
            rows: 0,
            cell_pixels: (8, 16),
            resize_delivery: None,
            resize_acknowledgement: None,
        })
    }

    pub(super) fn prepare_handshake(
        &mut self,
        terminal_id: TerminalPublicId,
    ) -> Result<(), String> {
        self.terminal = None;
        self.render = RenderState::new().map_err(|error| error.to_string())?;
        self.render_dirty = false;
        self.status = "resyncing".into();
        self.terminal_id = terminal_id;
        self.snapshot_boundary = 0;
        self.snapshot_applied = false;
        self.snapshot_bytes = 0;
        self.bootstrap_frames = 0;
        self.bootstrap_committed = false;
        self.ready = false;
        self.exited = false;
        self.expected_sequence = None;
        self.cols = 0;
        self.rows = 0;
        self.cell_pixels = (8, 16);
        self.resize_acknowledgement = None;
        Ok(())
    }

    pub(super) fn encode_key_frame(
        &mut self,
        chord: &str,
        repeat: bool,
    ) -> Result<Option<Bytes>, String> {
        let mut input = key_input_from_chord(chord)
            .ok_or_else(|| format!("unsupported terminal key chord: {chord}"))?;
        if repeat {
            input.action = Some(KeyAction::Repeat);
        }
        let terminal = self
            .terminal
            .as_ref()
            .ok_or_else(|| "terminal keyboard state is not ready".to_string())?;
        self.key_encoder.sync_from_terminal(terminal);
        self.key_buf.clear();
        self.key_encoder.encode(&input, &mut self.key_buf).map_err(|error| error.to_string())?;
        if self.key_buf.is_empty() {
            return Ok(None);
        }
        encode_direct_frame(MessageKind::Input, &self.key_buf)
            .map(Some)
            .ok_or_else(|| "encoded key payload exceeds frame limit".to_string())
    }

    pub(super) fn apply(
        &mut self,
        frame: Frame,
    ) -> Result<(FrameEffect, Option<RawEvent>), String> {
        let mut event = None;
        let effect = match frame.kind {
            MessageKind::Snapshot => {
                let snapshot = decode_base_snapshot_payload(&frame.payload)
                    .map_err(|error| error.to_string())?;
                let terminal = if self.raw_mode {
                    event = Some(RawEvent::Snapshot {
                        cols: snapshot.cols,
                        rows: snapshot.rows,
                        replay: snapshot.replay,
                    });
                    None
                } else {
                    let mut terminal =
                        Terminal::new(snapshot.cols, snapshot.rows, 100_000, Callbacks::default())
                            .map_err(|error| error.to_string())?;
                    terminal
                        .resize(
                            snapshot.cols,
                            snapshot.rows,
                            u32::from(snapshot.cell_pixels.0),
                            u32::from(snapshot.cell_pixels.1),
                        )
                        .map_err(|error| error.to_string())?;
                    terminal
                        .apply_vt_replay_parts(
                            &snapshot.replay,
                            &snapshot.kitty_image_aliases,
                            snapshot.kitty_state,
                        )
                        .map_err(|error| error.to_string())?;
                    Some(terminal)
                };
                self.cols = snapshot.cols;
                self.rows = snapshot.rows;
                self.cell_pixels = snapshot.cell_pixels;
                self.snapshot_boundary = frame.sequence;
                self.snapshot_bytes = frame.payload.len() as u64;
                self.bootstrap_frames = 1;
                self.local_parser_cursor = frame.sequence;
                self.source_cursor = frame.sequence;
                self.expected_sequence = frame.sequence.checked_add(1);
                self.terminal = terminal;
                self.snapshot_applied = true;
                self.status = "snapshot".into();
                self.render_dirty = true;
                FrameEffect::Continue
            }
            MessageKind::Colors
                if self.snapshot_applied && frame.sequence == self.snapshot_boundary =>
            {
                let colors = decode_terminal_color_overrides(&frame.payload)
                    .map_err(|error| error.to_string())?;
                // In raw mode the embedding renderer owns palette state; the
                // application colors arrive again inside the replay bytes.
                if !self.raw_mode {
                    apply_terminal_color_overrides(
                        self.terminal
                            .as_mut()
                            .ok_or_else(|| "Colors arrived before snapshot".to_string())?,
                        &colors,
                    );
                }
                self.bootstrap_frames = self.bootstrap_frames.saturating_add(1);
                self.render_dirty = true;
                FrameEffect::Continue
            }
            MessageKind::Ready
                if self.snapshot_applied && frame.sequence == self.snapshot_boundary =>
            {
                self.ready = true;
                self.bootstrap_committed = true;
                self.status = "live".into();
                self.bootstrap_frames = self.bootstrap_frames.saturating_add(1);
                FrameEffect::Continue
            }
            MessageKind::Output => {
                self.require_sequence(frame.sequence)?;
                let payload_len = frame.payload.len() as u64;
                if self.raw_mode {
                    if !self.snapshot_applied {
                        return Err("output arrived before snapshot".into());
                    }
                    event = Some(RawEvent::Output(Bytes::from(frame.payload)));
                } else {
                    let terminal = self
                        .terminal
                        .as_mut()
                        .ok_or_else(|| "output arrived before snapshot".to_string())?;
                    terminal.vt_write(&frame.payload);
                }
                self.raw_bytes = self.raw_bytes.saturating_add(payload_len);
                self.raw_frames = self.raw_frames.saturating_add(1);
                self.local_parser_cursor = frame.sequence;
                self.render_dirty = true;
                FrameEffect::Continue
            }
            MessageKind::Resized if matches!(frame.payload.len(), 4 | 8) => {
                self.require_sequence(frame.sequence)?;
                let (cols, rows, cell_pixels) = match *frame.payload.as_slice() {
                    [c0, c1, r0, r1] => (
                        u16::from_le_bytes([c0, c1]).max(1),
                        u16::from_le_bytes([r0, r1]).max(1),
                        self.cell_pixels,
                    ),
                    [c0, c1, r0, r1, px0, px1, py0, py1] => (
                        u16::from_le_bytes([c0, c1]).max(1),
                        u16::from_le_bytes([r0, r1]).max(1),
                        (
                            u16::from_le_bytes([px0, px1]).max(1),
                            u16::from_le_bytes([py0, py1]).max(1),
                        ),
                    ),
                    _ => return Err("Resized payload must be 4 or 8 bytes".into()),
                };
                if self.raw_mode {
                    if !self.snapshot_applied {
                        return Err("resize arrived before snapshot".into());
                    }
                    event = Some(RawEvent::Resized { cols, rows });
                } else {
                    self.terminal
                        .as_mut()
                        .ok_or_else(|| "resize arrived before snapshot".to_string())?
                        .resize(cols, rows, u32::from(cell_pixels.0), u32::from(cell_pixels.1))
                        .map_err(|error| error.to_string())?;
                }
                self.cols = cols;
                self.rows = rows;
                self.cell_pixels = cell_pixels;
                self.local_parser_cursor = frame.sequence;
                self.render_dirty = true;
                FrameEffect::Continue
            }
            MessageKind::Exit => {
                self.require_sequence(frame.sequence)?;
                self.local_parser_cursor = frame.sequence;
                self.ready = false;
                self.exited = true;
                self.status = "exited".into();
                if self.raw_mode {
                    event = Some(RawEvent::Exit);
                }
                FrameEffect::Stop
            }
            MessageKind::ResyncRequired => {
                self.source_cursor = frame.sequence;
                self.resync_count = self.resync_count.saturating_add(1);
                self.status = "resync-required".into();
                FrameEffect::Restart
            }
            // Targeted resize acknowledgements are outside the source
            // sequence and carry no render state.
            MessageKind::ResizeAck if frame.sequence == 0 => {
                if frame.request_id == 0 {
                    return Err("ResizeAck request ID is zero".into());
                }
                let &[c0, c1, r0, r1, f0, f1, f2, f3] = frame.payload.as_slice() else {
                    return Err("ResizeAck payload must be 8 bytes".into());
                };
                let cols = u16::from_le_bytes([c0, c1]).max(1);
                let rows = u16::from_le_bytes([r0, r1]).max(1);
                let flags = u32::from_le_bytes([f0, f1, f2, f3]);
                if flags & !RESIZE_ACK_CANONICAL_CHANGED != 0 {
                    return Err(format!("ResizeAck has unknown flags 0x{flags:08x}"));
                }
                let acknowledgement = ResizeAcknowledgement {
                    request_id: frame.request_id,
                    cols,
                    rows,
                    canonical_changed: flags & RESIZE_ACK_CANONICAL_CHANGED != 0,
                };
                self.resize_acknowledgement = Some(acknowledgement);
                if let Some(delivery) = &self.resize_delivery {
                    delivery.acknowledge(frame.request_id);
                }
                FrameEffect::Continue
            }
            other => return Err(format!("unexpected smart terminal frame {other:?}")),
        };
        Ok((effect, event))
    }

    pub(super) fn require_sequence(&mut self, sequence: u64) -> Result<(), String> {
        let expected = self
            .expected_sequence
            .ok_or_else(|| "live frame arrived before snapshot".to_string())?;
        if sequence != expected {
            return Err(format!("terminal sequence gap: expected {expected}, received {sequence}"));
        }
        self.expected_sequence = sequence.checked_add(1);
        self.source_cursor = sequence;
        Ok(())
    }

    pub(super) fn materialize_frame(&mut self) -> Result<(), String> {
        // Raw mode has no local parser; the embedding renderer holds the
        // screen, so there is nothing to materialize.
        if self.raw_mode {
            return Ok(());
        }
        // Snapshot and Colors are one bootstrap transaction. Do not expose
        // their renderable result until the host commits the same boundary
        // with Ready.
        if !self.bootstrap_committed || !self.render_dirty {
            return Ok(());
        }
        let terminal =
            self.terminal.as_mut().ok_or_else(|| "terminal is not initialized".to_string())?;
        self.render.update(terminal).map_err(|error| error.to_string())?;
        let frame = self.render.build_frame().map_err(|error| error.to_string())?;
        let styled_rows = frame.styled_rows();
        self.frame_text.clear();
        let estimated = styled_rows.len().saturating_mul(usize::from(self.cols).saturating_add(1));
        if self.frame_text.capacity() < estimated {
            self.frame_text.reserve(estimated.saturating_sub(self.frame_text.capacity()));
        }
        if self.frame_rows.len() > styled_rows.len() {
            self.frame_rows.truncate(styled_rows.len());
        } else if self.frame_rows.len() < styled_rows.len() {
            self.frame_rows.resize_with(styled_rows.len(), String::new);
        }
        // The UI polls at a bounded cadence. Only the visible viewport is
        // materialized here; raw transport frames never trigger a grid walk,
        // and history remains local in libghostty for a later paged API.
        for (rendered, row) in self.frame_rows.iter_mut().zip(styled_rows.iter()) {
            rendered.clear();
            append_row(rendered, row);
            self.frame_text.push_str(rendered);
        }
        self.frame_dirty_rows = frame.dirty_rows;
        self.render_dirty = false;
        Ok(())
    }

    pub(super) fn diagnostics_str(&mut self) -> &str {
        self.diagnostics_buf.clear();
        let written = serde_json::to_writer(
            &mut self.diagnostics_buf,
            &Diagnostics {
                carrier: &self.transport_provider,
                path: &self.transport_path,
                generation: self.generation,
                terminal: self.terminal_id.as_str(),
                service: "terminal-bytes-v1",
                status: &self.status,
                snapshot_boundary: self.snapshot_boundary,
                snapshot_bytes: self.snapshot_bytes,
                bootstrap_frames: self.bootstrap_frames,
                ready: self.ready,
                raw_bytes: self.raw_bytes,
                raw_frames: self.raw_frames,
                local_parser_cursor: self.local_parser_cursor,
                source_cursor: self.source_cursor,
                resync_count: self.resync_count,
                server_snapshot_rpc_count: 0,
                cols: self.cols,
                rows: self.rows,
            },
        );
        if written.is_ok()
            && let Ok(text) = std::str::from_utf8(&self.diagnostics_buf)
        {
            return text;
        }
        "{\"status\":\"diagnostics-error\"}"
    }
}

pub(super) fn append_row(output: &mut String, row: &[ghostty_vt::Cell]) {
    let active_len = row
        .iter()
        .rposition(|cell| {
            !matches!(cell.width, CellWidth::SpacerTail)
                && !cell.text.is_empty()
                && !cell.text.as_bytes().iter().all(|&b| b == b' ')
        })
        .map_or(0, |idx| idx.saturating_add(1));
    if let Some(active) = row.get(..active_len) {
        for cell in active {
            match cell.width {
                CellWidth::SpacerTail => {}
                _ if cell.text.is_empty() => output.push(' '),
                _ => output.push_str(&cell.text),
            }
        }
    }
    let trimmed = output.trim_end_matches(' ').len();
    output.truncate(trimmed);
    output.push('\n');
}

#[cfg(test)]
mod tests {
    use super::*;
    use cmux_remote::observability::{TransportPathKind, TransportPathSnapshot, TransportSnapshot};
    use ghostty_vt::{Cell, ColorSpec};

    fn make_cell(text: &str, width: CellWidth) -> Cell {
        Cell {
            text: text.into(),
            width,
            fg: ColorSpec::Default,
            bg: ColorSpec::Default,
            resolved_fg: None,
            resolved_bg: None,
            bold: false,
            faint: false,
            italic: false,
            underline: false,
            underline_style: None,
            strikethrough: false,
            inverse: false,
            blink: false,
            invisible: false,
        }
    }

    fn reference_append_row(output: &mut String, row: &[Cell]) {
        for cell in row {
            match cell.width {
                CellWidth::SpacerTail => {}
                _ if cell.text.is_empty() => output.push(' '),
                _ => output.push_str(&cell.text),
            }
        }
        while output.ends_with(' ') {
            output.pop();
        }
        output.push('\n');
    }

    #[test]
    fn append_row_matches_reference_across_trailing_blanks_and_wide_cells() {
        let cases: Vec<Vec<Cell>> = vec![
            vec![],
            vec![make_cell("", CellWidth::Narrow); 80],
            vec![make_cell(" ", CellWidth::Narrow), make_cell("  ", CellWidth::Narrow)],
            vec![
                make_cell("hi", CellWidth::Narrow),
                make_cell("", CellWidth::Narrow),
                make_cell("中", CellWidth::Wide),
                make_cell("", CellWidth::SpacerTail),
                make_cell("x ", CellWidth::Narrow),
                make_cell("", CellWidth::Narrow),
                make_cell(" ", CellWidth::Narrow),
            ],
            vec![
                make_cell("", CellWidth::Narrow),
                make_cell("a", CellWidth::Narrow),
                make_cell("", CellWidth::SpacerTail),
                make_cell("", CellWidth::Narrow),
                make_cell("b  ", CellWidth::Narrow),
            ],
        ];
        for row in &cases {
            let mut expected = String::new();
            let mut actual = String::new();
            reference_append_row(&mut expected, row);
            append_row(&mut actual, row);
            assert_eq!(actual, expected);
        }
    }

    #[test]
    fn encode_direct_frame_matches_encode_frame_wire_bytes() {
        for kind in [MessageKind::Input, MessageKind::Paste] {
            for payload in [b"".as_slice(), b"a", b"\x1b[A", b"hello world\r\n"] {
                let expected = encode_frame(&Frame::new(kind, payload.to_vec())).unwrap();
                let actual = encode_direct_frame(kind, payload).unwrap();
                assert_eq!(actual.as_ref(), expected.as_slice());
            }
        }
        let oversized = vec![0u8; MAX_FRAME_PAYLOAD + 1];
        assert!(encode_direct_frame(MessageKind::Input, &oversized).is_none());
    }

    #[test]
    fn diagnostics_str_reuses_buffer_and_escapes_json() {
        let mut state =
            ClientState::new("iroh".into(), "direct".into(), 42, TerminalPublicId::unattached())
                .unwrap();
        state.status = "write: \"broken\"\nline".into();
        let first = state.diagnostics_str().to_owned();
        let cap_after_first = state.diagnostics_buf.capacity();
        let parsed: Value = serde_json::from_str(&first).unwrap();
        assert_eq!(parsed["carrier"], "iroh");
        assert_eq!(parsed["path"], "direct");
        assert_eq!(parsed["generation"], 42);
        assert_eq!(parsed["status"], "write: \"broken\"\nline");
        state.raw_frames = 9;
        let second = state.diagnostics_str().to_owned();
        assert_eq!(state.diagnostics_buf.capacity(), cap_after_first);
        let parsed2: Value = serde_json::from_str(&second).unwrap();
        assert_eq!(parsed2["raw_frames"], 9);
    }

    #[test]
    fn transport_path_label_and_random_token_and_copy_utf8_parity() {
        for (kind, label) in [
            (TransportPathKind::Local, "local"),
            (TransportPathKind::Direct, "direct"),
            (TransportPathKind::Relay, "relay"),
            (TransportPathKind::Unknown, "unknown"),
        ] {
            let snap = TransportSnapshot {
                provider: "p".into(),
                route: "fallback".into(),
                selected_path: Some(TransportPathSnapshot {
                    kind,
                    remote: None,
                    rtt_micros: None,
                    outer: None,
                }),
            };
            assert_eq!(transport_path_label(&snap), label);
        }
        let fallback = TransportSnapshot {
            provider: "p".into(),
            route: "ws://127.0.0.1:9".into(),
            selected_path: None,
        };
        assert_eq!(transport_path_label(&fallback), "ws://127.0.0.1:9");

        let token = random_token().unwrap();
        assert_eq!(token.len(), 32);
        assert!(token.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));

        let mut buf = [0u8; 5];
        let required = copy_utf8("a中b", buf.as_mut_ptr().cast(), buf.len());
        assert_eq!(required, "a中b".len());
        // capacity 5 -> max 4 bytes -> "a中" is 1+3=4 bytes (exact UTF-8 boundary) + NUL
        assert_eq!(&buf[..4], "a中".as_bytes());
        assert_eq!(buf[4], 0);
        // capacity 4 -> max 3 bytes -> must back off before 3-byte '中', leaving "a" + NUL
        let mut small = [0xffu8; 4];
        copy_utf8("a中b", small.as_mut_ptr().cast(), small.len());
        assert_eq!(&small[..2], b"a\0");
    }

    #[test]
    fn resolve_iroh_route_keeps_first_param_and_strips_query() {
        let (url, routing) = resolve_iroh_route(
            "iroh://node123?relay=https://r1&relay_url=https://r2&direct=1.2.3.4:5",
        )
        .unwrap();
        assert_eq!(url.as_str(), "iroh://node123");
        assert_eq!(routing.get(ROUTING_NODE_ID).map(String::as_str), Some("node123"));
        assert_eq!(routing.get(ROUTING_RELAY_URL).map(String::as_str), Some("https://r1"));
        assert_eq!(routing.get(ROUTING_DIRECT_ADDRS).map(String::as_str), Some("1.2.3.4:5"));
    }

    #[test]
    fn materialize_frame_reuses_row_buffers_across_updates_and_resizes() {
        let mut state =
            ClientState::new("direct".into(), "local".into(), 1, TerminalPublicId::unattached())
                .unwrap();
        let mut term = Terminal::new(20, 4, 1_000, Callbacks::default()).unwrap();
        term.vt_write(b"hello world\r\nsecond line");
        state.terminal = Some(term);
        state.cols = 20;
        state.rows = 4;
        state.bootstrap_committed = true;
        state.render_dirty = true;
        state.materialize_frame().unwrap();
        assert_eq!(state.frame_rows.len(), 4);
        assert_eq!(state.frame_rows[0], "hello world\n");
        assert_eq!(state.frame_rows[1], "second line\n");
        assert_eq!(state.frame_text, "hello world\nsecond line\n\n\n");
        let text_cap = state.frame_text.capacity();
        let row0_ptr = state.frame_rows[0].as_ptr();

        state.terminal.as_mut().unwrap().vt_write(b"!");
        state.render_dirty = true;
        state.materialize_frame().unwrap();
        assert_eq!(state.frame_rows[1], "second line!\n");
        assert_eq!(state.frame_text.capacity(), text_cap);
        assert_eq!(state.frame_rows[0].as_ptr(), row0_ptr);

        // Shrink rows and verify truncation
        state.terminal.as_mut().unwrap().resize(20, 2, 8, 16).unwrap();
        state.rows = 2;
        state.render_dirty = true;
        state.materialize_frame().unwrap();
        assert_eq!(state.frame_rows.len(), 2);
    }

    #[test]
    fn raw_mode_output_and_resized_and_resize_ack_apply_without_indexing() {
        let mut state =
            ClientState::new("direct".into(), "local".into(), 1, TerminalPublicId::unattached())
                .unwrap();
        state.raw_mode = true;
        state.snapshot_applied = true;
        state.expected_sequence = Some(1);

        let mut out_frame = Frame::new(MessageKind::Output, b"abc123".to_vec());
        out_frame.sequence = 1;
        let (effect, event) = state.apply(out_frame).unwrap();
        assert_eq!(effect, FrameEffect::Continue);
        match event {
            Some(RawEvent::Output(bytes)) => assert_eq!(bytes.as_ref(), b"abc123"),
            other => panic!("unexpected event: {other:?}"),
        }

        let mut resize_payload = Vec::with_capacity(8);
        resize_payload.extend_from_slice(&120u16.to_le_bytes());
        resize_payload.extend_from_slice(&40u16.to_le_bytes());
        resize_payload.extend_from_slice(&9u16.to_le_bytes());
        resize_payload.extend_from_slice(&18u16.to_le_bytes());
        let mut resized = Frame::new(MessageKind::Resized, resize_payload);
        resized.sequence = 2;
        let (effect, event) = state.apply(resized).unwrap();
        assert_eq!(effect, FrameEffect::Continue);
        assert_eq!(state.cols, 120);
        assert_eq!(state.rows, 40);
        assert_eq!(state.cell_pixels, (9, 18));
        assert!(matches!(event, Some(RawEvent::Resized { cols: 120, rows: 40 })));

        let mut ack_payload = Vec::with_capacity(8);
        ack_payload.extend_from_slice(&120u16.to_le_bytes());
        ack_payload.extend_from_slice(&40u16.to_le_bytes());
        ack_payload.extend_from_slice(&RESIZE_ACK_CANONICAL_CHANGED.to_le_bytes());
        let mut ack = Frame::new(MessageKind::ResizeAck, ack_payload);
        ack.request_id = 77;
        let (effect, _) = state.apply(ack).unwrap();
        assert_eq!(effect, FrameEffect::Continue);
        let stored = state.resize_acknowledgement.unwrap();
        assert_eq!(stored.request_id, 77);
        assert_eq!(stored.cols, 120);
        assert_eq!(stored.rows, 40);
        assert!(stored.canonical_changed);
    }
}
