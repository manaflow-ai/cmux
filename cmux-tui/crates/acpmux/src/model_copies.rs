//! Model-sized copies of large images (`docs/prompt-uploads.md` section 6). There is no size cap
//! on a file sent with a prompt (Leo, 2026-10-26: "I ALREADY SAID WE NEED ARBITARRILY LARGE FILES
//! OF ANY TYPE"), so an image past what the model takes inline reaches the agent as a
//! `resource_link` to its path (`prompt_uploads.rs`). The agent can open it, but the model never
//! sees it. When the prompt is written to the agent, each such PNG also gets a copy sized for the
//! harness ([`limits`]): scaled so its long edge fits, as an inline image next to the link to the
//! original, while the prompt has inline room.
//!
//! - The copy is made only for the agent's `session/prompt`. The transcript and the queue keep the
//!   prompt as sent, and the record of what was written to the agent leaves the copy out
//!   ([`scrub_logged`]), so no copy's base64 reaches the log.
//! - A copy is made only while the turn is the machine's own: the prompt is written without one
//!   when a remote device took the turn, or a Stop came, while it was made (`hub/turns.rs`).
//! - A copy is saved next to its upload (`.model-<edge>.png`, a name no upload file can have) and
//!   goes with it when the upload is swept or cancelled. A retry or a restore reuses it.
//! - The PNG is read a row at a time and scaled by area averaging, so the original is never held
//!   in memory whatever its size.
//! - Only a finished upload of the prompt's own chat is read (`file_uploads::open_finished`).
//! - An image that cannot be copied (another type, a bad or interlaced PNG, no room) keeps only its
//!   link, as before. That is never a refusal.
//!
//!
//! An image sent inline (the composer's pasted or dropped picture, at its full size: Leo,
//! "What every coder should know about gamma"; claude-sr2-coord, 2026-11-17: "Composer image fit:
//! do it in Rust, not JS") is fitted the same way ([`fit_inline`]): a PNG or JPEG past the
//! model's edge or bytes is replaced in place by its copy scaled in linear light. That reads no
//! file, so it is done for every turn, a remote device's too. A link to an upload of the chat
//! written as a `file://` URI (the composer's link to a picture's original) gets a copy as a
//! resolved upload link does, unless the image block right before it is that picture already.
//!
//! WebP copies, and copies of JPEG uploads (whose EXIF orientation the copy must apply), come in
//! a follow-up.

use crate::hub::file_uploads;
use base64::Engine;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::io::BufReader;
use std::path::{Path, PathBuf};

/// The `initialize` feature of a daemon that fits a prompt's inline images to the model
/// ([`fit_inline`]) and cleans their metadata (`image_privacy.rs`): a client sends a pasted PNG or
/// JPEG as its own file only to one that lists it, and scales it itself for any other
/// (webviews `composer/imageWork.ts`). This daemon fits a prompt for a peer that does not list
/// it before forwarding it there (`server/peer_forward.rs`).
pub const FEATURE: &str = "fitsImages";

/// The `tEXt` chunk every copy carries (keyword, NUL, text), by which [`scrub_logged`] knows
/// its base64 in any shape a harness's line puts it.
const MARK: &[u8] = b"acpmux\0model-copy";

/// What a copy's base64 is replaced with in the log.
const OMITTED: &str = "(acpmux model-sized copy, not logged)";

/// The most pixels a copy is made from (about 1.5 s of decoding): a PNG past it, which no screen
/// makes, keeps only its link, so its decode never holds the prompt back. The file itself still
/// goes whatever its size.
const MAX_SOURCE_PIXELS: u64 = 100_000_000;

/// What a harness's model takes as one inline image.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    /// The longest edge, in pixels, the model reads at full detail.
    pub max_edge: u32,
    /// The most decoded bytes of one image (`prompt_uploads::INLINE_IMAGE_BYTES`).
    pub max_bytes: usize,
}

