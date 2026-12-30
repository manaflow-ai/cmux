//! Kitty graphics VT replay catalog, row-span index, and placement/chunk
//! encoding helpers used by [`super::vt_replay`].

use std::collections::{BTreeMap, BTreeSet, HashMap};

use std::fmt::Write as _;

use base64::Engine as _;

use super::{KITTY_REPLAY_CHUNK, KITTY_REPLAY_RAW_CHUNK, VT_REPLAY_ESTIMATED_BYTES_PER_CELL};
use crate::kitty::{
    KittyImage, KittyImageAlias, KittyPlacement, KittyPlacementAnchor, KittyReplaySnapshot,
};

pub(super) fn minimal_vt_replay(max_bytes: usize) -> Vec<u8> {
    const RESET: &[u8] = b"\x1bc";
    if max_bytes >= RESET.len() { RESET.to_vec() } else { Vec::new() }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct ReplayRowRange {
    pub(super) start: u64,
    pub(super) end: u64,
}

#[derive(Default)]
pub(super) struct KittyReplayRowIndex {
    pub(super) anchors: BTreeSet<u64>,
    // Merged inclusive spans avoid expanding attacker-controlled `grid_rows`
    // into one entry per occupied cell.
    occupied_spans: Vec<ReplayRowRange>,
}

impl KittyReplayRowIndex {
    fn insert(&mut self, row: u64, grid_rows: u32) {
        self.anchors.insert(row);
        let span = u64::from(grid_rows.max(1)).saturating_sub(1);
        self.occupied_spans.push(ReplayRowRange { start: row, end: row.saturating_add(span) });
    }

    fn finish(mut self) -> Self {
        self.occupied_spans.sort_by_key(|span| (span.start, span.end));
        let mut merged = Vec::<ReplayRowRange>::with_capacity(self.occupied_spans.len());
        for span in self.occupied_spans.drain(..) {
            if let Some(previous) = merged.last_mut()
                && span.start <= previous.end.saturating_add(1)
            {
                previous.end = previous.end.max(span.end);
            } else {
                merged.push(span);
            }
        }
        self.occupied_spans = merged;
        self
    }

    pub(super) fn overlaps(&self, row: u64) -> bool {
        let insertion = self.occupied_spans.partition_point(|span| span.start <= row);
        insertion
            .checked_sub(1)
            .and_then(|idx| self.occupied_spans.get(idx))
            .is_some_and(|span| span.end >= row)
    }
}

pub(super) struct ReplayText {
    pub(super) bytes: Vec<u8>,
    pub(super) range: Option<ReplayRowRange>,
    pub(super) insertion_offsets: BTreeMap<u64, usize>,
}

impl ReplayText {
    pub(super) fn minimal(max_bytes: usize) -> Self {
        Self {
            bytes: minimal_vt_replay(max_bytes),
            range: None,
            insertion_offsets: BTreeMap::new(),
        }
    }

    pub(super) fn interleave(self, placements: &BTreeMap<u64, Vec<Vec<u8>>>) -> Option<Vec<u8>> {
        let placement_bytes = placements
            .values()
            .flatten()
            .try_fold(0usize, |total, command| total.checked_add(command.len()))?;
        let mut bytes = Vec::with_capacity(self.bytes.len().checked_add(placement_bytes)?);
        let mut copied = 0;
        for (row, offset) in self.insertion_offsets {
            let chunk = self.bytes.get(copied..offset)?;
            bytes.extend_from_slice(chunk);
            if let Some(commands) = placements.get(&row) {
                for command in commands {
                    bytes.extend_from_slice(command);
                }
            }
            copied = offset;
        }
        bytes.extend_from_slice(self.bytes.get(copied..)?);
        Some(bytes)
    }
}

struct KittyReplayPlacement<'a> {
    placement: &'a KittyPlacement,
    anchor: KittyPlacementAnchor,
}

struct KittyReplayImage<'a> {
    image: &'a KittyImage,
    transmission_len: usize,
    placements: Vec<KittyReplayPlacement<'a>>,
}

pub(super) struct KittyReplayCatalog<'a> {
    images: Vec<KittyReplayImage<'a>>,
    placement_rows: KittyReplayRowIndex,
    cell_pixels: (u32, u32),
    terminal_rows: u16,
}

