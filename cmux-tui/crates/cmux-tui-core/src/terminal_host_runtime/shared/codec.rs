//! Wire codecs of the terminal-host protocol that do not touch the OS:
//! snapshot, resize and kitty-graphics payloads, hex helpers, and the
//! length-prefixed payload reader and writers. Moved from `mod unix`
//! (cx-ko2e table A) so the Windows host can share them.

use std::io::Read;

use cmux_pty::PtyOpenError;
use cmux_terminal_host_protocol::snapshot_wire::{
    BaseSnapshotRef, DEFAULT_CELL_PIXELS, decode_base_snapshot_prefix, encode_base_snapshot_into,
};
pub(crate) use cmux_terminal_host_protocol::snapshot_wire::{
    PayloadDecoder, decode_kitty_graphics_limits, decode_kitty_image_aliases,
    decode_kitty_replay_state, encode_kitty_graphics_limits, encode_kitty_image_aliases,
    encode_kitty_replay_state, put_blob, put_bytes, put_optional_string, put_string,
};
use ghostty_vt::CursorShape;

use super::super::*;

pub(crate) fn encode_snapshot(snapshot: &HostSnapshot) -> anyhow::Result<Vec<u8>> {
    encode_snapshot_for_version(snapshot, PROTOCOL_VERSION, false)
}

pub(crate) fn encode_snapshot_for_version(
    snapshot: &HostSnapshot,
    protocol_version: u16,
    include_terminal_metadata: bool,
) -> anyhow::Result<Vec<u8>> {
    if !(LEGACY_PROTOCOL_VERSION..=PROTOCOL_VERSION).contains(&protocol_version) {
        anyhow::bail!("unsupported terminal-host snapshot protocol {protocol_version}");
    }
    if include_terminal_metadata && protocol_version < TERMINAL_METADATA_PROTOCOL_VERSION {
        anyhow::bail!("terminal metadata requires the snapshot protocol that carries it");
    }
    if snapshot.osc_progress.chars().count() > crate::terminal_metadata::MAX_PROGRESS_CHARS
        || snapshot.osc_progress.chars().any(char::is_control)
    {
        anyhow::bail!("terminal-host OSC progress is out of range");
    }
    let mut output = Vec::new();
    encode_base_snapshot_into(
        &mut output,
        &BaseSnapshotRef {
            cols: snapshot.cols,
            rows: snapshot.rows,
            cell_pixels: snapshot.cell_pixels,
            replay: &snapshot.replay,
            kitty_image_aliases: &snapshot.kitty_image_aliases,
            kitty_state: snapshot.kitty_state,
            pid: snapshot.pid,
            command: &snapshot.command,
            cwd: snapshot.cwd.as_deref(),
        },
    )?;
    if include_terminal_metadata {
        put_string(&mut output, &snapshot.osc_progress)?;
    }
    // Like the records, only when the client negotiated it.
    if let Some(activity) = &snapshot.shell_activity {
        if !include_terminal_metadata {
            anyhow::bail!("shell activity requires the terminal metadata tail");
        }
        put_shell_activity(&mut output, activity);
    }
    // The host sets the records only when the client negotiated them.
    if let Some(program_status) = &snapshot.program_status {
        if !include_terminal_metadata {
            anyhow::bail!("program status requires the terminal metadata tail");
        }
        let mut tail = Vec::new();
        super::program_status_codec::put_program_status(&mut tail, program_status)?;
        // Records a program can fill must never cost the attach: past the
        // frame budget the daemon gets none.
        if output.len() + tail.len() > MAX_FRAME_PAYLOAD {
            tail.clear();
            super::program_status_codec::put_program_status(
                &mut tail,
                &ProgramStatusSnapshot { records: Vec::new(), next_seq: program_status.next_seq },
            )?;
        }
        output.extend_from_slice(&tail);
    }
    if output.len() > MAX_FRAME_PAYLOAD {
        anyhow::bail!("terminal-host snapshot payload is too large");
    }
    Ok(output)
}

