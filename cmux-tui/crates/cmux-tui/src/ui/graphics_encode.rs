//! Zero-intermediate-allocation Kitty graphics protocol command and image encoders.

use base64::Engine as _;

use super::{
    CHUNK, GraphicData, GraphicFormat, GraphicImage, GraphicPlacement, PROCESSING_FENCE_ID_BASE,
    PROCESSING_FENCE_ID_COUNT, record_image_transmission,
};

/// Raw bytes per base64 chunk: `3072 / 3 * 4 == 4096 == CHUNK`.
/// Because 3072 is an exact multiple of 3, chunked direct encoding is
/// bit-for-bit identical to encoding the whole buffer and slicing by `CHUNK`.
const RAW_CHUNK: usize = (CHUNK / 4) * 3;

const BASE64_VALID: [bool; 256] = [
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, true, false, false, false, true, true, true, true, true, true,
    true, true, true, true, true, false, false, false, true, false, false, false, true, true, true,
    true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
    true, true, true, true, true, true, true, false, false, false, false, false, false, true, true,
    true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
    true, true, true, true, true, true, true, true, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false,
];

#[inline]
fn is_valid_base64_bytes(bytes: &[u8]) -> bool {
    bytes.iter().all(|&b| BASE64_VALID.get(usize::from(b)).copied().unwrap_or(false))
}

