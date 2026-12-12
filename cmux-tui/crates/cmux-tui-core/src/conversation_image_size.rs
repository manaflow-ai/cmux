//! An image part with no `width`/`height` gets them from the image itself.
//!
//! A reader draws a photo's frame from the part before it has the bytes. The
//! phone's Chief shows a message at once and reads its photo after
//! (cmux-next-ios `ChiefDaemonBackend`): without dimensions the frame is a
//! guess (4:3) and the row changes height when the photo lands (Aziz,
//! 2026-12-11: "the rect frame has the image's real aspect ratio and when it
//! loads it takes the place"). The part's dimensions are the sender's to
//! declare and many senders do not (an agent's `conversation-attach`, a file
//! dropped on the Mac). The owner holds the bytes, so it reads the size from
//! the file's header when the message is sent. A sender's own values are
//! never replaced; a file the owner cannot read a size from stays as sent.
use super::*;
use cmux_conversation::{MAX_DIMENSION, Part};

/// What of a file the size is read from. Every format here states its size
/// in its first bytes, but a JPEG's can sit behind metadata (EXIF, a
/// thumbnail, a colour profile).
const HEAD_BYTES: usize = 512 * 1024;

/// The pixel size `head` (the first bytes of a PNG, GIF, JPEG or WebP)
/// declares, or `None` for another format or a header cut short.
pub(crate) fn image_size(head: &[u8]) -> Option<(u32, u32)> {
    let be32 = |at: usize| Some(u32::from_be_bytes(head.get(at..at + 4)?.try_into().ok()?));
    let be16 =
        |at: usize| Some(u32::from(u16::from_be_bytes(head.get(at..at + 2)?.try_into().ok()?)));
    let le16 =
        |at: usize| Some(u32::from(u16::from_le_bytes(head.get(at..at + 2)?.try_into().ok()?)));
    let le24 = |at: usize| {
        let bytes = head.get(at..at + 3)?;
        Some(u32::from(bytes[0]) | u32::from(bytes[1]) << 8 | u32::from(bytes[2]) << 16)
    };
    let size = if head.starts_with(b"\x89PNG\r\n\x1a\n") && head.get(12..16) == Some(b"IHDR") {
        (be32(16)?, be32(20)?)
    } else if head.starts_with(b"GIF87a") || head.starts_with(b"GIF89a") {
        (le16(6)?, le16(8)?)
    } else if head.starts_with(b"RIFF") && head.get(8..12) == Some(b"WEBP") {
        match head.get(12..16)? {
            // Lossy: a 14-bit width and height behind the frame's start code.
            b"VP8 " if head.get(23..26) == Some(&[0x9d, 0x01, 0x2a]) => {
                (le16(26)? & 0x3fff, le16(28)? & 0x3fff)
            }
            // Lossless: 14 bits each, minus one, packed behind the signature byte.
            b"VP8L" if head.get(20) == Some(&0x2f) => {
                let bits = u32::from_le_bytes(head.get(21..25)?.try_into().ok()?);
                ((bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1)
            }
            // Extended: the canvas, 24 bits each, minus one.
            b"VP8X" => (le24(24)? + 1, le24(27)? + 1),
            _ => return None,
        }
    } else if head.starts_with(&[0xff, 0xd8]) {
        jpeg_size(head, be16)?
    } else {
        return None;
    };
    let ok = |value: u32| (1..=MAX_DIMENSION).contains(&value);
    (ok(size.0) && ok(size.1)).then_some(size)
}

/// A JPEG's frame size: the first start-of-frame segment, past the others.
fn jpeg_size(head: &[u8], be16: impl Fn(usize) -> Option<u32>) -> Option<(u32, u32)> {
    let mut at = 2;
    loop {
        // Fill bytes may come before a marker.
        while head.get(at) == Some(&0xff) && head.get(at + 1) == Some(&0xff) {
            at += 1;
        }
        if head.get(at) != Some(&0xff) {
            return None;
        }
        let marker = *head.get(at + 1)?;
        match marker {
            // SOF0..SOF15, but not DHT (c4), JPG (c8) or DAC (cc).
            0xc0..=0xcf if !matches!(marker, 0xc4 | 0xc8 | 0xcc) => {
                return Some((be16(at + 7)?, be16(at + 5)?));
            }
            // Markers without a length.
            0x01 | 0xd0..=0xd8 => at += 2,
            // The image data begins, or the file ends: no frame header before it.
            0xd9 | 0xda => return None,
            _ => at += 2 + usize::try_from(be16(at + 2)?).ok()?,
        }
    }
}

impl ConversationStore {
    /// `op` with the size of every image part that named none, read from the
    /// bytes this owner holds; `None` when nothing changes. The same send
    /// again is rewritten the same way (the bytes of a hash never change), so
    /// its idempotent replay still matches.
    pub(crate) fn sized_image_parts(&self, op: &Op) -> Option<Op> {
        let (Op::MessageSend { parts, .. } | Op::MessageEdit { parts, .. }) = op else {
            return None;
        };
        let unsized_image = |part: &Part| match part {
            Part::Attachment { mime_type, width, height, .. } => {
                mime_type.to_ascii_lowercase().starts_with("image/")
                    && (width.is_none() || height.is_none())
            }
            _ => false,
        };
        if !parts.iter().any(unsized_image) {
            return None;
        }
        let mut sized = op.clone();
        let (Op::MessageSend { parts, .. } | Op::MessageEdit { parts, .. }) = &mut sized else {
            return None;
        };
        let mut changed = false;
        for part in parts.iter_mut().filter(|part| unsized_image(part)) {
            let Part::Attachment { hash, width, height, .. } = part else { continue };
            let Some(size) =
                self.attachments.blob_head(hash, HEAD_BYTES).as_deref().and_then(image_size)
            else {
                continue;
            };
            (*width, *height) = (Some(size.0), Some(size.1));
            changed = true;
        }
        changed.then_some(sized)
    }
}