/// Encode the version-current snapshot payload used by native smart
/// renderer clients. Keeping this paired with the public decoder prevents
/// client fixtures and adapters from reproducing a stale wire schema.
pub fn encode_host_snapshot_payload(snapshot: &HostSnapshot) -> anyhow::Result<Vec<u8>> {
    encode_snapshot(snapshot)
}

#[cfg(test)]
pub(crate) fn decode_snapshot(payload: &[u8]) -> anyhow::Result<HostSnapshot> {
    decode_snapshot_for_version(payload, PROTOCOL_VERSION, false)
}

pub fn decode_host_snapshot_payload(payload: &[u8]) -> anyhow::Result<HostSnapshot> {
    decode_snapshot_for_version(payload, PROTOCOL_VERSION, false)
}

pub(crate) fn decode_snapshot_for_version(
    payload: &[u8],
    protocol_version: u16,
    include_terminal_metadata: bool,
) -> anyhow::Result<HostSnapshot> {
    decode_snapshot_with_program_status(
        payload,
        protocol_version,
        include_terminal_metadata,
        false,
        false,
    )
}

/// `decode_snapshot_for_version` that also reads the OSC 133 shell state
/// when `FLAG_SHELL_ACTIVITY` was negotiated, and the OSC 7501 records when
/// `FLAG_PROGRAM_STATUS` was.
pub(crate) fn decode_snapshot_with_program_status(
    payload: &[u8],
    protocol_version: u16,
    include_terminal_metadata: bool,
    include_shell_activity: bool,
    include_program_status: bool,
) -> anyhow::Result<HostSnapshot> {
    if include_program_status && !include_terminal_metadata {
        anyhow::bail!("program status requires the terminal metadata tail");
    }
    if include_shell_activity && !include_terminal_metadata {
        anyhow::bail!("shell activity requires the terminal metadata tail");
    }
    if !(LEGACY_PROTOCOL_VERSION..=PROTOCOL_VERSION).contains(&protocol_version) {
        anyhow::bail!("unsupported terminal-host snapshot protocol {protocol_version}");
    }
    if include_terminal_metadata && protocol_version < TERMINAL_METADATA_PROTOCOL_VERSION {
        anyhow::bail!("terminal metadata requires the snapshot protocol that carries it");
    }
    let mut decoder = PayloadDecoder::new(payload);
    let base = decode_base_snapshot_prefix(&mut decoder, protocol_version)?;
    let osc_progress = if include_terminal_metadata {
        if !decoder.has_remaining() {
            anyhow::bail!("terminal-host snapshot omitted negotiated metadata");
        }
        let value = decoder.string()?;
        if value.chars().count() > crate::terminal_metadata::MAX_PROGRESS_CHARS
            || value.chars().any(char::is_control)
        {
            anyhow::bail!("terminal-host OSC progress is out of range");
        }
        value
    } else {
        String::new()
    };
    let shell_activity =
        if include_shell_activity { Some(decode_shell_activity(&mut decoder)?) } else { None };
    let program_status = if include_program_status {
        Some(super::program_status_codec::program_status(&mut decoder)?)
    } else {
        None
    };
    decoder.finish()?;
    Ok(HostSnapshot {
        cols: base.cols,
        rows: base.rows,
        cell_pixels: base.cell_pixels,
        replay: base.replay,
        kitty_image_aliases: base.kitty_image_aliases,
        kitty_state: base.kitty_state,
        sequence_boundary: 0,
        colors: TerminalColorOverrides::default(),
        pid: base.pid,
        command: base.command,
        cwd: base.cwd,
        osc_progress,
        program_status,
        shell_activity,
    })
}

const SHELL_BUSY: u8 = 1 << 0;
const SHELL_INTERACTIVE: u8 = 1 << 1;
const SHELL_LINE_MODES_ARMED: u8 = 1 << 2;
const SHELL_PROMPT: u8 = 1 << 3;

