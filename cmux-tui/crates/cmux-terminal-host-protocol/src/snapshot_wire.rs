//! Pure wire codecs for terminal-host snapshots, Kitty replay state, and
//! length-prefixed payload framing.

use std::mem::size_of;

use ghostty_vt::{
    KittyGraphicsLimits, KittyImageAlias, KittyImageIdCursors, KittyReplayState, Rgb,
};

use crate::terminal_host_protocol::{MAX_FRAME_PAYLOAD, MAX_KITTY_IMAGE_ALIASES, PROTOCOL_VERSION};

pub const LEGACY_PROTOCOL_VERSION: u16 = 1;
pub const MAX_STRING: usize = 256 * 1024;
pub const VT_REPLAY_TEXT_HEADROOM_BYTES: usize = 2 * 1024 * 1024;
pub const VT_REPLAY_MAX_BYTES: usize =
    ghostty_vt::KITTY_INFLIGHT_REPLAY_MAX_BYTES + VT_REPLAY_TEXT_HEADROOM_BYTES;
pub const MAX_BLOB: usize = VT_REPLAY_MAX_BYTES;
pub const MAX_ARGV: usize = 256;
/// The largest terminal side, in cells.
pub const TERMINAL_DIMENSION_MAX: u16 = 10_000;
/// The largest terminal grid, in cells.
pub const TERMINAL_CELL_AREA_MAX: u64 = 4_000_000;
pub const DEFAULT_CELL_PIXELS: (u16, u16) = (8, 16);
pub const CELL_PIXEL_SIZE_ENCODED_LEN: usize = 2 * size_of::<u16>();
pub const KITTY_GRAPHICS_LIMITS_ENCODED_LEN: usize = 4 * size_of::<u64>();
pub const KITTY_REPLAY_STATE_ENCODED_LEN: usize =
    KITTY_GRAPHICS_LIMITS_ENCODED_LEN + 5 * size_of::<u32>();

/// Base snapshot fields carried by every terminal-host Snapshot frame before
/// optional daemon-negotiated metadata tails (`osc_progress`, `shell_activity`,
/// `program_status`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BaseHostSnapshot {
    pub cols: u16,
    pub rows: u16,
    pub cell_pixels: (u16, u16),
    pub replay: Vec<u8>,
    pub kitty_image_aliases: Vec<KittyImageAlias>,
    pub kitty_state: KittyReplayState,
    pub pid: Option<u32>,
    pub command: Vec<String>,
    pub cwd: Option<String>,
}

pub fn normalize_terminal_geometry(cols: u16, rows: u16) -> anyhow::Result<(u16, u16)> {
    let cols = cols.clamp(1, TERMINAL_DIMENSION_MAX);
    let rows = rows.clamp(1, TERMINAL_DIMENSION_MAX);
    if u64::from(cols) * u64::from(rows) > TERMINAL_CELL_AREA_MAX {
        anyhow::bail!(
            "terminal geometry {cols}x{rows} exceeds the {TERMINAL_CELL_AREA_MAX}-cell limit"
        );
    }
    Ok((cols, rows))
}

pub fn validate_kitty_image_aliases(aliases: &[KittyImageAlias]) -> anyhow::Result<()> {
    if aliases.is_empty() {
        return Ok(());
    }
    if aliases.len() > MAX_KITTY_IMAGE_ALIASES {
        anyhow::bail!("terminal-host Kitty image alias count is too large");
    }
    // Repeated image numbers preserve Kitty's assignment history. Image IDs
    // remain unique identities within a snapshot.
    if aliases.len() <= 16 {
        for (idx, alias) in aliases.iter().enumerate() {
            if alias.image_id == 0 || alias.image_number == 0 {
                anyhow::bail!("terminal-host Kitty image aliases must be nonzero");
            }
            if aliases.iter().take(idx).any(|prev| prev.image_id == alias.image_id) {
                anyhow::bail!("duplicate terminal-host Kitty image alias ID");
            }
        }
        return Ok(());
    }
    // Image IDs are strictly nonzero, so 0 serves as an empty sentinel in a compact
    // open-addressed table (faster than SipHash HashSet while preserving exact error order).
    let cap = aliases.len().saturating_mul(2).next_power_of_two();
    let mask = cap - 1;
    let mut table = vec![0u32; cap];
    for alias in aliases {
        if alias.image_id == 0 || alias.image_number == 0 {
            anyhow::bail!("terminal-host Kitty image aliases must be nonzero");
        }
        let mut slot = (alias.image_id.wrapping_mul(0x9E37_79B9) as usize) & mask;
        for _ in 0..cap {
            let Some(cell) = table.get_mut(slot) else {
                break;
            };
            if *cell == 0 {
                *cell = alias.image_id;
                break;
            }
            if *cell == alias.image_id {
                anyhow::bail!("duplicate terminal-host Kitty image alias ID");
            }
            slot = (slot + 1) & mask;
        }
    }
    Ok(())
}