struct KittyReplayCandidate {
    image_index: usize,
    visible: bool,
    cost: usize,
    placements: Vec<(u64, Vec<u8>)>,
}

pub(super) struct KittyReplayPlan {
    pub(super) image_bytes: Vec<u8>,
    pub(super) placements: BTreeMap<u64, Vec<Vec<u8>>>,
    pub(super) aliases: Vec<KittyImageAlias>,
    pub(super) total_len: usize,
}

impl<'a> KittyReplayCatalog<'a> {
    pub(super) fn new(
        snapshot: &'a KittyReplaySnapshot,
        cell_pixels: (u32, u32),
        terminal_rows: u16,
    ) -> Self {
        let mut placements_by_image = HashMap::<u32, Vec<KittyReplayPlacement<'a>>>::new();
        let mut placement_rows = KittyReplayRowIndex::default();
        for placement in &snapshot.graphics.placements {
            let Some(anchor) = snapshot.anchors.get(&placement.key).copied() else {
                continue;
            };
            placement_rows.insert(u64::from(anchor.row), placement.grid_rows);
            placements_by_image
                .entry(placement.image_id)
                .or_default()
                .push(KittyReplayPlacement { placement, anchor });
        }

        let mut images = snapshot.graphics.images.iter().collect::<Vec<_>>();
        images.sort_by_key(|image| (image.generation, image.id));
        let images = images
            .into_iter()
            .filter_map(|image| {
                Some(KittyReplayImage {
                    image,
                    transmission_len: kitty_replay_image_len(image)?,
                    placements: placements_by_image.remove(&image.id).unwrap_or_default(),
                })
            })
            .collect();
        Self { images, placement_rows: placement_rows.finish(), cell_pixels, terminal_rows }
    }

    pub(super) fn visible_anchor_start(&self) -> Option<u64> {
        self.images
            .iter()
            .flat_map(|image| &image.placements)
            .filter(|placement| placement.placement.viewport_visible)
            .map(|placement| u64::from(placement.anchor.row))
            .min()
    }

    pub(super) fn placement_rows(&self) -> &KittyReplayRowIndex {
        &self.placement_rows
    }

    pub(super) fn visible_cost(&self, range: ReplayRowRange, max_bytes: usize) -> usize {
        self.plan_internal(Some(range), max_bytes, true, false).total_len
    }

    pub(super) fn plan(
        &self,
        range: Option<ReplayRowRange>,
        max_bytes: usize,
        visible_only: bool,
    ) -> KittyReplayPlan {
        self.plan_internal(range, max_bytes, visible_only, true)
    }

    fn plan_internal(
        &self,
        range: Option<ReplayRowRange>,
        max_bytes: usize,
        visible_only: bool,
        encode_images: bool,
    ) -> KittyReplayPlan {
        let mut candidates = Vec::with_capacity(self.images.len());
        for (image_index, image) in self.images.iter().enumerate() {
            let mut visible = false;
            let mut placements = Vec::new();
            if let Some(range) = range {
                for replay_placement in &image.placements {
                    let row = u64::from(replay_placement.anchor.row);
                    let span =
                        u64::from(replay_placement.placement.grid_rows.max(1)).saturating_sub(1);
                    let end = row.saturating_add(span);
                    if end < range.start || row > range.end {
                        continue;
                    }
                    let Some(command) = kitty_replay_placement_at(
                        replay_placement.placement,
                        replay_placement.anchor,
                        range.start,
                        self.terminal_rows,
                        self.cell_pixels,
                    ) else {
                        continue;
                    };
                    visible |= replay_placement.placement.viewport_visible;
                    placements.push((row.max(range.start), command));
                }
            }
            let Some(cost) =
                placements.iter().try_fold(image.transmission_len, |total, (_, command)| {
                    total.checked_add(command.len())
                })
            else {
                continue;
            };
            candidates.push(KittyReplayCandidate { image_index, visible, cost, placements });
        }

        let mut admitted = vec![false; candidates.len()];
        let mut total_len = 0usize;
        for require_visible in [true, false] {
            if visible_only && !require_visible {
                break;
            }
            for (candidate, admitted_slot) in candidates.iter().zip(admitted.iter_mut()) {
                if candidate.visible != require_visible {
                    continue;
                }
                let Some(next) = total_len.checked_add(candidate.cost) else {
                    continue;
                };
                if next > max_bytes {
                    continue;
                }
                *admitted_slot = true;
                total_len = next;
            }
        }

        let mut numbered_history_counts = HashMap::<u32, (usize, usize)>::new();
        for image in &self.images {
            if image.image.number != 0 {
                let entry = numbered_history_counts.entry(image.image.number).or_default();
                entry.0 = entry.0.saturating_add(1);
            }
        }
        for (candidate, is_admitted) in candidates.iter().zip(&admitted) {
            if let Some(image) = self.images.get(candidate.image_index)
                && *is_admitted
                && image.image.number != 0
            {
                let entry = numbered_history_counts.entry(image.image.number).or_default();
                entry.1 = entry.1.saturating_add(1);
            }
        }

        let mut image_bytes = Vec::new();
        let mut placements = BTreeMap::<u64, Vec<Vec<u8>>>::new();
        let mut aliases = Vec::new();
        for (candidate, is_admitted) in candidates.into_iter().zip(admitted) {
            if !is_admitted {
                continue;
            }
            let Some(image) = self.images.get(candidate.image_index) else {
                continue;
            };
            if encode_images {
                append_kitty_replay_image(&mut image_bytes, image.image);
            }
            for (row, command) in candidate.placements {
                placements.entry(row).or_default().push(command);
            }
            if image.image.number != 0
                && numbered_history_counts
                    .get(&image.image.number)
                    .is_some_and(|(total, admitted)| total == admitted)
            {
                aliases.push(KittyImageAlias {
                    image_id: image.image.id,
                    image_number: image.image.number,
                });
            }
        }
        KittyReplayPlan { image_bytes, placements, aliases, total_len }
    }
}