/// The table, by harness family:
/// - `claude`: 1568 px, the long edge past which Anthropic's API scales an image down, and at most
///   5 MiB of base64 an image.
/// - `codex`: 2048 px, the square OpenAI fits a high-detail image in.
/// - Any other family: Claude's numbers, the strictest of the two.
pub fn limits(family: Option<&str>) -> Limits {
    let max_bytes = crate::prompt_uploads::INLINE_IMAGE_BYTES;
    match family {
        Some("codex") => Limits { max_edge: 2048, max_bytes },
        _ => Limits { max_edge: 1568, max_bytes },
    }
}

/// `blocks` (a prompt as it is written to session `session`'s agent of `family`) with a
/// model-sized copy after each large PNG link to one of the chat's uploads (module docs).
/// Never fails. A block that gets no copy stays as it was.
pub async fn add(session: &str, family: Option<&str>, blocks: &[Value]) -> Vec<Value> {
    if !blocks.iter().any(|b| upload_png(session, b).is_some()) {
        return blocks.to_vec();
    }
    let (session, limits, owned) = (session.to_owned(), limits(family), blocks.to_vec());
    let fallback = owned.clone();
    tokio::task::spawn_blocking(move || add_blocking(&session, limits, owned))
        .await
        .unwrap_or(fallback)
}

/// `blocks` with each inline PNG or JPEG image past what the model of `family` takes (its long
/// edge or its bytes, [`limits`]) replaced by its copy scaled in linear light, as a PNG, in the
/// same place (module docs). Reads no file. Never fails: an image that cannot be decoded stays as
/// it was.
pub async fn fit_inline(family: Option<&str>, blocks: &[Value]) -> Vec<Value> {
    let limits = limits(family);
    if !blocks.iter().any(|b| inline_image(b).is_some()) {
        return blocks.to_vec();
    }
    let (owned, fallback) = (blocks.to_vec(), blocks.to_vec());
    tokio::task::spawn_blocking(move || fit_inline_blocking(limits, owned))
        .await
        .unwrap_or(fallback)
}

/// The params a request forwarded to `peer` carries: `params` (`{}` for none), with a prompt's
/// images fitted when the peer is on an older build. Such a peer writes a prompt's images to its
/// agent as they come, and the composer's full-size picture would pass the model's limits; its
/// agent family is not known here, so Claude's limits, the strictest, apply ([`FEATURE`]).
pub async fn peer_params(peer: &crate::peer::Peer, m: &str, params: &Value) -> Value {
    let mut p = if params.is_null() { json!({}) } else { params.clone() };
    if m == crate::rpc::method::SESSION_PROMPT
        && !peer.lists(FEATURE)
        && let Some(blocks) = p.get_mut("prompt").and_then(Value::as_array_mut)
    {
        *blocks = fit_inline(None, blocks).await;
    }
    p
}

/// [`fit_inline`], blocking.
pub fn fit_inline_blocking(limits: Limits, mut blocks: Vec<Value>) -> Vec<Value> {
    for block in &mut blocks {
        let Some(data) = inline_image(block) else { continue };
        let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data) else { continue };
        let Some((copy, _, _)) = fitted(&bytes, limits) else { continue };
        let data = base64::engine::general_purpose::STANDARD.encode(&copy);
        block.set_path(&["data"], json!(data));
        block.set_path(&["mimeType"], json!("image/png"));
    }
    blocks
}

/// The base64 of `block` when it is an inline image.
fn inline_image(block: &Value) -> Option<&str> {
    if block.get("type").and_then(Value::as_str) != Some("image") {
        return None;
    }
    block.get("data").and_then(Value::as_str).filter(|d| !d.is_empty())
}