pub struct PayloadDecoder<'a> {
    pub payload: &'a [u8],
    pub offset: usize,
}

impl<'a> PayloadDecoder<'a> {
    pub fn new(payload: &'a [u8]) -> Self {
        Self { payload, offset: 0 }
    }

    pub fn take(&mut self, length: usize) -> anyhow::Result<&'a [u8]> {
        let end = self
            .offset
            .checked_add(length)
            .filter(|end| *end <= self.payload.len())
            .ok_or_else(|| anyhow::anyhow!("truncated terminal-host payload"))?;
        let bytes = self
            .payload
            .get(self.offset..end)
            .ok_or_else(|| anyhow::anyhow!("truncated terminal-host payload"))?;
        self.offset = end;
        Ok(bytes)
    }

    /// Take exactly `N` bytes as an array.
    pub fn array<const N: usize>(&mut self) -> anyhow::Result<[u8; N]> {
        self.take(N)?.try_into().map_err(|_| anyhow::anyhow!("truncated terminal-host payload"))
    }

    pub fn u16(&mut self) -> anyhow::Result<u16> {
        self.array().map(u16::from_le_bytes)
    }

    pub fn u8(&mut self) -> anyhow::Result<u8> {
        let [byte] = self.array()?;
        Ok(byte)
    }

    pub fn rgb(&mut self) -> anyhow::Result<Rgb> {
        let [r, g, b] = self.array()?;
        Ok(Rgb { r, g, b })
    }

    pub fn u32(&mut self) -> anyhow::Result<u32> {
        self.array().map(u32::from_le_bytes)
    }

    pub fn u64(&mut self) -> anyhow::Result<u64> {
        self.array().map(u64::from_le_bytes)
    }

    pub fn bytes_with_limit(&mut self, limit: usize) -> anyhow::Result<&'a [u8]> {
        let length = self.u32()? as usize;
        if length > limit {
            anyhow::bail!("terminal-host payload field is too large");
        }
        self.take(length)
    }

    pub fn blob(&mut self) -> anyhow::Result<&'a [u8]> {
        self.bytes_with_limit(MAX_BLOB)
    }

    pub fn string(&mut self) -> anyhow::Result<String> {
        Ok(std::str::from_utf8(self.bytes_with_limit(MAX_STRING)?)?.to_string())
    }

    pub fn optional_string(&mut self) -> anyhow::Result<Option<String>> {
        match self.u8()? {
            0 => Ok(None),
            1 => Ok(Some(self.string()?)),
            _ => anyhow::bail!("bad terminal-host optional string tag"),
        }
    }

    pub fn finish(&self) -> anyhow::Result<()> {
        if self.offset != self.payload.len() {
            anyhow::bail!("trailing terminal-host payload bytes");
        }
        Ok(())
    }

    pub fn has_remaining(&self) -> bool {
        self.offset < self.payload.len()
    }
}

pub fn put_bytes(output: &mut Vec<u8>, bytes: &[u8]) -> anyhow::Result<()> {
    if bytes.len() > MAX_STRING {
        anyhow::bail!("terminal-host payload field is too large");
    }
    output.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    output.extend_from_slice(bytes);
    Ok(())
}

pub fn put_string(output: &mut Vec<u8>, value: &str) -> anyhow::Result<()> {
    put_bytes(output, value.as_bytes())
}