fn kitty_replay_image_len(image: &KittyImage) -> Option<usize> {
    if image.data.is_empty() {
        return Some(0);
    }
    let encoded_len = image.data.len().checked_add(2)?.checked_div(3)?.checked_mul(4)?;
    let chunks = image.data.len().div_ceil(KITTY_REPLAY_RAW_CHUNK);
    let first_header = format!(
        "\x1b_Ga=t,t=d,f={},i={},s={},v={},q=2,m=0;",
        image.format.kitty_protocol_value(),
        image.id,
        image.width,
        image.height
    )
    .len();
    let continuation_header = b"\x1b_Gq=2,m=0;".len();
    encoded_len
        .checked_add(first_header)?
        .checked_add(2)?
        .checked_add(chunks.saturating_sub(1).checked_mul(continuation_header.checked_add(2)?)?)
}

fn append_kitty_replay_image(bytes: &mut Vec<u8>, image: &KittyImage) {
    if image.data.is_empty() {
        return;
    }
    let mut payload = [0_u8; KITTY_REPLAY_CHUNK];
    for (index, chunk) in image.data.chunks(KITTY_REPLAY_RAW_CHUNK).enumerate() {
        let more = usize::from(
            index.saturating_add(1).saturating_mul(KITTY_REPLAY_RAW_CHUNK) < image.data.len(),
        );
        if index == 0 {
            bytes.extend_from_slice(
                format!(
                    "\x1b_Ga=t,t=d,f={},i={},s={},v={},q=2,m={more};",
                    image.format.kitty_protocol_value(),
                    image.id,
                    image.width,
                    image.height
                )
                .as_bytes(),
            );
        } else {
            bytes.extend_from_slice(format!("\x1b_Gq=2,m={more};").as_bytes());
        }
        let engine = &base64::engine::general_purpose::STANDARD;
        match engine.encode_slice(chunk, &mut payload) {
            Ok(encoded) => {
                if let Some(encoded_bytes) = payload.get(..encoded) {
                    bytes.extend_from_slice(encoded_bytes);
                }
            }
            // KITTY_REPLAY_CHUNK holds the base64 of a full raw chunk
            // (checked at compile time), so this allocating path never runs.
            Err(_) => bytes.extend_from_slice(engine.encode(chunk).as_bytes()),
        }
        bytes.extend_from_slice(b"\x1b\\");
    }
}