/// The copy of PNG or JPEG `bytes` that fits `limits` (an encoded PNG and its size, upright as its
/// EXIF orientation says), or None when it already fits and is upright (or is not one of those,
/// or cannot be decoded). A turned picture is always copied: a model may not read the tag.
pub fn fitted(bytes: &[u8], limits: Limits) -> Option<(Vec<u8>, u32, u32)> {
    let jpeg = match crate::hub::prompt_images::sniffed_type(bytes)? {
        "image/png" => false,
        "image/jpeg" => true,
        _ => return None,
    };
    let (w, h) = if jpeg { jpeg_size(bytes)? } else { png_size(bytes)? };
    let turn = crate::image_privacy::orientation(bytes);
    if w.max(h) <= limits.max_edge && bytes.len() <= limits.max_bytes && turn == 1 {
        return None;
    }
    let mut edge = limits.max_edge;
    // A copy past `max_bytes` is made again, smaller, a few times.
    for _ in 0..6 {
        let made = if jpeg {
            downscale_jpeg(bytes, edge)?
        } else {
            downscale_oriented(std::io::Cursor::new(bytes), edge, turn)?
        };
        if made.0.len() <= limits.max_bytes {
            return Some(made);
        }
        edge = edge.min(made.1.max(made.2)) * 3 / 4;
    }
    None
}

/// [`add`], blocking.
fn add_blocking(session: &str, limits: Limits, blocks: Vec<Value>) -> Vec<Value> {
    // As `prompt_uploads::resolve` counts it: base64 images within the inline room, and the whole
    // prompt within one message.
    let size: usize = blocks.iter().map(|b| b.to_string().len()).sum();
    let room = crate::rpc::MAX_MESSAGE_BYTES.saturating_sub(size + (1 << 20));
    let inline: usize = blocks
        .iter()
        .filter(|b| b.get("type").and_then(Value::as_str) == Some("image"))
        .filter_map(|b| b.get("data").and_then(Value::as_str))
        .map(str::len)
        .sum();
    let prompt_room = crate::prompt_uploads::INLINE_PROMPT_BYTES.div_ceil(3) * 4;
    let mut left = prompt_room.saturating_sub(inline).min(room);
    let mut out: Vec<Value> = Vec::with_capacity(blocks.len());
    for block in blocks {
        // The composer's link to the original of the picture it sent just before: the model has
        // that picture already.
        let after_image = out.last().is_some_and(|b| inline_image(b).is_some());
        let copy = upload_png(session, &block).filter(|_| !after_image).and_then(|path| {
            // The note and the image block's own JSON are counted below, as written.
            let budget = limits.max_bytes.min(left.saturating_sub(4 << 10) / 4 * 3);
            // No room for even a small copy: the rest keep only their links.
            if budget < 64 << 10 {
                return None;
            }
            let (bytes, w, h) = copy_of(&path, limits.max_edge, budget)?;
            let data = base64::engine::general_purpose::STANDARD.encode(&bytes);
            let image = json!({"type": "image", "mimeType": "image/png", "data": data});
            let note = json!({"type": "text", "text": format!(
                "(The image above is {} scaled to {w}x{h} for you; the original is at that path.)",
                path.display()
            )});
            // Each block as it is serialized in the prompt, with its comma.
            let added = image.to_string().len() + note.to_string().len() + 2;
            left = left.checked_sub(added)?;
            Some([image, note])
        });
        out.push(block);
        out.extend(copy.into_iter().flatten());
    }
    out
}

/// `record` (what acpmux wrote to an agent, before it is logged) with the base64 of every
/// model-sized copy in it, in the ACP prompt or a harness's own line, replaced by a note.
pub fn scrub_logged(record: &mut Value) {
    match record {
        Value::String(s) if is_copy(s) => *s = OMITTED.to_owned(),
        Value::Array(items) => items.iter_mut().for_each(scrub_logged),
        Value::Object(map) => map.values_mut().for_each(scrub_logged),
        _ => {}
    }
}

/// Whether `s` is the base64 of a copy: a PNG whose first chunk after its header is [`MARK`].
fn is_copy(s: &str) -> bool {
    // The signature, IHDR (25 bytes) and the mark's chunk head, in whole base64 quanta.
    const HEAD: usize = (8 + 25 + 8 + MARK.len()).div_ceil(3) * 4;
    if s.len() < HEAD || !s.starts_with("iVBORw0KGgo") {
        return false;
    }
    let Ok(head) = base64::engine::general_purpose::STANDARD
        .decode(s.as_bytes().get(..HEAD).unwrap_or_default())
    else {
        return false;
    };
    head.get(33 + 4..33 + 8) == Some(b"tEXt") && head.get(41..41 + MARK.len()) == Some(MARK)
}