pub fn put_blob(output: &mut Vec<u8>, value: &[u8]) -> anyhow::Result<()> {
    if value.len() > MAX_BLOB {
        anyhow::bail!("terminal-host payload blob is too large");
    }
    output.extend_from_slice(&(value.len() as u32).to_le_bytes());
    output.extend_from_slice(value);
    Ok(())
}

pub fn put_optional_string(output: &mut Vec<u8>, value: Option<&str>) -> anyhow::Result<()> {
    match value {
        Some(value) => {
            output.push(1);
            put_string(output, value)
        }
        None => {
            output.push(0);
            Ok(())
        }
    }
}

pub fn encode_kitty_image_aliases(
    output: &mut Vec<u8>,
    aliases: &[KittyImageAlias],
) -> anyhow::Result<()> {
    validate_kitty_image_aliases(aliases)?;
    output.extend_from_slice(&(aliases.len() as u16).to_le_bytes());
    for alias in aliases {
        output.extend_from_slice(&alias.image_id.to_le_bytes());
        output.extend_from_slice(&alias.image_number.to_le_bytes());
    }
    Ok(())
}

pub fn decode_kitty_image_aliases(
    decoder: &mut PayloadDecoder<'_>,
) -> anyhow::Result<Vec<KittyImageAlias>> {
    let count = decoder.u16()? as usize;
    if count > MAX_KITTY_IMAGE_ALIASES {
        anyhow::bail!("terminal-host Kitty image alias count is too large");
    }
    if count == 0 {
        return Ok(Vec::new());
    }
    let raw = decoder.take(count.saturating_mul(8))?;
    let mut aliases = Vec::with_capacity(count);
    for chunk in raw.chunks_exact(8) {
        let [a0, a1, a2, a3, b0, b1, b2, b3] = *chunk else {
            anyhow::bail!("truncated terminal-host payload");
        };
        aliases.push(KittyImageAlias {
            image_id: u32::from_le_bytes([a0, a1, a2, a3]),
            image_number: u32::from_le_bytes([b0, b1, b2, b3]),
        });
    }
    validate_kitty_image_aliases(&aliases)?;
    Ok(aliases)
}

pub fn encode_kitty_graphics_limits(
    output: &mut Vec<u8>,
    limits: KittyGraphicsLimits,
) -> anyhow::Result<()> {
    let limits = limits
        .validate()
        .map_err(|_| anyhow::anyhow!("terminal-host Kitty graphics limits are out of range"))?;
    output.extend_from_slice(&limits.image_bytes.to_le_bytes());
    output.extend_from_slice(&limits.inflight_bytes.to_le_bytes());
    output.extend_from_slice(&limits.images.to_le_bytes());
    output.extend_from_slice(&limits.placements.to_le_bytes());
    Ok(())
}

pub fn decode_kitty_graphics_limits(
    decoder: &mut PayloadDecoder<'_>,
) -> anyhow::Result<KittyGraphicsLimits> {
    KittyGraphicsLimits {
        image_bytes: decoder.u64()?,
        inflight_bytes: decoder.u64()?,
        images: decoder.u64()?,
        placements: decoder.u64()?,
    }
    .validate()
    .map_err(|_| anyhow::anyhow!("terminal-host Kitty graphics limits are out of range"))
}

pub fn encode_kitty_replay_state(
    output: &mut Vec<u8>,
    state: KittyReplayState,
) -> anyhow::Result<()> {
    let state = state
        .validate()
        .map_err(|_| anyhow::anyhow!("terminal-host Kitty replay state is invalid"))?;
    encode_kitty_graphics_limits(output, state.limits)?;
    output.extend_from_slice(&state.replay_cursor_offset.to_le_bytes());
    output.extend_from_slice(&state.replay_next_image_ids.primary.to_le_bytes());
    output.extend_from_slice(&state.next_image_ids.primary.to_le_bytes());
    output.extend_from_slice(&state.replay_next_image_ids.alternate.to_le_bytes());
    output.extend_from_slice(&state.next_image_ids.alternate.to_le_bytes());
    Ok(())
}