#[inline]
fn push_u32_ascii(out: &mut Vec<u8>, mut value: u32) {
    let mut buf = [0u8; 10];
    let mut i = buf.len();
    loop {
        i = i.saturating_sub(1);
        if let Some(slot) = buf.get_mut(i) {
            *slot = b'0'.saturating_add((value % 10) as u8);
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    if let Some(digits) = buf.get(i..) {
        out.extend_from_slice(digits);
    }
}

#[inline]
fn push_i32_ascii(out: &mut Vec<u8>, value: i32) {
    if value < 0 {
        out.push(b'-');
    }
    push_u32_ascii(out, value.unsigned_abs());
}

#[inline]
fn push_first_transmit_header(out: &mut Vec<u8>, image_id: u32, image: &GraphicImage, more: bool) {
    out.extend_from_slice(b"\x1b_Ga=t,t=d,f=");
    push_u32_ascii(out, u32::from(image.format.kitty_value()));
    out.extend_from_slice(b",i=");
    push_u32_ascii(out, image_id);
    if matches!(image.format, GraphicFormat::Rgb | GraphicFormat::Rgba) {
        out.extend_from_slice(b",s=");
        push_u32_ascii(out, image.width);
        out.extend_from_slice(b",v=");
        push_u32_ascii(out, image.height);
    }
    out.extend_from_slice(if more { b",q=2,m=1;" } else { b",q=2,m=0;" });
}

/// Append a Kitty graphics image transmission directly into `out`.
///
/// For raw pixel payloads (`GraphicData::Bytes`), encodes 3072-byte raw slices
/// straight into 4096-byte base64 chunks inside `out`, avoiding an intermediate
/// base64 `String`, redundant alphabet validation, per-chunk `format!` strings,
/// and double-copying.
pub(super) fn append_transmit_image(out: &mut Vec<u8>, image_id: u32, image: &GraphicImage) {
    match &image.data {
        GraphicData::Bytes(raw) => {
            record_image_transmission(image.key);
            if raw.is_empty() {
                return;
            }
            let total_b64 = raw.len().div_ceil(3).saturating_mul(4);
            let chunks = raw.len().div_ceil(RAW_CHUNK);
            // First header <= 64 bytes; continuation header (11) + ST (2) = 13 bytes/chunk.
            out.reserve(total_b64.saturating_add(chunks.saturating_mul(13)).saturating_add(64));

            let mut offset = 0usize;
            for (index, raw_chunk) in raw.chunks(RAW_CHUNK).enumerate() {
                offset = offset.saturating_add(raw_chunk.len());
                let more = offset < raw.len();
                if index == 0 {
                    push_first_transmit_header(out, image_id, image, more);
                } else {
                    out.extend_from_slice(if more { b"\x1b_Gq=2,m=1;" } else { b"\x1b_Gq=2,m=0;" });
                }
                let encoded_len = raw_chunk.len().div_ceil(3).saturating_mul(4);
                let start = out.len();
                out.resize(start.saturating_add(encoded_len), 0);
                if let Some(dst) = out.get_mut(start..) {
                    let written = base64::engine::general_purpose::STANDARD
                        .encode_slice(raw_chunk, dst)
                        .unwrap_or(0);
                    out.truncate(start.saturating_add(written));
                }
                out.extend_from_slice(b"\x1b\\");
            }
        }
        GraphicData::BrowserFrame(frame) => {
            append_transmit_base64(out, image_id, image, frame.data_b64.as_bytes());
        }
        #[cfg(test)]
        GraphicData::Base64(encoded) => {
            append_transmit_base64(out, image_id, image, encoded.as_bytes());
        }
    }
}

fn append_transmit_base64(
    out: &mut Vec<u8>,
    image_id: u32,
    image: &GraphicImage,
    b64_bytes: &[u8],
) {
    // Frame data from the daemon is written inside an APC string. Anything
    // outside the base64 alphabet could end that string and inject terminal
    // commands, so such an image is dropped.
    if !is_valid_base64_bytes(b64_bytes) {
        return;
    }
    record_image_transmission(image.key);
    if b64_bytes.is_empty() {
        return;
    }
    let chunks = b64_bytes.len().div_ceil(CHUNK);
    out.reserve(b64_bytes.len().saturating_add(chunks.saturating_mul(13)).saturating_add(64));

    let mut offset = 0usize;
    for (index, chunk) in b64_bytes.chunks(CHUNK).enumerate() {
        offset = offset.saturating_add(chunk.len());
        let more = offset < b64_bytes.len();
        if index == 0 {
            push_first_transmit_header(out, image_id, image, more);
        } else {
            out.extend_from_slice(if more { b"\x1b_Gq=2,m=1;" } else { b"\x1b_Gq=2,m=0;" });
        }
        out.extend_from_slice(chunk);
        out.extend_from_slice(b"\x1b\\");
    }
}

pub(super) fn append_place_image(
    out: &mut Vec<u8>,
    image_id: u32,
    placement_id: u32,
    placement: &GraphicPlacement,
) {
    out.reserve(128);
    out.extend_from_slice(b"\x1b7\x1b[");
    push_u32_ascii(out, u32::from(placement.rect.y.saturating_add(1)));
    out.push(b';');
    push_u32_ascii(out, u32::from(placement.rect.x.saturating_add(1)));
    out.extend_from_slice(b"H\x1b_Ga=p,i=");
    push_u32_ascii(out, image_id);
    out.extend_from_slice(b",p=");
    push_u32_ascii(out, placement_id);
    if let Some(source) = placement.source {
        out.extend_from_slice(b",x=");
        push_u32_ascii(out, source.x);
        out.extend_from_slice(b",y=");
        push_u32_ascii(out, source.y);
        out.extend_from_slice(b",w=");
        push_u32_ascii(out, source.width);
        out.extend_from_slice(b",h=");
        push_u32_ascii(out, source.height);
    }
    out.extend_from_slice(b",X=");
    push_u32_ascii(out, placement.x_offset);
    out.extend_from_slice(b",Y=");
    push_u32_ascii(out, placement.y_offset);
    if let Some(columns) = placement.columns {
        out.extend_from_slice(b",c=");
        push_u32_ascii(out, columns);
    }
    if let Some(rows) = placement.rows {
        out.extend_from_slice(b",r=");
        push_u32_ascii(out, rows);
    }
    out.extend_from_slice(b",z=");
    push_i32_ascii(out, placement.z);
    out.extend_from_slice(b",C=1,q=2;\x1b\\\x1b8");
}

pub(super) fn append_delete_placement(out: &mut Vec<u8>, image_id: u32, placement_id: u32) {
    out.reserve(48);
    out.extend_from_slice(b"\x1b_Ga=d,d=i,i=");
    push_u32_ascii(out, image_id);
    out.extend_from_slice(b",p=");
    push_u32_ascii(out, placement_id);
    out.extend_from_slice(b",q=2;\x1b\\");
}

pub(super) fn append_delete_image(out: &mut Vec<u8>, image_id: u32) {
    out.reserve(36);
    out.extend_from_slice(b"\x1b_Ga=d,d=I,i=");
    push_u32_ascii(out, image_id);
    out.extend_from_slice(b",q=2;\x1b\\");
}

pub(crate) fn processing_fence_id(submission: u64) -> u32 {
    let offset = (submission.wrapping_sub(1) % PROCESSING_FENCE_ID_COUNT) as u32;
    PROCESSING_FENCE_ID_BASE.saturating_add(offset)
}

/// Format a side-effect-free Kitty graphics processing fence directly onto the stack.
pub(crate) fn processing_fence_stack(id: u32) -> ([u8; 48], usize) {
    let mut buf = [0u8; 48];
    let mut len = 0usize;
    let prefix = b"\x1b_Gi=";
    if let Some(dst) = buf.get_mut(len..len.saturating_add(prefix.len())) {
        dst.copy_from_slice(prefix);
        len = len.saturating_add(prefix.len());
    }
    let mut digits = [0u8; 10];
    let mut i = digits.len();
    let mut v = id;
    loop {
        i = i.saturating_sub(1);
        if let Some(slot) = digits.get_mut(i) {
            *slot = b'0'.saturating_add((v % 10) as u8);
        }
        v /= 10;
        if v == 0 {
            break;
        }
    }
    if let Some(num) = digits.get(i..)
        && let Some(dst) = buf.get_mut(len..len.saturating_add(num.len()))
    {
        dst.copy_from_slice(num);
        len = len.saturating_add(num.len());
    }
    let suffix = b",s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";
    if let Some(dst) = buf.get_mut(len..len.saturating_add(suffix.len())) {
        dst.copy_from_slice(suffix);
        len = len.saturating_add(suffix.len());
    }
    (buf, len)
}

/// Append a side-effect-free graphics query after one submitted frame. Its
/// immediate reply confirms that the terminal parsed every preceding Kitty
/// graphics command. It does not report compositor presentation.
#[cfg(test)]
pub(crate) fn processing_fence(id: u32) -> Vec<u8> {
    let (buf, len) = processing_fence_stack(id);
    buf.get(..len).unwrap_or_default().to_vec()
}