fn kitty_replay_placement_at(
    placement: &KittyPlacement,
    anchor: KittyPlacementAnchor,
    replay_start_row: u64,
    terminal_rows: u16,
    cell_pixels: (u32, u32),
) -> Option<Vec<u8>> {
    // The interleaved row break or final replay suffix positions the cursor
    // after this command. DECSC/DECRC would overwrite the application's one
    // saved-cursor slot while providing no additional replay state.
    let anchor_row = u64::from(anchor.row);
    if anchor_row >= replay_start_row {
        if placement.pixel_width == 0
            || placement.pixel_height == 0
            || placement.source_width == 0
            || placement.source_height == 0
        {
            return None;
        }
        let row = anchor_row
            .saturating_sub(replay_start_row)
            .min(u64::from(terminal_rows.saturating_sub(1)))
            .saturating_add(1);
        let col = u32::from(anchor.col).saturating_add(1);
        let placement_id = if placement.is_internal { 0 } else { placement.placement_id };
        let mut command = String::with_capacity(128);
        let _ = write!(
            command,
            "\x1b[{row};{col}H\x1b_Ga=p,i={},p={},x={},y={},w={},h={},X={},Y={}",
            placement.image_id,
            placement_id,
            placement.source_x,
            placement.source_y,
            placement.source_width,
            placement.source_height,
            placement.x_offset,
            placement.y_offset,
        );
        if placement.columns > 0 {
            let _ = write!(command, ",c={}", placement.columns);
        }
        if placement.rows > 0 {
            let _ = write!(command, ",r={}", placement.rows);
        }
        let _ = write!(command, ",z={},C=1,q=2;\x1b\\", placement.z);
        return Some(command.into_bytes());
    }
    let relative_row =
        i64::try_from(replay_start_row.saturating_sub(anchor_row)).ok()?.checked_neg()?;
    kitty_replay_placement_from_origin(placement, i64::from(anchor.col), relative_row, cell_pixels)
}

fn kitty_replay_placement_from_origin(
    placement: &KittyPlacement,
    viewport_col: i64,
    viewport_row: i64,
    cell_pixels: (u32, u32),
) -> Option<Vec<u8>> {
    if placement.pixel_width == 0
        || placement.pixel_height == 0
        || placement.source_width == 0
        || placement.source_height == 0
    {
        return None;
    }

    let cell_width = cell_pixels.0.max(1);
    let cell_height = cell_pixels.1.max(1);
    let image_left = viewport_col
        .saturating_mul(i64::from(cell_width))
        .saturating_add(i64::from(placement.x_offset));
    let image_top = viewport_row
        .saturating_mul(i64::from(cell_height))
        .saturating_add(i64::from(placement.y_offset));
    let image_right = image_left.saturating_add(i64::from(placement.pixel_width));
    let image_bottom = image_top.saturating_add(i64::from(placement.pixel_height));
    let visible_left = image_left.max(0);
    let visible_top = image_top.max(0);
    let mut visible_width = image_right.saturating_sub(visible_left);
    let mut visible_height = image_bottom.saturating_sub(visible_top);
    if visible_width <= 0 || visible_height <= 0 {
        return None;
    }
    if placement.columns > 0 {
        let rem = visible_width.checked_rem(i64::from(cell_width))?;
        visible_width = visible_width.saturating_sub(rem);
    }
    if placement.rows > 0 {
        let rem = visible_height.checked_rem(i64::from(cell_height))?;
        visible_height = visible_height.saturating_sub(rem);
    }
    if visible_width <= 0 || visible_height <= 0 {
        return None;
    }

    let source_left = replay_proportional_boundary(
        placement.source_width,
        u32::try_from(visible_left.saturating_sub(image_left)).ok()?,
        placement.pixel_width,
    );
    let source_right = replay_proportional_boundary(
        placement.source_width,
        u32::try_from(visible_left.saturating_add(visible_width).saturating_sub(image_left))
            .ok()?,
        placement.pixel_width,
    );
    let source_top = replay_proportional_boundary(
        placement.source_height,
        u32::try_from(visible_top.saturating_sub(image_top)).ok()?,
        placement.pixel_height,
    );
    let source_bottom = replay_proportional_boundary(
        placement.source_height,
        u32::try_from(visible_top.saturating_add(visible_height).saturating_sub(image_top)).ok()?,
        placement.pixel_height,
    );
    let source_x = placement.source_x.saturating_add(source_left);
    let source_y = placement.source_y.saturating_add(source_top);
    let mut source_width = source_right.saturating_sub(source_left);
    let mut source_height = source_bottom.saturating_sub(source_top);
    if source_width == 0 || source_height == 0 {
        return None;
    }

    let columns = if placement.columns > 0 {
        Some(u32::try_from(visible_width).ok()?.checked_div(cell_width)?)
    } else {
        None
    };
    let rows = if placement.rows > 0 {
        Some(u32::try_from(visible_height).ok()?.checked_div(cell_height)?)
    } else {
        None
    };
    if columns.is_some_and(|columns| columns == 0) || rows.is_some_and(|rows| rows == 0) {
        return None;
    }
    if columns.is_some() && rows.is_none() {
        source_height = replay_fit_inferred_source_dimension(
            columns?.saturating_mul(cell_width),
            source_width,
            source_height,
            u32::try_from(visible_height).ok()?,
        );
    } else if columns.is_none() && rows.is_some() {
        source_width = replay_fit_inferred_source_dimension(
            rows?.saturating_mul(cell_height),
            source_height,
            source_width,
            u32::try_from(visible_width).ok()?,
        );
    } else if columns.is_none() && rows.is_none() {
        source_width = source_width.min(u32::try_from(visible_width).ok()?);
        source_height = source_height.min(u32::try_from(visible_height).ok()?);
    }
    if source_width == 0 || source_height == 0 {
        return None;
    }

    let visible_left_u32 = u32::try_from(visible_left).ok()?;
    let visible_top_u32 = u32::try_from(visible_top).ok()?;
    let col = visible_left_u32.checked_div(cell_width)?.saturating_add(1);
    let row = visible_top_u32.checked_div(cell_height)?.saturating_add(1);
    let x_offset = visible_left_u32.checked_rem(cell_width)?;
    let y_offset = visible_top_u32.checked_rem(cell_height)?;
    let placement_id = if placement.is_internal { 0 } else { placement.placement_id };
    let mut command = String::with_capacity(128);
    let _ = write!(
        command,
        "\x1b[{row};{col}H\x1b_Ga=p,i={},p={},x={source_x},y={source_y},w={source_width},h={source_height},X={x_offset},Y={y_offset}",
        placement.image_id, placement_id
    );
    if let Some(columns) = columns {
        let _ = write!(command, ",c={columns}");
    }
    if let Some(rows) = rows {
        let _ = write!(command, ",r={rows}");
    }
    let _ = write!(command, ",z={},C=1,q=2;\x1b\\", placement.z);
    Some(command.into_bytes())
}