pub fn decode_kitty_replay_state(
    decoder: &mut PayloadDecoder<'_>,
) -> anyhow::Result<KittyReplayState> {
    let limits = decode_kitty_graphics_limits(decoder)?;
    let replay_cursor_offset = decoder.u32()?;
    let primary_replay_next_image_id = decoder.u32()?;
    let primary_next_image_id = decoder.u32()?;
    let alternate_replay_next_image_id = decoder.u32()?;
    let alternate_next_image_id = decoder.u32()?;
    KittyReplayState {
        limits,
        replay_cursor_offset,
        replay_next_image_ids: KittyImageIdCursors {
            primary: primary_replay_next_image_id,
            alternate: alternate_replay_next_image_id,
        },
        next_image_ids: KittyImageIdCursors {
            primary: primary_next_image_id,
            alternate: alternate_next_image_id,
        },
    }
    .validate()
    .map_err(|_| anyhow::anyhow!("terminal-host Kitty replay state is invalid"))
}

/// Borrowed inputs for [`encode_base_snapshot_into`].
pub struct BaseSnapshotRef<'a> {
    pub cols: u16,
    pub rows: u16,
    pub cell_pixels: (u16, u16),
    pub replay: &'a [u8],
    pub kitty_image_aliases: &'a [KittyImageAlias],
    pub kitty_state: KittyReplayState,
    pub pid: Option<u32>,
    pub command: &'a [String],
    pub cwd: Option<&'a str>,
}

/// Encode the base snapshot prefix shared by all Snapshot frames (before any
/// optional daemon-negotiated metadata tails).
pub fn encode_base_snapshot_into(
    output: &mut Vec<u8>,
    snapshot: &BaseSnapshotRef<'_>,
) -> anyhow::Result<()> {
    let (cols, rows) = normalize_terminal_geometry(snapshot.cols, snapshot.rows)?;
    snapshot
        .kitty_state
        .validate_for_replay(snapshot.replay.len())
        .map_err(|_| anyhow::anyhow!("terminal-host Kitty replay offset is invalid"))?;
    let cwd_bytes = match snapshot.cwd {
        Some(cwd) => 5usize.saturating_add(cwd.len()),
        None => 1,
    };
    let cmd_bytes: usize =
        snapshot.command.iter().map(|arg| 4usize.saturating_add(arg.len())).sum();
    let total_len = 12usize
        .saturating_add(snapshot.replay.len())
        .saturating_add(cwd_bytes)
        .saturating_add(2)
        .saturating_add(cmd_bytes)
        .saturating_add(2)
        .saturating_add(snapshot.kitty_image_aliases.len().saturating_mul(8))
        .saturating_add(CELL_PIXEL_SIZE_ENCODED_LEN)
        .saturating_add(KITTY_REPLAY_STATE_ENCODED_LEN);
    output.reserve(total_len.min(MAX_FRAME_PAYLOAD));
    output.extend_from_slice(&cols.to_le_bytes());
    output.extend_from_slice(&rows.to_le_bytes());
    output.extend_from_slice(&snapshot.pid.unwrap_or(0).to_le_bytes());
    put_blob(output, snapshot.replay)?;
    put_optional_string(output, snapshot.cwd)?;
    if snapshot.command.len() > MAX_ARGV {
        anyhow::bail!("terminal-host snapshot command count is too large");
    }
    output.extend_from_slice(&(snapshot.command.len() as u16).to_le_bytes());
    for argument in snapshot.command {
        put_string(output, argument)?;
    }
    encode_kitty_image_aliases(output, snapshot.kitty_image_aliases)?;
    output.extend_from_slice(&snapshot.cell_pixels.0.max(1).to_le_bytes());
    output.extend_from_slice(&snapshot.cell_pixels.1.max(1).to_le_bytes());
    encode_kitty_replay_state(output, snapshot.kitty_state)?;
    Ok(())
}

/// Encode a version-current base snapshot payload (no optional metadata tails),
/// matching the format decoded by [`decode_base_snapshot_payload`].
pub fn encode_base_snapshot_payload(snapshot: &BaseHostSnapshot) -> anyhow::Result<Vec<u8>> {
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
    if output.len() > MAX_FRAME_PAYLOAD {
        anyhow::bail!("terminal-host snapshot payload is too large");
    }
    Ok(output)
}