/// The `FLAG_SHELL_ACTIVITY` tail: a flags byte, then the command's start
/// (Unix ms) when `SHELL_BUSY` is set and the prompt's when `SHELL_PROMPT`
/// is. Unix ms, not an `Instant`, so the time means the same to the daemon.
fn put_shell_activity(output: &mut Vec<u8>, activity: &ShellActivitySnapshot) {
    let mut flags = 0;
    if activity.busy_since_ms.is_some() {
        flags |= SHELL_BUSY;
        if activity.interactive {
            flags |= SHELL_INTERACTIVE;
        }
        if activity.line_modes_armed {
            flags |= SHELL_LINE_MODES_ARMED;
        }
    }
    if activity.prompt_since_ms.is_some() {
        flags |= SHELL_PROMPT;
    }
    output.push(flags);
    for since in [activity.busy_since_ms, activity.prompt_since_ms].into_iter().flatten() {
        output.extend_from_slice(&since.to_le_bytes());
    }
}

fn decode_shell_activity(
    decoder: &mut PayloadDecoder<'_>,
) -> anyhow::Result<ShellActivitySnapshot> {
    let flags = decoder.u8()?;
    if flags & !(SHELL_BUSY | SHELL_INTERACTIVE | SHELL_LINE_MODES_ARMED | SHELL_PROMPT) != 0
        || (flags & SHELL_BUSY == 0 && flags & (SHELL_INTERACTIVE | SHELL_LINE_MODES_ARMED) != 0)
    {
        anyhow::bail!("terminal-host shell activity is invalid");
    }
    let busy_since_ms = if flags & SHELL_BUSY != 0 { Some(decoder.u64()?) } else { None };
    let prompt_since_ms = if flags & SHELL_PROMPT != 0 { Some(decoder.u64()?) } else { None };
    Ok(ShellActivitySnapshot {
        busy_since_ms,
        interactive: flags & SHELL_INTERACTIVE != 0,
        line_modes_armed: flags & SHELL_LINE_MODES_ARMED != 0,
        prompt_since_ms,
    })
}

/// The Kitty limits a smart host's `ResyncRequired` carries when a quota
/// change evicted nothing (nx-scale 1b); `None` for an empty or attach-gap
/// payload, which still requires a reconnect.
pub(crate) fn decode_resync_kitty_graphics_limits(payload: &[u8]) -> Option<KittyGraphicsLimits> {
    if payload.len() != KITTY_GRAPHICS_LIMITS_ENCODED_LEN {
        return None;
    }
    let mut decoder = PayloadDecoder::new(payload);
    let limits = decode_kitty_graphics_limits(&mut decoder).ok()?;
    decoder.finish().ok()?;
    Some(limits)
}

