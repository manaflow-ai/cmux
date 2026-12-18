//! A photo's frame is drawn from its part before its bytes are read, so a
//! part without a size made the row jump when the photo landed. The owner
//! reads the size from the file it holds when the sender names none.
use super::image_size::image_size;
use super::*;
use attachments::{Piece, UploadDeclaration};
use cmux_conversation::Part;
use sha2::{Digest, Sha256};

fn setup() -> (ConversationStore, String) {
    let mut store = ConversationStore::open(None).unwrap();
    let people: Vec<Participant> = serde_json::from_value(json!([
        {"id": LOCAL_USER, "kind": "human", "display_name": "Me"},
        {"id": "agent_chief", "kind": "agent", "display_name": "Chief"}
    ]))
    .unwrap();
    let conversation = store.create("sizes", LOCAL_USER, "Chief", &people).unwrap().summary.id;
    (store, conversation)
}

/// A PNG's first bytes: signature, IHDR length and name, then the size.
fn png(width: u32, height: u32) -> Vec<u8> {
    let mut bytes = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR".to_vec();
    bytes.extend(width.to_be_bytes());
    bytes.extend(height.to_be_bytes());
    bytes.extend(b"\x08\x02\x00\x00\x00 the pixels are not read");
    bytes
}

/// A JPEG whose frame header sits behind an APP1 segment of `metadata` bytes.
fn jpeg(width: u16, height: u16, metadata: usize) -> Vec<u8> {
    let mut bytes = vec![0xff, 0xd8, 0xff, 0xe1];
    bytes.extend(u16::try_from(metadata + 2).unwrap().to_be_bytes());
    bytes.extend(std::iter::repeat_n(0x45, metadata));
    // DQT, then a progressive frame (SOF2).
    bytes.extend([0xff, 0xdb, 0x00, 0x04, 0x00, 0x00]);
    bytes.extend([0xff, 0xc2, 0x00, 0x11, 0x08]);
    bytes.extend(height.to_be_bytes());
    bytes.extend(width.to_be_bytes());
    bytes.extend([0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, 0xff, 0xda]);
    bytes
}

fn hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect()
}

fn upload(store: &mut ConversationStore, conversation: &str, bytes: &[u8], mime: &str) -> String {
    let declaration: UploadDeclaration = serde_json::from_value(json!({
        "sha256": hex(bytes), "byte_count": bytes.len(), "mime_type": mime, "name": "shot"
    }))
    .unwrap();
    let begun = store.attachment_begin(1, LOCAL_USER, conversation, &declaration).unwrap();
    let id = begun.upload.unwrap();
    store.attachment_chunk(1, &id, Piece::Original, 0, bytes).unwrap();
    store.attachment_commit(1, &id).unwrap();
    hex(bytes)
}

fn send(hash: &str, bytes: &[u8], mime: &str, size: Option<(u32, u32)>, key: &str) -> Op {
    Op::MessageSend {
        client_msg_id: key.into(),
        parts: vec![Part::Attachment {
            hash: hash.into(),
            name: "shot".into(),
            mime_type: mime.into(),
            byte_count: bytes.len() as u64,
            width: size.map(|size| size.0),
            height: size.map(|size| size.1),
            duration_ms: None,
            poster: None,
            preview: None,
        }],
        reply_to: None,
        answers: Vec::new(),
        answers_pending: Vec::new(),
        thread_root: None,
    }
}

fn sent_size(store: &mut ConversationStore, conversation: &str) -> (Option<u32>, Option<u32>) {
    let message = store.snapshot(conversation, 10).unwrap().1.pop().unwrap();
    match &message.parts[0] {
        Part::Attachment { width, height, .. } => (*width, *height),
        other => panic!("not an attachment: {other:?}"),
    }
}

