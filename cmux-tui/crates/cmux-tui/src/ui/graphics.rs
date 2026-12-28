#[cfg(test)]
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::iter::Peekable;
use std::sync::Arc;
#[cfg(test)]
use std::sync::{Mutex, OnceLock, mpsc::Sender};

#[cfg(test)]
use base64::Engine as _;
use cmux_tui_core::{BrowserFrame, Rect, SurfaceId};
use ghostty_vt::{KittyImage, KittyImageFormat, KittyPlacement};

#[path = "graphics_encode.rs"]
mod encode;
#[path = "graphics_probe.rs"]
mod probe;

use encode::{
    append_delete_image, append_delete_placement, append_place_image, append_transmit_image,
};
#[cfg(test)]
pub(crate) use encode::processing_fence;
pub(crate) use encode::{processing_fence_id, processing_fence_stack};
pub(crate) use probe::finish_startup_input;
pub use probe::{detect_cell_pixels, probe_terminal};
#[cfg(test)]
pub use probe::StartupTerminalInput;
#[cfg(test)]
use probe::{
    FALLBACK_CELL_PIXELS, cell_pixels_from_terminal_size, cell_pixels_from_window_size,
    parse_incomplete_input_lossy, parse_pending_input, parse_terminal_probe, resolve_cell_pixels,
    split_pending_input, terminal_probe_complete, write_terminal_probe_queries,
};

#[cfg(test)]
fn transmit_image(image_id: u32, image: &GraphicImage) -> Vec<u8> {
    let mut out = Vec::new();
    append_transmit_image(&mut out, image_id, image);
    out
}

const CHUNK: usize = 4096;
/// Coalesce consecutive placement-only commands (repositioning already-transmitted
/// images) up to the writer's locked-write segment budget so scrolling multiple
/// Kitty images flushes in one `write()` syscall without eagerly encoding any
/// untransmitted image.
const MAX_COALESCED_PLACEMENT_BATCH_BYTES: usize = 64 * 1024;
pub(crate) const PROCESSING_FENCE_ID_BASE: u32 = 2_000_000_001;
const PROCESSING_FENCE_ID_COUNT: u64 = 2_000_000_000;

#[cfg(test)]
static IMAGE_TRANSMISSION_OBSERVER: OnceLock<Mutex<Option<Sender<GraphicImageKey>>>> =
    OnceLock::new();

#[cfg(test)]
pub(super) fn observe_image_transmissions(observer: Sender<GraphicImageKey>) {
    *IMAGE_TRANSMISSION_OBSERVER.get_or_init(|| Mutex::new(None)).lock().unwrap() = Some(observer);
}

#[cfg(test)]
pub(super) fn clear_image_transmission_observer() {
    *IMAGE_TRANSMISSION_OBSERVER.get_or_init(|| Mutex::new(None)).lock().unwrap() = None;
}

#[cfg(test)]
fn record_image_transmission(key: GraphicImageKey) {
    if let Some(observer) =
        IMAGE_TRANSMISSION_OBSERVER.get_or_init(|| Mutex::new(None)).lock().unwrap().as_ref()
    {
        let _ = observer.send(key);
    }
}