fn replay_proportional_boundary(
    source_pixels: u32,
    output_pixels: u32,
    rendered_pixels: u32,
) -> u32 {
    let Some(scaled) = u128::from(source_pixels)
        .checked_mul(u128::from(output_pixels))
        .and_then(|num| num.checked_div(u128::from(rendered_pixels)))
    else {
        return 0;
    };
    u32::try_from(scaled).unwrap_or(source_pixels).min(source_pixels)
}

fn replay_rounded_ratio(value: u32, numerator: u32, denominator: u32) -> Option<u32> {
    let denom = u128::from(denominator);
    let half = denom / 2;
    let scaled = u128::from(value)
        .checked_mul(u128::from(numerator))?
        .checked_add(half)?
        .checked_div(denom)?;
    u32::try_from(scaled).ok()
}

fn replay_fit_inferred_source_dimension(
    explicit_pixels: u32,
    fixed_source: u32,
    inferred_source: u32,
    maximum_pixels: u32,
) -> u32 {
    let mut low = 0u32;
    let mut high = inferred_source;
    while low < high {
        let candidate = low.saturating_add(high.saturating_sub(low).div_ceil(2));
        if replay_rounded_ratio(explicit_pixels, candidate, fixed_source)
            .is_some_and(|pixels| pixels <= maximum_pixels)
        {
            low = candidate;
        } else {
            high = candidate.saturating_sub(1);
        }
    }
    low
}

pub(super) fn vt_replay_row_window(
    total_rows: u64,
    screen_rows: u64,
    cols: u16,
    max_bytes: usize,
) -> u64 {
    let estimated_row_bytes =
        u64::from(cols.max(1)).saturating_mul(VT_REPLAY_ESTIMATED_BYTES_PER_CELL);
    let budget_rows =
        u64::try_from(max_bytes).unwrap_or(u64::MAX).checked_div(estimated_row_bytes).unwrap_or(0);
    budget_rows.max(screen_rows).min(total_rows)
}