/// The path of the PNG or JPEG `block` links to, when it is a finished upload of chat `session`
/// that `prompt_uploads::resolve` put as a link (not inline), or a link the composer wrote itself
/// (`file://` and the upload's path, no type); either by the file's first bytes.
fn upload_png(session: &str, block: &Value) -> Option<PathBuf> {
    if block.get("type").and_then(Value::as_str) != Some("resource_link") {
        return None;
    }
    let mime = block.get("mimeType").and_then(Value::as_str);
    let copied = |m: &str| m == "image/png" || m == "image/jpeg";
    let resolved = block.pointer("/_meta/acpmux/uploadPath").and_then(Value::as_str);
    let path = match resolved {
        Some(path) if mime.is_some_and(copied) => PathBuf::from(path),
        Some(_) => return None,
        None if mime.is_none_or(copied) => {
            file_uri_path(block.get("uri").and_then(Value::as_str)?)?
        }
        None => return None,
    };
    let chat = file_uploads::session_dir(session)?;
    // `<uploads>/<chat>/<upload id>/<name>`, and nothing else.
    let ok = file_uploads::is_upload(&path)
        && path.parent().and_then(Path::parent) == Some(chat.as_path());
    if !ok {
        return None;
    }
    // What the file is by its first bytes, whatever the link says.
    let mut head = [0u8; 8];
    let mut file = file_uploads::open_finished(&path).ok()?;
    std::io::Read::read_exact(&mut file, &mut head).ok()?;
    crate::hub::prompt_images::sniffed_type(&head).is_some_and(copied).then_some(path)
}

/// How much of an upload is read for its EXIF orientation: a PNG's `eXIf` comes before its
/// pixels, a JPEG's APP1 within its first segments.
const ORIENTATION_HEAD: u64 = 1 << 20;