#[cfg(not(test))]
fn record_image_transmission(_key: GraphicImageKey) {}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct GraphicImageKey {
    pub namespace: u64,
    pub surface: SurfaceId,
    pub image_id: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct GraphicPlacementKey {
    pub image: GraphicImageKey,
    pub placement_id: u32,
    pub ordinal: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GraphicFormat {
    Png,
    Rgb,
    Rgba,
}

impl GraphicFormat {
    fn kitty_value(self) -> u8 {
        match self {
            Self::Png => 100,
            Self::Rgb => 24,
            Self::Rgba => 32,
        }
    }
}

#[derive(Debug, Clone)]
pub enum GraphicData {
    #[cfg(test)]
    Base64(Arc<str>),
    BrowserFrame(Arc<BrowserFrame>),
    Bytes(Arc<[u8]>),
}

#[cfg(test)]
impl GraphicData {
    fn base64(&self) -> Cow<'_, str> {
        match self {
            Self::Base64(encoded) => Cow::Borrowed(encoded),
            Self::BrowserFrame(frame) => Cow::Borrowed(&frame.data_b64),
            Self::Bytes(bytes) => {
                Cow::Owned(base64::engine::general_purpose::STANDARD.encode(bytes))
            }
        }
    }
}

#[derive(Debug, Clone)]
pub struct GraphicImage {
    pub key: GraphicImageKey,
    pub generation: u64,
    pub width: u32,
    pub height: u32,
    pub format: GraphicFormat,
    pub data: GraphicData,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GraphicSourceRect {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone)]
pub struct GraphicPlacement {
    pub key: GraphicPlacementKey,
    pub image: Arc<GraphicImage>,
    pub rect: Rect,
    /// Browser input authority paired with these pixels. Terminal images
    /// leave this unset.
    pub pointer_frame_seq: Option<u64>,
    pub columns: Option<u32>,
    pub rows: Option<u32>,
    pub source: Option<GraphicSourceRect>,
    pub x_offset: u32,
    pub y_offset: u32,
    pub z: i32,
}

impl GraphicPlacement {
    pub fn is_browser_frame(&self) -> bool {
        match &self.image.data {
            GraphicData::BrowserFrame(_) => true,
            #[cfg(test)]
            GraphicData::Base64(_) => self.image.key.image_id == 0,
            GraphicData::Bytes(_) => false,
        }
    }

    pub fn browser_frame(
        namespace: u64,
        surface: SurfaceId,
        rect: Rect,
        frame: Arc<BrowserFrame>,
        pointer_frame_seq: Option<u64>,
        source: Option<GraphicSourceRect>,
    ) -> Self {
        let image_key = GraphicImageKey { namespace, surface, image_id: 0 };
        Self {
            key: GraphicPlacementKey { image: image_key, placement_id: 0, ordinal: 0 },
            image: Arc::new(GraphicImage {
                key: image_key,
                generation: frame.seq,
                width: frame.image_width,
                height: frame.image_height,
                format: GraphicFormat::Png,
                data: GraphicData::BrowserFrame(frame),
            }),
            rect,
            pointer_frame_seq,
            columns: Some(u32::from(rect.width)),
            rows: Some(u32::from(rect.height)),
            source,
            x_offset: 0,
            y_offset: 0,
            z: 0,
        }
    }

    #[cfg(test)]
    pub fn browser(
        namespace: u64,
        surface: SurfaceId,
        rect: Rect,
        generation: u64,
        width: u32,
        height: u32,
        data_b64: String,
    ) -> Self {
        let image_key = GraphicImageKey { namespace, surface, image_id: 0 };
        Self {
            key: GraphicPlacementKey { image: image_key, placement_id: 0, ordinal: 0 },
            image: Arc::new(GraphicImage {
                key: image_key,
                generation,
                width,
                height,
                format: GraphicFormat::Png,
                data: GraphicData::Base64(Arc::from(data_b64)),
            }),
            rect,
            pointer_frame_seq: Some(generation),
            columns: Some(u32::from(rect.width)),
            rows: Some(u32::from(rect.height)),
            source: None,
            x_offset: 0,
            y_offset: 0,
            z: 0,
        }
    }
}

pub fn kitty_graphic_image(
    namespace: u64,
    surface: SurfaceId,
    image: &KittyImage,
) -> Arc<GraphicImage> {
    Arc::new(GraphicImage {
        key: GraphicImageKey { namespace, surface, image_id: image.id },
        generation: image.generation,
        width: image.width,
        height: image.height,
        format: match image.format {
            KittyImageFormat::Rgb => GraphicFormat::Rgb,
            KittyImageFormat::Rgba => GraphicFormat::Rgba,
        },
        data: GraphicData::Bytes(image.data.clone()),
    })
}

/// Resolve a libghostty viewport placement into the outer terminal grid.
///
/// Negative origins and right/bottom overflow are cropped proportionally
/// in source-pixel space so images never bleed outside their pane.
pub fn kitty_graphic_placement(
    pane: Rect,
    viewport_col_offset: u16,
    cell_pixels: (u16, u16),
    image: Arc<GraphicImage>,
    placement: &KittyPlacement,
) -> Option<GraphicPlacement> {
    if !placement.viewport_visible
        || pane.width == 0
        || pane.height == 0
        || placement.pixel_width == 0
        || placement.pixel_height == 0
        || placement.source_width == 0
        || placement.source_height == 0
    {
        return None;
    }

    let cell_width = u32::from(cell_pixels.0.max(1));
    let cell_height = u32::from(cell_pixels.1.max(1));
    let cell_width_i64 = i64::from(cell_width);
    let cell_height_i64 = i64::from(cell_height);
    let pane_width = i64::from(pane.width) * cell_width_i64;
    let pane_height = i64::from(pane.height) * cell_height_i64;
    let image_left = (i64::from(placement.viewport_col) - i64::from(viewport_col_offset))
        * cell_width_i64
        + i64::from(placement.x_offset);
    let image_top =
        i64::from(placement.viewport_row) * cell_height_i64 + i64::from(placement.y_offset);
    let image_right = image_left.saturating_add(i64::from(placement.pixel_width));
    let image_bottom = image_top.saturating_add(i64::from(placement.pixel_height));
    let visible_left = image_left.max(0);
    let visible_top = image_top.max(0);
    let mut visible_width = image_right.min(pane_width).saturating_sub(visible_left);
    let mut visible_height = image_bottom.min(pane_height).saturating_sub(visible_top);
    if visible_width <= 0 || visible_height <= 0 {
        return None;
    }

    // Explicit Kitty axes can only occupy whole cells. Keep the inferred axes
    // omitted and conservatively discard only an unrepresentable trailing
    // partial cell on explicit axes.
    if placement.columns > 0 {
        visible_width -= visible_width % cell_width_i64;
    }
    if placement.rows > 0 {
        visible_height -= visible_height % cell_height_i64;
    }
    if visible_width <= 0 || visible_height <= 0 {
        return None;
    }

    let source_left = proportional_boundary(
        placement.source_width,
        u32::try_from(visible_left.saturating_sub(image_left)).ok()?,
        placement.pixel_width,
    );
    let source_right = proportional_boundary(
        placement.source_width,
        u32::try_from(visible_left.saturating_add(visible_width).saturating_sub(image_left))
            .ok()?,
        placement.pixel_width,
    );
    let source_top = proportional_boundary(
        placement.source_height,
        u32::try_from(visible_top.saturating_sub(image_top)).ok()?,
        placement.pixel_height,
    );
    let source_bottom = proportional_boundary(
        placement.source_height,
        u32::try_from(visible_top.saturating_add(visible_height).saturating_sub(image_top)).ok()?,
        placement.pixel_height,
    );
    let mut source = GraphicSourceRect {
        x: placement.source_x.saturating_add(source_left),
        y: placement.source_y.saturating_add(source_top),
        width: source_right.saturating_sub(source_left),
        height: source_bottom.saturating_sub(source_top),
    };
    if source.width == 0 || source.height == 0 {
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
    if placement.columns > 0 && columns == Some(0) || placement.rows > 0 && rows == Some(0) {
        return None;
    }

    // Source-boundary rounding can make an inferred axis one pixel too large.
    // Trim only the trailing source edge until the actual Kitty result fits.
    if columns.is_some() && rows.is_none() {
        source.height = fit_inferred_source_dimension(
            columns?.saturating_mul(cell_width),
            source.width,
            source.height,
            u32::try_from(visible_height).ok()?,
        );
    } else if columns.is_none() && rows.is_some() {
        source.width = fit_inferred_source_dimension(
            rows?.saturating_mul(cell_height),
            source.height,
            source.width,
            u32::try_from(visible_width).ok()?,
        );
    } else if columns.is_none() && rows.is_none() {
        source.width = source.width.min(u32::try_from(visible_width).ok()?);
        source.height = source.height.min(u32::try_from(visible_height).ok()?);
    }
    if source.width == 0 || source.height == 0 {
        return None;
    }

    let (rendered_width, rendered_height) =
        rendered_pixel_size(source, columns, rows, cell_width, cell_height)?;
    let output_right = visible_left.saturating_add(i64::from(rendered_width));
    let output_bottom = visible_top.saturating_add(i64::from(rendered_height));
    if output_right > pane_width || output_bottom > pane_height {
        return None;
    }
    let cursor_col = u32::try_from(visible_left).ok()?.checked_div(cell_width)?;
    let cursor_row = u32::try_from(visible_top).ok()?.checked_div(cell_height)?;
    let x_offset = u32::try_from(visible_left).ok()? % cell_width;
    let y_offset = u32::try_from(visible_top).ok()? % cell_height;
    let grid_cols = x_offset.saturating_add(rendered_width).div_ceil(cell_width);
    let grid_rows = y_offset.saturating_add(rendered_height).div_ceil(cell_height);

    Some(GraphicPlacement {
        key: GraphicPlacementKey {
            image: image.key,
            placement_id: placement.placement_id,
            ordinal: placement.key.ordinal,
        },
        image,
        rect: Rect {
            x: pane.x.saturating_add(u16::try_from(cursor_col).ok()?),
            y: pane.y.saturating_add(u16::try_from(cursor_row).ok()?),
            width: u16::try_from(grid_cols).ok()?,
            height: u16::try_from(grid_rows).ok()?,
        },
        pointer_frame_seq: None,
        columns,
        rows,
        source: Some(source),
        x_offset,
        y_offset,
        z: placement.z,
    })
}

fn proportional_boundary(source_pixels: u32, output_pixels: u32, rendered_pixels: u32) -> u32 {
    if rendered_pixels == 0 {
        return 0;
    }
    u32::try_from(
        u128::from(source_pixels) * u128::from(output_pixels) / u128::from(rendered_pixels),
    )
    .unwrap_or(source_pixels)
    .min(source_pixels)
}

fn rounded_ratio(value: u32, numerator: u32, denominator: u32) -> Option<u32> {
    if denominator == 0 {
        return None;
    }
    u32::try_from(
        (u128::from(value) * u128::from(numerator) + u128::from(denominator) / 2)
            / u128::from(denominator),
    )
    .ok()
}

fn rendered_pixel_size(
    source: GraphicSourceRect,
    columns: Option<u32>,
    rows: Option<u32>,
    cell_width: u32,
    cell_height: u32,
) -> Option<(u32, u32)> {
    match (columns, rows) {
        (None, None) => Some((source.width, source.height)),
        (Some(columns), None) => {
            let width = columns.checked_mul(cell_width)?;
            Some((width, rounded_ratio(width, source.height, source.width)?))
        }
        (None, Some(rows)) => {
            let height = rows.checked_mul(cell_height)?;
            Some((rounded_ratio(height, source.width, source.height)?, height))
        }
        (Some(columns), Some(rows)) => {
            Some((columns.checked_mul(cell_width)?, rows.checked_mul(cell_height)?))
        }
    }
}

fn fit_inferred_source_dimension(
    explicit_pixels: u32,
    fixed_source: u32,
    inferred_source: u32,
    maximum_pixels: u32,
) -> u32 {
    let mut low = 0;
    let mut high = inferred_source;
    while low < high {
        let candidate = low + (high - low).div_ceil(2);
        if rounded_ratio(explicit_pixels, candidate, fixed_source)
            .is_some_and(|pixels| pixels <= maximum_pixels)
        {
            low = candidate;
        } else {
            high = candidate - 1;
        }
    }
    low
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct PlacementFingerprint {
    rect: Rect,
    columns: Option<u32>,
    rows: Option<u32>,
    source: Option<GraphicSourceRect>,
    x_offset: u32,
    y_offset: u32,
    z: i32,
}

impl From<&GraphicPlacement> for PlacementFingerprint {
    fn from(placement: &GraphicPlacement) -> Self {
        Self {
            rect: placement.rect,
            columns: placement.columns,
            rows: placement.rows,
            source: placement.source,
            x_offset: placement.x_offset,
            y_offset: placement.y_offset,
            z: placement.z,
        }
    }
}

#[cfg(test)]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
struct GraphicsOperationCounts {
    image_id_allocation_checks: usize,
    placement_id_allocation_checks: usize,
    stale_image_retain_passes: usize,
    stale_image_retain_visits: usize,
}

#[derive(Clone)]
pub struct GraphicsState {
    next_placement_id: u32,
    used_image_ids: HashSet<u32>,
    used_placement_ids: HashSet<u32>,
    image_ids: HashMap<GraphicImageKey, u32>,
    placement_ids: HashMap<GraphicPlacementKey, u32>,
    placement_fingerprints: HashMap<GraphicPlacementKey, PlacementFingerprint>,
    transmitted: HashMap<GraphicImageKey, u64>,
    visible: HashSet<GraphicPlacementKey>,
    #[cfg(test)]
    operation_counts: GraphicsOperationCounts,
}

pub(crate) struct GraphicsFrameBatches<'state, 'placement> {
    state: &'state mut GraphicsState,
    placements: Peekable<std::vec::IntoIter<&'placement GraphicPlacement>>,
    prefix_batches: std::vec::IntoIter<Vec<u8>>,
    now_visible: Option<HashSet<GraphicPlacementKey>>,
    retransmitted_images: HashSet<GraphicImageKey>,
}

impl GraphicsFrameBatches<'_, '_> {


    fn emit_placement_only(&mut self, placement: &GraphicPlacement, batch: &mut Vec<u8>) {
        let fingerprint = PlacementFingerprint::from(placement);
        let previous = self.state.placement_fingerprints.get(&placement.key).copied();
        let Some(image_id) = self.state.image_id(placement.image.key) else {
            return;
        };
        let placement_id = self.state.placement_id(placement.key);
        let image_was_retransmitted = self.retransmitted_images.contains(&placement.image.key);
        let geometry_changed = previous.is_some_and(|previous| previous != fingerprint);
        if geometry_changed && !image_was_retransmitted {
            append_delete_placement(batch, image_id, placement_id);
        }
        if previous.is_none() || geometry_changed || image_was_retransmitted {
            append_place_image(batch, image_id, placement_id, placement);
            self.state.placement_fingerprints.insert(placement.key, fingerprint);
        }
    }
}

impl Iterator for GraphicsFrameBatches<'_, '_> {
    type Item = Vec<u8>;

    fn next(&mut self) -> Option<Self::Item> {
        if let Some(batch) = self.prefix_batches.next() {
            return Some(batch);
        }
        loop {
            let Some(placement) = self.placements.next() else {
                if let Some(now_visible) = self.now_visible.take() {
                    self.state.visible = now_visible;
                }
                return None;
            };
            let mut batch = Vec::new();
            let transmitted_now = match self.state.transmitted.get(&placement.image.key).copied() {
                Some(generation) if generation == placement.image.generation => false,
                Some(_) => {
                    if let Some(image_id) = self.state.image_id(placement.image.key) {
                        append_delete_image(&mut batch, image_id);
                        append_transmit_image(&mut batch, image_id, &placement.image);
                    }
                    self.state.transmitted.insert(placement.image.key, placement.image.generation);
                    self.retransmitted_images.insert(placement.image.key);
                    true
                }
                None => {
                    if let Some(image_id) = self.state.image_id(placement.image.key) {
                        append_transmit_image(&mut batch, image_id, &placement.image);
                    }
                    self.state.transmitted.insert(placement.image.key, placement.image.generation);
                    self.retransmitted_images.insert(placement.image.key);
                    true
                }
            };
            self.emit_placement_only(placement, &mut batch);
            if transmitted_now {
                if !batch.is_empty() {
                    return Some(batch);
                }
                continue;
            }
            // Coalesce consecutive placement-only updates (already-transmitted
            // images) into one batch up to the locked-write segment budget,
            // stopping before any untransmitted image to keep encoding lazy.
            while batch.len() < MAX_COALESCED_PLACEMENT_BATCH_BYTES {
                let next_is_placement_only = self.placements.peek().is_some_and(|next| {
                    self.state.transmitted.get(&next.image.key).copied()
                        == Some(next.image.generation)
                });
                if !next_is_placement_only {
                    break;
                }
                if let Some(next_placement) = self.placements.next() {
                    self.emit_placement_only(next_placement, &mut batch);
                }
            }
            if !batch.is_empty() {
                return Some(batch);
            }
        }
    }
}

impl Default for GraphicsState {
    fn default() -> Self {
        Self {
            next_placement_id: 1,
            used_image_ids: HashSet::new(),
            used_placement_ids: HashSet::new(),
            image_ids: HashMap::new(),
            placement_ids: HashMap::new(),
            placement_fingerprints: HashMap::new(),
            transmitted: HashMap::new(),
            visible: HashSet::new(),
            #[cfg(test)]
            operation_counts: GraphicsOperationCounts::default(),
        }
    }
}

impl GraphicsState {
    /// Forget all host-side Kitty state after the outer terminal clears it.
    ///
    /// The next frame must retransmit both pixels and placements even when
    /// its logical scene is identical to the previous frame.
    pub fn invalidate_host_scene(&mut self) {
        *self = Self::default();
    }

    pub fn frame_batches(&mut self, placements: &[GraphicPlacement]) -> Vec<Vec<u8>> {
        self.frame_batch_stream(placements).collect()
    }

    /// Plan metadata eagerly, then encode at most one bounded image batch
    /// before yielding so the writer can observe cancellation or supersession.
    pub(crate) fn frame_batch_stream<'state, 'placement>(
        &'state mut self,
        placements: &'placement [GraphicPlacement],
    ) -> GraphicsFrameBatches<'state, 'placement> {
        if placements.is_empty() && self.visible.is_empty() && self.transmitted.is_empty() {
            return GraphicsFrameBatches {
                state: self,
                placements: Vec::new().into_iter().peekable(),
                prefix_batches: Vec::new().into_iter(),
                now_visible: None,
                retransmitted_images: HashSet::new(),
            };
        }
        let mut placements = placements
            .iter()
            .filter(|placement| placement.rect.width > 0 && placement.rect.height > 0)
            .collect::<Vec<_>>();
        // Ghostty resolves equal-z Kitty placements by image ID. Allocate the
        // outer IDs in that order so forwarding does not change compositing.
        if placements.len() > 1 {
            placements.sort_by_key(|placement| {
                (
                    placement.z,
                    placement.key.image.image_id,
                    placement.key,
                    placement.rect.y,
                    placement.rect.x,
                )
            });
        }
        let now_visible = placements.iter().map(|placement| placement.key).collect::<HashSet<_>>();
        let now_images =
            placements.iter().map(|placement| placement.image.key).collect::<HashSet<_>>();
        let mut delete_batch = Vec::new();

        let mut stale_placements =
            self.visible.difference(&now_visible).copied().collect::<Vec<_>>();
        stale_placements.sort_unstable();
        for key in stale_placements {
            if let (Some(&image_id), Some(&placement_id)) =
                (self.image_ids.get(&key.image), self.placement_ids.get(&key))
            {
                append_delete_placement(&mut delete_batch, image_id, placement_id);
            }
            if let Some(placement_id) = self.placement_ids.remove(&key) {
                let removed = self.used_placement_ids.remove(&placement_id);
                debug_assert!(removed, "placement ID set must track every placement mapping");
            }
            self.placement_fingerprints.remove(&key);
        }

        let mut stale_images = self
            .transmitted
            .keys()
            .filter(|key| !now_images.contains(key))
            .copied()
            .collect::<Vec<_>>();
        stale_images.sort_unstable();
        let had_stale_images = !stale_images.is_empty();
        for key in stale_images {
            if let Some(image_id) = self.image_ids.remove(&key) {
                let removed = self.used_image_ids.remove(&image_id);
                debug_assert!(removed, "image ID set must track every image mapping");
                append_delete_image(&mut delete_batch, image_id);
            }
            self.transmitted.remove(&key);
        }
        if had_stale_images {
            #[cfg(test)]
            {
                self.operation_counts.stale_image_retain_passes += 1;
                self.operation_counts.stale_image_retain_visits += self.placement_ids.len();
            }
            let used_placement_ids = &mut self.used_placement_ids;
            let placement_fingerprints = &mut self.placement_fingerprints;
            self.placement_ids.retain(|placement, placement_id| {
                let keep = now_images.contains(&placement.image);
                if !keep {
                    let removed = used_placement_ids.remove(placement_id);
                    debug_assert!(removed, "placement ID set must track every placement mapping");
                    placement_fingerprints.remove(placement);
                }
                keep
            });
        }

        let mut ordered_images = now_images.iter().copied().collect::<Vec<_>>();
        ordered_images.sort_unstable_by_key(|key| (key.image_id, *key));
        self.prepare_image_ids(&ordered_images, &mut delete_batch);

        let mut batches = Vec::new();
        if !delete_batch.is_empty() {
            batches.push(delete_batch);
        }

        GraphicsFrameBatches {
            state: self,
            placements: placements.into_iter().peekable(),
            prefix_batches: batches.into_iter(),
            now_visible: Some(now_visible),
            retransmitted_images: HashSet::new(),
        }
    }

    fn prepare_image_ids(
        &mut self,
        ordered_images: &[GraphicImageKey],
        delete_batch: &mut Vec<u8>,
    ) {
        if self.image_ids.is_empty() && !ordered_images.is_empty() {
            let denominator = (ordered_images.len() as u64).saturating_add(1);
            for (index, key) in ordered_images.iter().enumerate() {
                let numerator = u64::from(u32::MAX)
                    .saturating_mul((index as u64).saturating_add(1));
                let image_id = u32::try_from(numerator / denominator).unwrap_or(u32::MAX);
                let inserted = self.used_image_ids.insert(image_id);
                debug_assert!(inserted, "even image-ID allocation must be unique");
                self.image_ids.insert(*key, image_id);
                #[cfg(test)]
                {
                    self.operation_counts.image_id_allocation_checks += 1;
                }
            }
            return;
        }

        for (index, key) in ordered_images.iter().copied().enumerate() {
            if self.image_ids.contains_key(&key) {
                continue;
            }
            if let Some(image_id) = self.image_id_between_neighbors(ordered_images, index) {
                let inserted = self.used_image_ids.insert(image_id);
                debug_assert!(inserted, "ordered image-ID allocation must be unique");
                self.image_ids.insert(key, image_id);
            } else {
                self.relabel_image_window(ordered_images, index, delete_batch);
            }
            #[cfg(test)]
            {
                self.operation_counts.image_id_allocation_checks += 1;
            }
        }
    }

    fn image_id_between_neighbors(
        &self,
        ordered_images: &[GraphicImageKey],
        index: usize,
    ) -> Option<u32> {
        let previous = ordered_images
            .get(..index)
            .unwrap_or_default()
            .iter()
            .rev()
            .find_map(|key| self.image_ids.get(key).copied());
        let next = ordered_images
            .get(index.saturating_add(1)..)
            .unwrap_or_default()
            .iter()
            .find_map(|key| self.image_ids.get(key).copied());
        match (previous, next) {
            (None, None) => Some(u32::MAX / 2),
            (None, Some(next)) => next.checked_sub(1).filter(|id| *id != 0),
            (Some(previous), None) => previous.checked_add(1),
            (Some(previous), Some(next))
                if previous.checked_add(1).is_some_and(|adjacent| adjacent < next) =>
            {
                Some(previous.saturating_add(next.saturating_sub(previous) / 2))
            }
            _ => None,
        }
    }

    fn relabel_image_window(
        &mut self,
        ordered_images: &[GraphicImageKey],
        insertion_index: usize,
        delete_batch: &mut Vec<u8>,
    ) {
        let Some(&inserted_key) = ordered_images.get(insertion_index) else {
            return;
        };
        let assigned = ordered_images
            .iter()
            .copied()
            .filter(|key| *key == inserted_key || self.image_ids.contains_key(key))
            .collect::<Vec<_>>();
        let Some(insertion_index) = assigned.iter().position(|key| *key == inserted_key) else {
            return;
        };
        let mut radius = 8_usize;
        let (window_start, window_end, lower, upper) = loop {
            let start = insertion_index.saturating_sub(radius);
            let end = insertion_index.saturating_add(radius).saturating_add(1).min(assigned.len());
            let lower = if start == 0 {
                0
            } else {
                assigned
                    .get(start.saturating_sub(1))
                    .and_then(|key| self.image_ids.get(key))
                    .copied()
                    .unwrap_or(0)
            };
            let upper = if end == assigned.len() {
                u32::MAX
            } else {
                assigned
                    .get(end)
                    .and_then(|key| self.image_ids.get(key))
                    .copied()
                    .unwrap_or(u32::MAX)
            };
            let count = end.saturating_sub(start);
            let available = u64::from(upper).saturating_sub(u64::from(lower)).saturating_sub(1);
            if available >= (count as u64).saturating_add(1).saturating_mul(4)
                || (start == 0 && end == assigned.len())
            {
                break (start, end, lower, upper);
            }
            radius = radius.saturating_mul(2);
        };

        let window = assigned.get(window_start..window_end).unwrap_or_default();
        let available = u64::from(upper).saturating_sub(u64::from(lower)).saturating_sub(1);
        let step = available / (window.len() as u64).saturating_add(1);
        debug_assert!(step > 0, "u32 image-ID space must fit the bounded active image set");
        let mut remapped = Vec::with_capacity(window.len());
        for key in window {
            if let Some(old_id) = self.image_ids.remove(key) {
                let removed = self.used_image_ids.remove(&old_id);
                debug_assert!(removed, "image ID set must track every mapping");
                remapped.push((*key, old_id, self.transmitted.remove(key).is_some()));
            }
        }
        let remapped_keys = remapped.iter().map(|(key, _, _)| *key).collect::<HashSet<_>>();
        self.placement_fingerprints
            .retain(|placement, _| !remapped_keys.contains(&placement.image));
        let mut deleted = remapped
            .iter()
            .filter_map(|(_, old_id, transmitted)| transmitted.then_some(*old_id))
            .collect::<Vec<_>>();
        deleted.sort_unstable();
        for old_id in deleted {
            append_delete_image(delete_batch, old_id);
        }
        for (offset, key) in window.iter().enumerate() {
            let raw_id = u64::from(lower)
                .saturating_add(step.saturating_mul((offset as u64).saturating_add(1)));
            let image_id = u32::try_from(raw_id).unwrap_or(u32::MAX);
            let inserted = self.used_image_ids.insert(image_id);
            debug_assert!(inserted, "relabelled image IDs must be unique");
            self.image_ids.insert(*key, image_id);
        }
    }

    fn image_id(&self, key: GraphicImageKey) -> Option<u32> {
        self.image_ids.get(&key).copied()
    }

    fn placement_id(&mut self, key: GraphicPlacementKey) -> u32 {
        if let Some(id) = self.placement_ids.get(&key) {
            return *id;
        }
        let (id, _allocation_checks) =
            allocate_id(&mut self.next_placement_id, &mut self.used_placement_ids);
        #[cfg(test)]
        {
            self.operation_counts.placement_id_allocation_checks += _allocation_checks;
        }
        self.placement_ids.insert(key, id);
        id
    }

    #[cfg(test)]
    fn reset_operation_counts(&mut self) {
        self.operation_counts = GraphicsOperationCounts::default();
    }
}

fn allocate_id(next: &mut u32, used: &mut HashSet<u32>) -> (u32, usize) {
    let mut checks = 0usize;
    loop {
        // Monotonic allocation preserves stable IDs while the maintained set
        // makes wraparound collision checks constant-time.
        let candidate = (*next).max(1);
        *next = candidate.wrapping_add(1).max(1);
        checks = checks.saturating_add(1);
        if used.insert(candidate) {
            return (candidate, checks);
        }
    }
}

#[cfg(test)]
#[path = "graphics_tests.rs"]
mod tests;