#[test]
fn each_format_states_its_size() {
    assert_eq!(image_size(&png(640, 480)), Some((640, 480)));
    assert_eq!(image_size(&jpeg(4032, 3024, 60_000)), Some((4032, 3024)));
    assert_eq!(image_size(b"GIF89a\x40\x01\xf0\x00\xf7\x00\x00"), Some((320, 240)));
    // WebP: lossy, lossless and extended.
    let mut lossy =
        b"RIFF\x00\x00\x00\x00WEBPVP8 \x00\x00\x00\x00\x00\x00\x00\x9d\x01\x2a".to_vec();
    lossy.extend([0x20, 0x03, 0x58, 0x02]);
    assert_eq!(image_size(&lossy), Some((800, 600)));
    let mut lossless = b"RIFF\x00\x00\x00\x00WEBPVP8L\x00\x00\x00\x00\x2f".to_vec();
    lossless.extend((799_u32 | 599 << 14).to_le_bytes());
    assert_eq!(image_size(&lossless), Some((800, 600)));
    let mut extended = b"RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00".to_vec();
    extended.extend([0x1f, 0x03, 0x00, 0x57, 0x02, 0x00]);
    assert_eq!(image_size(&extended), Some((800, 600)));
}

#[test]
fn a_file_that_states_no_size_has_none() {
    assert_eq!(image_size(b""), None);
    assert_eq!(image_size(b"\x89PNG\r\n\x1a\nnot really pixels"), None);
    assert_eq!(image_size(&png(0, 480)), None);
    assert_eq!(image_size(&png(640, 200_000)), None);
    // A JPEG cut before its frame header, and one that reaches its pixels without one.
    assert_eq!(image_size(&jpeg(4032, 3024, 60_000)[..30_000]), None);
    assert_eq!(image_size(&[0xff, 0xd8, 0xff, 0xda, 0x00, 0x02]), None);
    assert_eq!(image_size(b"%PDF-1.7"), None);
}

#[test]
fn a_photo_sent_without_a_size_gets_the_images_own() {
    let (mut store, conversation) = setup();
    let bytes = png(1179, 2556);
    let hash = upload(&mut store, &conversation, &bytes, "image/png");
    store
        .apply_op(
            &conversation,
            "send-1",
            LOCAL_USER,
            &send(&hash, &bytes, "image/png", None, "send-1"),
        )
        .unwrap();
    assert_eq!(sent_size(&mut store, &conversation), (Some(1179), Some(2556)));
}

#[test]
fn the_same_send_again_is_a_replay() {
    let (mut store, conversation) = setup();
    let bytes = jpeg(4032, 3024, 2_000);
    let hash = upload(&mut store, &conversation, &bytes, "image/jpeg");
    let op = send(&hash, &bytes, "image/jpeg", None, "send-2");
    let first = store.apply_op(&conversation, "send-2", LOCAL_USER, &op).unwrap();
    let again = store.apply_op(&conversation, "send-2", LOCAL_USER, &op).unwrap();
    assert!(!first.replayed && again.replayed);
    assert_eq!(sent_size(&mut store, &conversation), (Some(4032), Some(3024)));
}

#[test]
fn a_senders_own_size_is_kept() {
    let (mut store, conversation) = setup();
    let bytes = png(1179, 2556);
    let hash = upload(&mut store, &conversation, &bytes, "image/png");
    let op = send(&hash, &bytes, "image/png", Some((590, 1278)), "send-3");
    store.apply_op(&conversation, "send-3", LOCAL_USER, &op).unwrap();
    assert_eq!(sent_size(&mut store, &conversation), (Some(590), Some(1278)));
}

#[test]
fn a_file_with_no_readable_size_is_sent_as_it_was() {
    let (mut store, conversation) = setup();
    // An image type whose bytes state no size here, and a file that is no image.
    let heic = b"\x00\x00\x00\x18ftypheic not read by the owner".to_vec();
    let hash = upload(&mut store, &conversation, &heic, "image/heic");
    store
        .apply_op(
            &conversation,
            "send-4",
            LOCAL_USER,
            &send(&hash, &heic, "image/heic", None, "send-4"),
        )
        .unwrap();
    assert_eq!(sent_size(&mut store, &conversation), (None, None));
    let text = png(10, 10);
    let hash = upload(&mut store, &conversation, &text, "text/plain");
    store
        .apply_op(
            &conversation,
            "send-5",
            LOCAL_USER,
            &send(&hash, &text, "text/plain", None, "send-5"),
        )
        .unwrap();
    assert_eq!(sent_size(&mut store, &conversation), (None, None));
}
