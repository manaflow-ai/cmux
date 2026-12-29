//! Read-only reader of the macOS Messages database (`~/Library/Messages/chat.db`) for cmux's
//! opt-in Messages mirror.
//!
//! The mirror is off by default and nothing it reads leaves the Mac. This crate only reads: it
//! opens the database with `SQLITE_OPEN_READ_ONLY`, never writes, and never takes a write lock, so
//! Messages.app keeps owning the file. Reading the file needs Full Disk Access for the process
//! that opens it; without it `Reader::open` (`reader`) returns [`MirrorError::NotPermitted`] so the
//! UI can ask for the grant.
//!
//! Shapes:
//! - `Reader::threads` (`reader`): conversations (1:1 and group chats), newest activity first.
//! - `Reader::messages` (`reader`): one conversation's messages, oldest first, paged backwards by rowid.
//! - `Reader::since` (`reader`): messages newer than a rowid watermark, for live updates.
//! - [`send::send`]: sends a message to an existing chat through Messages.app (Automation).

mod date;
mod error;
mod model;
#[cfg(feature = "reader")]
mod reader;
pub mod send;
mod typedstream;

pub use date::apple_to_unix_ms;
pub use error::MirrorError;
pub use model::{Attachment, Message, Thread, ThreadPreview};
#[cfg(feature = "reader")]
pub use reader::{Reader, default_database_path};
pub use typedstream::decode_attributed_body;

#[cfg(test)]
mod feature_gate_tests {
    use std::path::PathBuf;

    #[test]
    fn lean_date_model_typedstream_and_error_work_without_reader_feature() {
        assert_eq!(crate::apple_to_unix_ms(0), None);
        assert_eq!(crate::apple_to_unix_ms(1), Some(978_307_201_000));
        let err = crate::MirrorError::Missing(PathBuf::from("/tmp/chat.db"));
        assert_eq!(err.code(), "missing");
        assert!(crate::decode_attributed_body(b"").is_none());
    }

    fn reference_decode_attributed_body(blob: &[u8]) -> Option<String> {
        let needle = b"NSString";
        let class_at = blob.windows(needle.len()).position(|w| w == needle)?;
        let after_class = class_at + needle.len();
        let window_end = blob.len().min(after_class + 16);
        let tag_offset = blob.get(after_class..window_end)?.iter().position(|&b| b == b'+')?;
        let mut cursor = after_class + tag_offset + 1;
        let head = *blob.get(cursor)?;
        cursor += 1;
        let length: i64 = match head {
            0x81 => {
                let bytes: [u8; 2] = blob.get(cursor..cursor + 2)?.try_into().ok()?;
                cursor += 2;
                i64::from(u16::from_le_bytes(bytes))
            }
            0x82 => {
                let bytes: [u8; 4] = blob.get(cursor..cursor + 4)?.try_into().ok()?;
                cursor += 4;
                i64::from(u32::from_le_bytes(bytes))
            }
            byte => {
                let v = i64::from(byte as i8);
                if v < 0 {
                    return None;
                }
                v
            }
        };
        let length = usize::try_from(length).ok()?;
        let end = cursor.checked_add(length)?;
        let bytes = blob.get(cursor..end)?;
        let text = String::from_utf8_lossy(bytes).into_owned();
        if text.is_empty() { None } else { Some(text) }
    }

    #[test]
    fn swar_typedstream_matches_reference_across_alignments_and_edge_cases() {
        let mut cases: Vec<Vec<u8>> = vec![
            b"".to_vec(),
            b"NSString".to_vec(),
            b"NNNNNNNNNSString\x01+\x02hi".to_vec(),
            b"NSStrinXNSString\x01+\x05hello".to_vec(),
            b"prefixNSString\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00+\x02ok".to_vec(),
            b"prefixNSString\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00+\x02no".to_vec(),
            b"NSString+\x00".to_vec(),
            b"NSString+\x80bad".to_vec(),
            b"NSString+\xffbad".to_vec(),
            b"NSString+\x03\xff\xfe!".to_vec(),
        ];
        // Every alignment 0..=24 before NSString, with false-positive 'N' bytes and 1/2/4-byte lengths
        for pad in 0..=24usize {
            let mut b1 = vec![b'N'; pad];
            b1.extend_from_slice(b"NSString\x01\x94\x84\x01+\x05hello");
            cases.push(b1);

            let mut b2 = vec![0x84u8; pad];
            b2.extend_from_slice(b"NSString\x01+\x81\x80\x00");
            b2.extend(std::iter::repeat_n(b'a', 128));
            cases.push(b2);

            let mut b4 = vec![b'x'; pad];
            b4.extend_from_slice(b"NSString\x01+\x82\x04\x00\x00\x00test");
            cases.push(b4);
        }
        // Deterministic pseudo-random fuzzing
        let mut state: u64 = 0x9e37_79b9_7f4a_7c15;
        for i in 0..250usize {
            let mut blob = Vec::with_capacity(64);
            let prefix_len = i % 37;
            for _ in 0..prefix_len {
                state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let byte = if (state >> 56).is_multiple_of(5) { b'N' } else { (state >> 48) as u8 };
                blob.push(byte);
            }
            if !i.is_multiple_of(3) {
                blob.extend_from_slice(b"NSString");
                let gap = (i / 3) % 18;
                blob.extend(std::iter::repeat_n(0x01u8, gap));
                blob.push(b'+');
                let payload_len = i % 15;
                blob.push(payload_len as u8);
                blob.extend(std::iter::repeat_n(b'z', payload_len.saturating_sub(i % 2)));
            }
            cases.push(blob);
        }

        for (idx, blob) in cases.iter().enumerate() {
            assert_eq!(
                crate::decode_attributed_body(blob),
                reference_decode_attributed_body(blob),
                "mismatch on case {idx}"
            );
        }
    }
}