pub(crate) fn encode_resize(
    cols: u16,
    rows: u16,
    replay: &[u8],
    kitty_image_aliases: &[KittyImageAlias],
    cell_pixels: (u16, u16),
    kitty_state: KittyReplayState,
) -> anyhow::Result<Vec<u8>> {
    let (cols, rows) = normalize_terminal_geometry(cols, rows)?;
    kitty_state
        .validate_for_replay(replay.len())
        .map_err(|_| anyhow::anyhow!("terminal-host Kitty replay offset is invalid"))?;
    let cell_pixels = (cell_pixels.0.max(1), cell_pixels.1.max(1));
    if replay.len() > crate::surface::VT_REPLAY_MAX_BYTES {
        anyhow::bail!("terminal-host resize replay is too large");
    }
    let replay_len = u32::try_from(replay.len())
        .map_err(|_| anyhow::anyhow!("terminal-host resize replay exceeds u32"))?;
    let mut output = Vec::with_capacity(
        8 + replay.len()
            + KITTY_IMAGE_ALIAS_COUNT_LEN
            + kitty_image_aliases.len() * KITTY_IMAGE_ALIAS_ENCODED_LEN
            + CELL_PIXEL_SIZE_ENCODED_LEN
            + KITTY_REPLAY_STATE_ENCODED_LEN,
    );
    output.extend_from_slice(&cols.to_le_bytes());
    output.extend_from_slice(&rows.to_le_bytes());
    output.extend_from_slice(&replay_len.to_le_bytes());
    output.extend_from_slice(replay);
    encode_kitty_image_aliases(&mut output, kitty_image_aliases)?;
    output.extend_from_slice(&cell_pixels.0.to_le_bytes());
    output.extend_from_slice(&cell_pixels.1.to_le_bytes());
    encode_kitty_replay_state(&mut output, kitty_state)?;
    if output.len() > MAX_FRAME_PAYLOAD {
        anyhow::bail!("terminal-host resize payload is too large");
    }
    Ok(output)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DecodedHostResize {
    pub cols: u16,
    pub rows: u16,
    pub cell_pixels: (u16, u16),
    pub replay: Vec<u8>,
    pub kitty_image_aliases: Vec<KittyImageAlias>,
    pub kitty_state: KittyReplayState,
}

#[cfg(test)]
pub(crate) fn decode_host_resize_payload(payload: &[u8]) -> anyhow::Result<DecodedHostResize> {
    decode_host_resize_payload_for_version(payload, PROTOCOL_VERSION)
}

pub(crate) fn decode_host_resize_payload_for_version(
    payload: &[u8],
    protocol_version: u16,
) -> anyhow::Result<DecodedHostResize> {
    if !(LEGACY_PROTOCOL_VERSION..=PROTOCOL_VERSION).contains(&protocol_version) {
        anyhow::bail!("unsupported terminal-host resize protocol {protocol_version}");
    }
    let mut decoder = PayloadDecoder::new(payload);
    let (cols, rows) = normalize_terminal_geometry(decoder.u16()?, decoder.u16()?)?;
    let replay = decoder.bytes_with_limit(crate::surface::VT_REPLAY_MAX_BYTES)?.to_vec();
    let kitty_image_aliases =
        if protocol_version >= 2 { decode_kitty_image_aliases(&mut decoder)? } else { Vec::new() };
    let cell_pixels = if protocol_version >= 2 {
        (decoder.u16()?.max(1), decoder.u16()?.max(1))
    } else {
        DEFAULT_CELL_PIXELS
    };
    let kitty_state = if protocol_version >= 3 {
        decode_kitty_replay_state(&mut decoder)?
            .validate_for_replay(replay.len())
            .map_err(|_| anyhow::anyhow!("terminal-host Kitty replay offset is invalid"))?
    } else {
        KittyReplayState::disabled()
    };
    decoder.finish()?;
    Ok(DecodedHostResize { cols, rows, cell_pixels, replay, kitty_image_aliases, kitty_state })
}

pub(crate) fn encode_resize_ack(cols: u16, rows: u16, canonical_changed: bool) -> Vec<u8> {
    let mut output = Vec::with_capacity(8);
    output.extend_from_slice(&cols.to_le_bytes());
    output.extend_from_slice(&rows.to_le_bytes());
    output.extend_from_slice(
        &(if canonical_changed { RESIZE_ACK_CANONICAL_CHANGED } else { 0 }).to_le_bytes(),
    );
    output
}

pub(crate) fn protocol_io_error(
    error: crate::terminal_host_protocol::ProtocolError,
) -> std::io::Error {
    match error {
        crate::terminal_host_protocol::ProtocolError::Io(error) => error,
        other => std::io::Error::new(std::io::ErrorKind::InvalidData, other),
    }
}

pub(crate) fn stable_token(value: &str) -> String {
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    for byte in value.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100_0000_01b3);
    }
    format!("{hash:016x}")
}

pub(crate) fn constant_time_equal(left: &[u8], right: &[u8]) -> bool {
    if left.len() != right.len() {
        return false;
    }
    let mut difference = 0u8;
    for (left, right) in left.iter().zip(right) {
        difference |= left ^ right;
    }
    difference == 0
}