/// The path of a `file://` URI whose segments are percent-encoded (the composer's
/// `attachments.ts` `fileUri`). None for any other URI, or one that does not decode to UTF-8.
fn file_uri_path(uri: &str) -> Option<PathBuf> {
    let rest = uri.strip_prefix("file://")?;
    if !rest.starts_with('/') {
        return None;
    }
    let raw = rest.as_bytes();
    let mut out = Vec::with_capacity(raw.len());
    let mut at = 0;
    while let Some(&byte) = raw.get(at) {
        if byte == b'%' {
            let hex = std::str::from_utf8(raw.get(at + 1..at + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            at += 3;
        } else {
            out.push(byte);
            at += 1;
        }
    }
    Some(PathBuf::from(String::from_utf8(out).ok()?))
}

/// The copy of the PNG at `path` scaled to fit `max_edge` and `max_bytes` (an encoded PNG and its
/// size), from its saved copy if there is one. None when it cannot be made within them. Blocking.
fn copy_of(path: &Path, max_edge: u32, max_bytes: usize) -> Option<(Vec<u8>, u32, u32)> {
    let dir = path.parent()?;
    let mut edge = max_edge;
    // A copy past `max_bytes` is made again, smaller, a few times.
    for _ in 0..6 {
        let saved = dir.join(format!(".model-{edge}.png"));
        let made = match std::fs::read(&saved) {
            Ok(bytes) => png_size(&bytes).map(|(w, h)| (bytes, w, h)),
            Err(_) => {
                use std::io::Read as _;
                let mut head = Vec::new();
                let mut file = file_uploads::open_finished(path).ok()?;
                (&mut file).take(ORIENTATION_HEAD).read_to_end(&mut head).ok()?;
                let made = if crate::hub::prompt_images::sniffed_type(&head) == Some("image/jpeg") {
                    // A JPEG decodes whole (`downscale_jpeg`), within `MAX_SOURCE_PIXELS`.
                    file.read_to_end(&mut head).ok()?;
                    downscale_jpeg(&head, edge)?
                } else {
                    let turn = crate::image_privacy::orientation(&head);
                    let file = file_uploads::open_finished(path).ok()?;
                    downscale_oriented(BufReader::new(file), edge, turn)?
                };
                save(&saved, &made.0);
                Some(made)
            }
        };
        let (bytes, w, h) = made?;
        if bytes.len() <= max_bytes {
            return Some((bytes, w, h));
        }
        // Past the bytes (a noisy image, or one already within the edge): smaller again.
        edge = edge.min(w.max(h)) * 3 / 4;
    }
    None
}

/// Writes `bytes` to `path` whole or not at all ([`crate::config::write_atomic_unsynced`]: a
/// temporary name, owner-only, then a rename, and the copies of a writer stopped before its rename
/// removed). A copy that cannot be saved is made again next time. Under the held home it goes
/// through that folder (`home_fs`): a home replaced after the check never gets the copy (#41372
/// review F5).
fn save(path: &Path, bytes: &[u8]) {
    let _ = crate::config::write_atomic_unsynced(path, bytes);
}

/// A PNG's width and height from its header.
fn png_size(bytes: &[u8]) -> Option<(u32, u32)> {
    let reader = png::Decoder::new(std::io::Cursor::new(bytes)).read_info().ok()?;
    Some((reader.info().width, reader.info().height))
}

/// Whether a copy is made of a `w`x`h` image: not empty, and within [`MAX_SOURCE_PIXELS`].
fn copyable(w: u32, h: u32) -> bool {
    w > 0 && h > 0 && u64::from(w) * u64::from(h) <= MAX_SOURCE_PIXELS
}

/// The PNG read from `input` scaled down (never up) so its long edge is at most `max_edge`, by
/// area averaging in linear light, a row at a time, encoded as an 8-bit PNG (RGB, or RGBA when
/// it has alpha).
/// None for a PNG that is not valid or is interlaced (its rows come in passes).
pub fn downscale(input: impl std::io::Read, max_edge: u32) -> Option<(Vec<u8>, u32, u32)> {
    scale(input, max_edge, true, 1)
}

/// [`downscale`] without the [`MARK`] chunk, for a PNG that is not a model copy (a session's
/// icon, `cli/icon_fit.rs`).
pub fn downscale_unmarked(input: impl std::io::Read, max_edge: u32) -> Option<(Vec<u8>, u32, u32)> {
    scale(input, max_edge, false, 1)
}

/// [`downscale`], the copy turned upright by EXIF orientation `turn`.
fn downscale_oriented(
    input: impl std::io::Read,
    max_edge: u32,
    turn: u16,
) -> Option<(Vec<u8>, u32, u32)> {
    scale(input, max_edge, true, turn)
}

fn scale(
    input: impl std::io::Read,
    max_edge: u32,
    mark: bool,
    turn: u16,
) -> Option<(Vec<u8>, u32, u32)> {
    let mut decoder = png::Decoder::new(input);
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    // Only one row is held; the default 64 MiB limit is for the whole frame.
    decoder.set_limits(png::Limits { bytes: 256 << 20 });
    let mut reader = decoder.read_info().ok()?;
    let (w, h) = (reader.info().width, reader.info().height);
    if reader.info().interlaced || !copyable(w, h) {
        return None;
    }
    let (color, _) = reader.output_color_type();
    let (channels, alpha) = match color {
        png::ColorType::Grayscale => (1, false),
        png::ColorType::GrayscaleAlpha => (2, true),
        png::ColorType::Rgb => (3, false),
        png::ColorType::Rgba => (4, true),
        png::ColorType::Indexed => return None,
    };
    let (out_w, out_h) = cmux_image_linear::fit(w, h, max_edge);
    // Averaged in linear light (cmux_image_linear): text and thin lines keep their weight
    // instead of going darker. Colour is weighted by alpha, so a transparent pixel's colour,
    // which nobody sees, does not tint the opaque ones next to it.
    let mut scaler = cmux_image_linear::Downscaler::new(w, h, out_w, out_h, alpha);
    for _ in 0..h {
        let row = reader.next_row().ok()??;
        // `chunks_exact(channels)` gives only slices of `channels` bytes.
        scaler.push_row(row.data().chunks_exact(channels).take(w as usize).map(|px| match px {
            [g] => [*g, *g, *g, 255],
            [g, a] => [*g, *g, *g, *a],
            [r, g, b] => [*r, *g, *b, 255],
            [r, g, b, a] => [*r, *g, *b, *a],
            _ => [0; 4],
        }));
    }
    encode(scaler.finish(), out_w, out_h, alpha, turn, mark)
}

/// A JPEG's width and height from its frame header.
fn jpeg_size(bytes: &[u8]) -> Option<(u32, u32)> {
    let mut decoder = zune_jpeg::JpegDecoder::new(zune_core::bytestream::ZCursor::new(bytes));
    decoder.decode_headers().ok()?;
    let info = decoder.info()?;
    Some((u32::from(info.width), u32::from(info.height)))
}

/// The JPEG `bytes` scaled down (never up) so its long edge is at most `max_edge`, by area
/// averaging in linear light, encoded as an 8-bit RGB PNG ([`downscale`]). The frame is decoded
/// whole (zune-jpeg has no row reader): at most [`MAX_SOURCE_PIXELS`] of RGB. None for a JPEG
/// that does not decode.
pub fn downscale_jpeg(bytes: &[u8], max_edge: u32) -> Option<(Vec<u8>, u32, u32)> {
    let (w, h) = jpeg_size(bytes)?;
    if !copyable(w, h) {
        return None;
    }
    let options = zune_core::options::DecoderOptions::default()
        .jpeg_set_out_colorspace(zune_core::colorspace::ColorSpace::RGB)
        .set_max_width(1 << 16)
        .set_max_height(1 << 16);
    let mut decoder = zune_jpeg::JpegDecoder::new_with_options(
        zune_core::bytestream::ZCursor::new(bytes),
        options,
    );
    let rgb = decoder.decode().ok()?;
    let row = w as usize * 3;
    if rgb.len() < row * h as usize {
        return None;
    }
    let (out_w, out_h) = cmux_image_linear::fit(w, h, max_edge);
    let mut scaler = cmux_image_linear::Downscaler::new(w, h, out_w, out_h, false);
    for line in rgb.chunks_exact(row).take(h as usize) {
        scaler.push_row(line.chunks_exact(3).map(|p| match *p {
            [r, g, b] => [r, g, b, 255],
            _ => [0, 0, 0, 255],
        }));
    }
    encode(scaler.finish(), out_w, out_h, false, crate::image_privacy::orientation(bytes), true)
}

/// `pixels` (RGB, or RGBA with `alpha`), turned upright by EXIF orientation `turn`, as an 8-bit
/// PNG, carrying [`MARK`] with `mark`.
fn encode(
    pixels: Vec<u8>,
    out_w: u32,
    out_h: u32,
    alpha: bool,
    turn: u16,
    mark: bool,
) -> Option<(Vec<u8>, u32, u32)> {
    // Upright, as the EXIF orientation says the picture is seen (`image_privacy::orient`).
    let (pixels, out_w, out_h) =
        crate::image_privacy::orient(pixels, out_w, out_h, if alpha { 4 } else { 3 }, turn);
    let mut bytes = Vec::new();
    let mut encoder = png::Encoder::new(&mut bytes, out_w, out_h);
    encoder.set_color(if alpha { png::ColorType::Rgba } else { png::ColorType::Rgb });
    encoder.set_depth(png::BitDepth::Eight);
    let mut writer = encoder.write_header().ok()?;
    // Right after IHDR, so [`is_copy`] finds it at a fixed place.
    if mark {
        writer.write_chunk(png::chunk::tEXt, MARK).ok()?;
    }
    writer.write_image_data(&pixels).ok()?;
    writer.finish().ok()?;
    Some((bytes, out_w, out_h))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "model_copies_tests.rs"]
pub(crate) mod tests;