/// Decode the base snapshot prefix from `decoder` without calling `finish()`,
/// allowing callers that negotiated metadata tails to continue reading.
pub fn decode_base_snapshot_prefix(
    decoder: &mut PayloadDecoder<'_>,
    protocol_version: u16,
) -> anyhow::Result<BaseHostSnapshot> {
    if !(LEGACY_PROTOCOL_VERSION..=PROTOCOL_VERSION).contains(&protocol_version) {
        anyhow::bail!("unsupported terminal-host snapshot protocol {protocol_version}");
    }
    let (cols, rows) = normalize_terminal_geometry(decoder.u16()?, decoder.u16()?)?;
    let pid = match decoder.u32()? {
        0 => None,
        pid => Some(pid),
    };
    let replay = decoder.blob()?.to_vec();
    let cwd = decoder.optional_string()?;
    let argc = decoder.u16()? as usize;
    if argc > MAX_ARGV {
        anyhow::bail!("terminal-host snapshot command count is too large");
    }
    let mut command = Vec::with_capacity(argc);
    for _ in 0..argc {
        command.push(decoder.string()?);
    }
    let kitty_image_aliases =
        if protocol_version >= 2 { decode_kitty_image_aliases(decoder)? } else { Vec::new() };
    let cell_pixels = if protocol_version >= 2 {
        (decoder.u16()?.max(1), decoder.u16()?.max(1))
    } else {
        DEFAULT_CELL_PIXELS
    };
    let kitty_state = if protocol_version >= 3 {
        decode_kitty_replay_state(decoder)?
            .validate_for_replay(replay.len())
            .map_err(|_| anyhow::anyhow!("terminal-host Kitty replay offset is invalid"))?
    } else {
        KittyReplayState::disabled()
    };
    Ok(BaseHostSnapshot {
        cols,
        rows,
        cell_pixels,
        replay,
        kitty_image_aliases,
        kitty_state,
        pid,
        command,
        cwd,
    })
}

/// Decode a version-current base snapshot payload (no optional metadata tails).
pub fn decode_base_snapshot_payload(payload: &[u8]) -> anyhow::Result<BaseHostSnapshot> {
    let mut decoder = PayloadDecoder::new(payload);
    let snapshot = decode_base_snapshot_prefix(&mut decoder, PROTOCOL_VERSION)?;
    decoder.finish()?;
    Ok(snapshot)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::colors_wire::{decode_terminal_color_overrides, encode_terminal_color_overrides};
    use ghostty_vt::{CursorShape, TerminalColorOverrides};

    #[test]
    fn base_snapshot_round_trips() {
        let original = BaseHostSnapshot {
            cols: 120,
            rows: 40,
            cell_pixels: (9, 18),
            replay: b"hello\r\n".to_vec(),
            kitty_image_aliases: vec![KittyImageAlias { image_id: 7, image_number: 3 }],
            kitty_state: KittyReplayState::disabled(),
            pid: Some(4242),
            command: vec!["/bin/zsh".into(), "-l".into()],
            cwd: Some("/tmp".into()),
        };
        let encoded = encode_base_snapshot_payload(&original).unwrap();
        let decoded = decode_base_snapshot_payload(&encoded).unwrap();
        assert_eq!(decoded, original);
    }

    #[test]
    fn color_overrides_wire_round_trips() {
        let mut overrides = TerminalColorOverrides {
            foreground: Some(Rgb { r: 0xee, g: 0xee, b: 0xee }),
            background: Some(Rgb { r: 0x11, g: 0x12, b: 0x13 }),
            cursor: Some(Rgb { r: 0xff, g: 0xaa, b: 0x00 }),
            cursor_visual: Some((CursorShape::Bar, true)),
            palette: [None; 256],
        };
        overrides.palette[4] = Some(Rgb { r: 1, g: 2, b: 3 });
        let encoded = encode_terminal_color_overrides(&overrides);
        let decoded = decode_terminal_color_overrides(&encoded).unwrap();
        assert_eq!(decoded, overrides);
    }
}