pub(crate) fn encode_hex(bytes: &[u8]) -> String {
    let mut output = String::with_capacity(bytes.len().saturating_mul(2));
    for byte in bytes {
        for nibble in [byte >> 4, byte & 0x0f] {
            output.push(char::from_digit(u32::from(nibble), 16).unwrap_or('0'));
        }
    }
    output
}

pub(crate) fn decode_hex_array<const N: usize>(text: &str) -> anyhow::Result<[u8; N]> {
    if text.len() != N.saturating_mul(2) {
        anyhow::bail!("terminal-host identity has the wrong length");
    }
    let not_hex = || anyhow::anyhow!("terminal-host identity is not hexadecimal");
    let mut bytes = [0u8; N];
    for (byte, pair) in bytes.iter_mut().zip(text.as_bytes().chunks_exact(2)) {
        let pair = std::str::from_utf8(pair).map_err(|_| not_hex())?;
        *byte = u8::from_str_radix(pair, 16).map_err(|_| not_hex())?;
    }
    Ok(bytes)
}

pub(crate) fn decode_lower_hex_array<const N: usize>(
    text: &str,
    field: &str,
) -> anyhow::Result<[u8; N]> {
    if !text.bytes().all(|byte| byte.is_ascii_digit() || matches!(byte, b'a'..=b'f')) {
        anyhow::bail!("terminal-host {field} is not canonical lowercase hexadecimal");
    }
    decode_hex_array(text)
}

#[derive(Debug)]
pub(crate) struct HostLaunch {
    pub(crate) endpoint: String,
    pub(crate) record_path: String,
    pub(crate) term: String,
    pub(crate) cols: u16,
    pub(crate) rows: u16,
    pub(crate) cell_pixels: (u16, u16),
    pub(crate) scrollback: usize,
    pub(crate) cwd: Option<String>,
    pub(crate) command: Vec<String>,
    pub(crate) extra_env: Vec<(String, String)>,
    pub(crate) default_colors: DefaultColors,
    pub(crate) kitty_graphics_limits: KittyGraphicsLimits,
    /// VT replay applied to the host's parser before the child's first
    /// byte (cx-6so.49 L2 respawn); an optional trailing blob.
    pub(crate) seed: Vec<u8>,
    /// The workspace the host's first record names (its recovery mirror),
    /// so the daemon does not rewrite the record after launch
    /// (new-terminal-100x); optional, after the seed. Empty: none yet.
    pub(crate) workspace_key: String,
}

impl HostLaunch {
    /// The scrollback a host keeps: only what its bounded replay
    /// (`VT_REPLAY_MAX_BYTES`, sent on daemon adopt and reconnect) can carry.
    /// The replay budgets 32 bytes a cell and Ghostty stores about 8 for plain
    /// text, so past the replay budget this keeps some 4x the rows a replay
    /// sends; pages dense with unique styles, graphemes or hyperlinks store
    /// more per cell, and a restart then restores fewer rows. The daemon's
    /// terminal holds the full scrollback every client reads; with a limit
    /// raised past the replay budget, a second full copy here would cost the
    /// whole limit again per busy terminal. At the 10 MB default both hold the same.
    pub(crate) fn host_scrollback(daemon_scrollback: usize) -> usize {
        daemon_scrollback.min(crate::surface::VT_REPLAY_MAX_BYTES)
    }

    /// The TERM the child runs with: the caller's environment is applied
    /// after `term`, so its last TERM wins (the NEXT app sends xterm-ghostty).
    pub(crate) fn child_term(&self) -> &str {
        self.extra_env
            .iter()
            .rev()
            .find_map(|(key, value)| (key == "TERM").then_some(value.as_str()))
            .unwrap_or(&self.term)
    }
}

impl HostLaunch {
    pub(crate) fn encode(&self) -> anyhow::Result<Vec<u8>> {
        if self.command.is_empty() || self.command.len() > MAX_ARGV {
            anyhow::bail!("terminal-host command count is out of range");
        }
        if self.extra_env.len() > MAX_ENV {
            anyhow::bail!("terminal-host environment count is out of range");
        }
        let (cols, rows) = normalize_terminal_geometry(self.cols, self.rows)?;
        let cell_pixels = (self.cell_pixels.0.max(1), self.cell_pixels.1.max(1));
        let mut output = Vec::new();
        put_string(&mut output, &self.endpoint)?;
        put_string(&mut output, &self.record_path)?;
        put_string(&mut output, &self.term)?;
        output.extend_from_slice(&cols.to_le_bytes());
        output.extend_from_slice(&rows.to_le_bytes());
        output.extend_from_slice(
            &u32::try_from(self.scrollback)
                .map_err(|_| anyhow::anyhow!("terminal-host scrollback is too large"))?
                .to_le_bytes(),
        );
        put_optional_string(&mut output, self.cwd.as_deref())?;
        output.extend_from_slice(&(self.command.len() as u16).to_le_bytes());
        for argument in &self.command {
            put_string(&mut output, argument)?;
        }
        output.extend_from_slice(&(self.extra_env.len() as u16).to_le_bytes());
        for (key, value) in &self.extra_env {
            put_string(&mut output, key)?;
            put_string(&mut output, value)?;
        }
        encode_default_colors(&mut output, self.default_colors);
        output.extend_from_slice(&cell_pixels.0.to_le_bytes());
        output.extend_from_slice(&cell_pixels.1.to_le_bytes());
        encode_kitty_graphics_limits(&mut output, self.kitty_graphics_limits)?;
        if output.len() > MAX_LAUNCH_PAYLOAD {
            anyhow::bail!("terminal-host launch payload is too large");
        }
        if !self.seed.is_empty() || !self.workspace_key.is_empty() {
            put_blob(&mut output, &self.seed)?;
        }
        if !self.workspace_key.is_empty() {
            put_string(&mut output, &self.workspace_key)?;
        }
        Ok(output)
    }

    pub(crate) fn decode(payload: &[u8]) -> anyhow::Result<Self> {
        let mut decoder = PayloadDecoder::new(payload);
        let endpoint = decoder.string()?;
        let record_path = decoder.string()?;
        let term = decoder.string()?;
        let (cols, rows) = normalize_terminal_geometry(decoder.u16()?, decoder.u16()?)?;
        let scrollback = decoder.u32()? as usize;
        let cwd = decoder.optional_string()?;
        let argc = decoder.u16()? as usize;
        if argc == 0 || argc > MAX_ARGV {
            anyhow::bail!("terminal-host command count is out of range");
        }
        let mut command = Vec::with_capacity(argc);
        for _ in 0..argc {
            command.push(decoder.string()?);
        }
        let envc = decoder.u16()? as usize;
        if envc > MAX_ENV {
            anyhow::bail!("terminal-host environment count is out of range");
        }
        let mut extra_env = Vec::with_capacity(envc);
        for _ in 0..envc {
            extra_env.push((decoder.string()?, decoder.string()?));
        }
        let default_colors = decode_default_colors(&mut decoder)?;
        let cell_pixels = (decoder.u16()?.max(1), decoder.u16()?.max(1));
        let kitty_graphics_limits = decode_kitty_graphics_limits(&mut decoder)?;
        anyhow::ensure!(decoder.offset <= MAX_LAUNCH_PAYLOAD, "launch is too large");
        let seed = if decoder.has_remaining() { decoder.blob()?.to_vec() } else { Vec::new() };
        let workspace_key = if decoder.has_remaining() { decoder.string()? } else { String::new() };
        decoder.finish()?;
        Ok(Self {
            endpoint,
            record_path,
            term,
            cols,
            rows,
            cell_pixels,
            scrollback,
            cwd,
            command,
            extra_env,
            default_colors,
            kitty_graphics_limits,
            seed,
            workspace_key,
        })
    }
}

pub(crate) fn encode_default_colors(output: &mut Vec<u8>, colors: DefaultColors) {
    let mut flags = 0u8;
    flags |= colors.fg.is_some() as u8;
    flags |= (colors.bg.is_some() as u8) << 1;
    flags |= (colors.cursor.is_some() as u8) << 2;
    flags |= (colors.cursor_style.is_some() as u8) << 3;
    flags |= (colors.cursor_blink.is_some() as u8) << 4;
    flags |= (colors.selection_bg.is_some() as u8) << 5;
    flags |= (colors.selection_fg.is_some() as u8) << 6;
    output.push(flags);
    for color in [colors.fg, colors.bg, colors.cursor, colors.selection_bg, colors.selection_fg]
        .into_iter()
        .flatten()
    {
        output.extend_from_slice(&[color.r, color.g, color.b]);
    }
    if let Some(style) = colors.cursor_style {
        output.push(match style {
            CursorShape::Block => 1,
            CursorShape::BlockHollow => 2,
            CursorShape::Bar => 3,
            CursorShape::Underline => 4,
        });
    }
    if let Some(blink) = colors.cursor_blink {
        output.push(blink as u8);
    }
    let palette_count = colors.palette.iter().filter(|color| color.is_some()).count() as u16;
    output.extend_from_slice(&palette_count.to_le_bytes());
    for (index, color) in colors.palette.iter().enumerate() {
        if let Some(color) = color {
            output.extend_from_slice(&[index as u8, color.r, color.g, color.b]);
        }
    }
}

pub(crate) fn decode_default_colors(
    decoder: &mut PayloadDecoder<'_>,
) -> anyhow::Result<DefaultColors> {
    let flags = decoder.u8()?;
    if flags & !0b111_1111 != 0 {
        anyhow::bail!("terminal-host default-color flags are out of range");
    }
    let fg = if flags & 1 != 0 { Some(decoder.rgb()?) } else { None };
    let bg = if flags & 2 != 0 { Some(decoder.rgb()?) } else { None };
    let cursor = if flags & 4 != 0 { Some(decoder.rgb()?) } else { None };
    let selection_bg = if flags & 32 != 0 { Some(decoder.rgb()?) } else { None };
    let selection_fg = if flags & 64 != 0 { Some(decoder.rgb()?) } else { None };
    let cursor_style = if flags & 8 != 0 {
        Some(match decoder.u8()? {
            1 => CursorShape::Block,
            2 => CursorShape::BlockHollow,
            3 => CursorShape::Bar,
            4 => CursorShape::Underline,
            _ => anyhow::bail!("terminal-host default cursor style is out of range"),
        })
    } else {
        None
    };
    let cursor_blink = if flags & 16 != 0 {
        Some(match decoder.u8()? {
            0 => false,
            1 => true,
            _ => anyhow::bail!("terminal-host default cursor blink is out of range"),
        })
    } else {
        None
    };
    let palette_count = decoder.u16()? as usize;
    if palette_count > 256 {
        anyhow::bail!("terminal-host default palette count is out of range");
    }
    let mut palette = [None; 256];
    for _ in 0..palette_count {
        let index = usize::from(decoder.u8()?);
        let Some(slot) = palette.get_mut(index) else {
            anyhow::bail!("terminal-host default palette index is out of range");
        };
        if slot.is_some() {
            anyhow::bail!("duplicate terminal-host default palette index");
        }
        *slot = Some(decoder.rgb()?);
    }
    Ok(DefaultColors {
        fg,
        bg,
        cursor,
        selection_bg,
        selection_fg,
        cursor_style,
        cursor_blink,
        palette,
    })
}

pub(crate) fn encode_default_colors_payload(colors: DefaultColors) -> Vec<u8> {
    let mut payload = Vec::new();
    encode_default_colors(&mut payload, colors);
    payload
}

pub(crate) fn decode_default_colors_payload(payload: &[u8]) -> anyhow::Result<DefaultColors> {
    let mut decoder = PayloadDecoder::new(payload);
    let colors = decode_default_colors(&mut decoder)?;
    decoder.finish()?;
    Ok(colors)
}

pub(crate) fn clear_history_ack_status(result: Result<(), ClearHistoryFailure>) -> u8 {
    match result {
        Ok(()) => CLEAR_HISTORY_ACK_OK,
        Err(failure) if failure.delivery() == ClearHistoryDelivery::Ambiguous => {
            CLEAR_HISTORY_ACK_AMBIGUOUS
        }
        Err(failure) => match failure.error().to_string().as_str() {
            CLEAR_HISTORY_PRESERVATION_ERROR => CLEAR_HISTORY_ACK_PRESERVATION_FAILED,
            CLEAR_HISTORY_STREAM_TIMEOUT_ERROR => CLEAR_HISTORY_ACK_STREAM_TIMEOUT,
            CLEAR_HISTORY_FALLBACK_UNREPRESENTABLE_ERROR => {
                CLEAR_HISTORY_ACK_FALLBACK_UNREPRESENTABLE
            }
            CLEAR_HISTORY_FALLBACK_WRITE_TIMEOUT_ERROR => CLEAR_HISTORY_ACK_FALLBACK_WRITE_TIMEOUT,
            _ => CLEAR_HISTORY_ACK_KNOWN_NOT_DELIVERED,
        },
    }
}

pub(crate) fn clear_history_ack_failure(status: u8) -> Option<ClearHistoryFailure> {
    let (delivery, message) = match status {
        CLEAR_HISTORY_ACK_PRESERVATION_FAILED => {
            (ClearHistoryDelivery::KnownNotDelivered, CLEAR_HISTORY_PRESERVATION_ERROR)
        }
        CLEAR_HISTORY_ACK_STREAM_TIMEOUT => {
            (ClearHistoryDelivery::KnownNotDelivered, CLEAR_HISTORY_STREAM_TIMEOUT_ERROR)
        }
        CLEAR_HISTORY_ACK_FALLBACK_UNREPRESENTABLE => {
            (ClearHistoryDelivery::KnownNotDelivered, CLEAR_HISTORY_FALLBACK_UNREPRESENTABLE_ERROR)
        }
        CLEAR_HISTORY_ACK_FALLBACK_WRITE_TIMEOUT => {
            (ClearHistoryDelivery::KnownNotDelivered, CLEAR_HISTORY_FALLBACK_WRITE_TIMEOUT_ERROR)
        }
        CLEAR_HISTORY_ACK_KNOWN_NOT_DELIVERED => (
            ClearHistoryDelivery::KnownNotDelivered,
            "terminal host rejected clear-history before execution",
        ),
        CLEAR_HISTORY_ACK_AMBIGUOUS => (
            ClearHistoryDelivery::Ambiguous,
            "terminal host may have partially applied clear-history",
        ),
        _ => return None,
    };
    let error = anyhow::anyhow!(message);
    Some(match delivery {
        ClearHistoryDelivery::KnownNotDelivered => ClearHistoryFailure::known_not_delivered(error),
        ClearHistoryDelivery::Ambiguous => ClearHistoryFailure::ambiguous(error),
    })
}

pub(crate) fn host_launch_failure(error: &anyhow::Error) -> HostLaunchFailure {
    let kind = if error.chain().any(|cause| {
        cause.downcast_ref::<PtyOpenError>().is_some_and(PtyOpenError::is_capacity_exhausted)
    }) {
        HostLaunchFailureKind::PtyCapacityExhausted
    } else {
        HostLaunchFailureKind::LaunchFailed
    };
    HostLaunchFailure::bounded(kind, format!("terminal launch failed: {error:#}"))
}

pub(crate) fn read_required_frame(reader: &mut impl Read, context: &str) -> anyhow::Result<Frame> {
    read_frame(reader, MAX_FRAME_PAYLOAD)?
        .ok_or_else(|| anyhow::anyhow!("terminal host closed before {context}"))
}
