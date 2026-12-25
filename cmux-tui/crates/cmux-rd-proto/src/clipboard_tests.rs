use super::*;

fn text(t: &str) -> ClipboardItem {
    ClipboardItem::Text(t.into())
}

fn drain(s: &mut ClipboardSync) -> Vec<ClipboardPart> {
    let mut now = 0;
    let mut parts = Vec::new();
    while let Some(due) = s.next_deadline_us() {
        now = now.max(due);
        parts.extend(s.next_part(now));
    }
    parts
}

#[test]
fn a_short_text_is_one_whole_part() {
    let mut a = ClipboardSync::new();
    assert_eq!(a.offer("hello"), Offer::Queued(1));
    let parts = drain(&mut a);
    assert_eq!(
        parts,
        vec![ClipboardPart { seq: 1, text: "hello".into(), offset: None, total: None, kind: None }]
    );
    let mut b = ClipboardSync::new();
    assert_eq!(b.receive(parts[0].clone()), Ok(Some((1, text("hello")))));
}

#[test]
fn a_long_text_travels_in_paced_parts_and_joins_whole() {
    let text: String = (0..100_000).map(|i| ['a', 'é', '"', '\u{1}', '😀'][i % 5]).collect();
    let mut a = ClipboardSync::new();
    assert_eq!(a.offer(&text), Offer::Queued(1));
    // Pacing: a second part is not due within the interval.
    assert!(a.next_part(0).is_some());
    assert!(a.next_part(PART_INTERVAL_US - 1).is_none());
    let mut a = ClipboardSync::new();
    a.offer(&text);
    let parts = drain(&mut a);
    assert!(parts.len() > 1);
    let mut b = ClipboardSync::new();
    let mut out = None;
    for part in parts {
        let json_len = part.text.chars().map(escaped_len).sum::<usize>();
        assert!(json_len <= MAX_PART_ENCODED, "{json_len}");
        assert_eq!(part.total, Some(text.len() as u64));
        if let Some(done) = b.receive(part).expect("part") {
            out = Some(done);
        }
    }
    assert_eq!(out, Some((1, ClipboardItem::Text(text))));
}

#[test]
fn a_text_over_the_bound_is_refused_and_counted_never_truncated() {
    let mut a = ClipboardSync::new();
    let big = "x".repeat(MAX_CLIPBOARD_TEXT + 1);
    assert_eq!(a.offer(&big), Offer::TooLarge);
    assert!(a.next_part(0).is_none());
    assert_eq!(a.dropped().local_too_large, 1);
    assert_eq!(a.offer(&"x".repeat(MAX_CLIPBOARD_TEXT)), Offer::Queued(1));
    let mut b = ClipboardSync::new();
    let part = ClipboardPart {
        seq: 1,
        text: "x".into(),
        offset: Some(0),
        total: Some(MAX_CLIPBOARD_TEXT as u64 + 1),
        kind: None,
    };
    assert_eq!(b.receive(part), Err(PartError::TooLarge));
    let whole = ClipboardPart { seq: 2, text: big, offset: None, total: None, kind: None };
    assert_eq!(b.receive(whole), Err(PartError::TooLarge));
    assert_eq!(b.dropped().remote_too_large, 2);
}

#[test]
fn the_peers_text_is_not_sent_back() {
    let mut host = ClipboardSync::new();
    let mut viewer = ClipboardSync::new();
    viewer.offer("from viewer");
    for part in drain(&mut viewer) {
        host.receive(part).expect("part");
    }
    // The host's pasteboard now changes to the viewer's text: no echo.
    assert_eq!(host.offer("from viewer"), Offer::Unchanged);
    // The viewer reads its own clipboard again: still the same.
    assert_eq!(viewer.offer("from viewer"), Offer::Unchanged);
    // A real change goes out.
    assert_eq!(host.offer("from host"), Offer::Queued(1));
}

#[test]
fn a_newer_text_replaces_the_unsent_parts_of_an_older_one() {
    let mut a = ClipboardSync::new();
    a.offer(&"o".repeat(MAX_PART_ENCODED * 3));
    let first = a.next_part(0).expect("first part");
    assert_eq!(a.offer("new"), Offer::Queued(2));
    let rest = drain(&mut a);
    assert_eq!(
        rest,
        vec![ClipboardPart { seq: 2, text: "new".into(), offset: None, total: None, kind: None }]
    );
    let mut b = ClipboardSync::new();
    assert_eq!(b.receive(first), Ok(None));
    assert_eq!(b.receive(rest[0].clone()), Ok(Some((2, text("new")))));
}

#[test]
fn parts_out_of_order_or_malformed_are_dropped() {
    let mut b = ClipboardSync::new();
    let p = |seq, text: &str, offset, total| ClipboardPart {
        seq,
        text: text.into(),
        offset,
        total,
        kind: None,
    };
    assert_eq!(b.receive(p(1, "ab", Some(2), Some(4))), Err(PartError::OutOfOrder));
    assert_eq!(b.receive(p(1, "ab", Some(0), None)), Err(PartError::Invalid));
    assert_eq!(b.receive(p(2, "ab", Some(0), Some(4))), Ok(None));
    assert_eq!(b.receive(p(2, "abc", Some(2), Some(4))), Err(PartError::Invalid));
    assert_eq!(b.receive(p(3, "x", None, None)), Ok(Some((3, text("x")))));
    assert_eq!(b.receive(p(3, "y", None, None)), Err(PartError::OutOfOrder));
    assert_eq!(b.dropped().remote_invalid, 4);
}

#[test]
fn a_completed_peer_text_ends_a_local_text_being_sent() {
    let mut a = ClipboardSync::new();
    a.offer(&"o".repeat(MAX_PART_ENCODED * 3));
    a.next_part(0);
    assert!(a.sending());
    let peer = ClipboardPart { seq: 1, text: "peer".into(), offset: None, total: None, kind: None };
    assert_eq!(a.receive(peer), Ok(Some((1, text("peer")))));
    assert!(!a.sending());
    assert_eq!(a.offer("peer"), Offer::Unchanged);
}

fn png(len: usize) -> Vec<u8> {
    let mut p = b"\x89PNG\r\n\x1a\n".to_vec();
    p.extend((0..len).map(|i| (i * 31 % 251) as u8));
    p
}

fn send_all(a: &mut ClipboardSync, b: &mut ClipboardSync) -> Option<(u64, ClipboardItem)> {
    let mut out = None;
    for part in drain(a) {
        // The encoded size bound needs the typed control messages, which only the `serde` feature builds.
        #[cfg(feature = "serde")]
        {
            let json =
                serde_json::to_vec(&crate::control::Control::from(part.clone())).expect("json");
            assert!(json.len() <= MAX_PART_ENCODED + 160, "{}", json.len());
        }
        if let Some(done) = b.receive(part).expect("part") {
            out = Some(done);
        }
    }
    out
}

#[test]
fn an_image_travels_in_base64_parts_between_media_peers() {
    let image = png(300_000);
    let mut a = ClipboardSync::with_media(true);
    let mut b = ClipboardSync::with_media(true);
    assert_eq!(a.offer_item(ClipboardItem::Png(image.clone())), Offer::Queued(1));
    assert_eq!(send_all(&mut a, &mut b), Some((1, ClipboardItem::Png(image.clone()))));
    // No echo: b's pasteboard now holds the same image.
    assert_eq!(b.offer_item(ClipboardItem::Png(image)), Offer::Unchanged);
}

#[test]
fn files_travel_with_their_names_and_bytes() {
    let files = vec![
        ClipboardFile { name: "notes.txt".into(), data: b"hello".to_vec() },
        ClipboardFile { name: "empty".into(), data: Vec::new() },
        ClipboardFile { name: "photo é.jpg".into(), data: png(40_000) },
    ];
    let mut a = ClipboardSync::with_media(true);
    let mut b = ClipboardSync::with_media(true);
    assert_eq!(a.offer_item(ClipboardItem::Files(files.clone())), Offer::Queued(1));
    assert_eq!(send_all(&mut a, &mut b), Some((1, ClipboardItem::Files(files))));
}

#[test]
fn media_never_goes_to_or_is_taken_from_a_text_only_peer() {
    let mut a = ClipboardSync::new();
    assert_eq!(a.offer_item(ClipboardItem::Png(png(10))), Offer::Unsupported);
    assert!(!a.sending());
    let mut media = ClipboardSync::with_media(true);
    media.offer_item(ClipboardItem::Png(png(10)));
    let part = drain(&mut media).remove(0);
    assert_eq!(a.receive(part), Err(PartError::Invalid));
    // An unknown kind is refused even by a media peer.
    let mut b = ClipboardSync::with_media(true);
    let odd = ClipboardPart {
        seq: 1,
        text: "AA==".into(),
        offset: None,
        total: None,
        kind: Some("x".into()),
    };
    assert_eq!(b.receive(odd), Err(PartError::Invalid));
}

#[test]
fn media_over_the_bound_is_refused_both_ways() {
    let mut a = ClipboardSync::with_media(true);
    assert_eq!(a.offer_item(ClipboardItem::Png(vec![1; MAX_CLIPBOARD_MEDIA + 1])), Offer::TooLarge);
    assert_eq!(a.dropped().local_too_large, 1);
    let many = (0..=MAX_CLIPBOARD_FILES)
        .map(|i| ClipboardFile { name: format!("f{i}"), data: vec![] })
        .collect();
    assert_eq!(a.offer_item(ClipboardItem::Files(many)), Offer::TooLarge);
    let mut b = ClipboardSync::with_media(true);
    let big = ClipboardPart {
        seq: 1,
        text: "AAAA".into(),
        offset: Some(0),
        total: Some(u64::MAX),
        kind: Some(KIND_PNG.into()),
    };
    assert_eq!(b.receive(big), Err(PartError::TooLarge));
    // A files payload that claims more bytes than it carries, or more than the bound.
    let mut claim = Vec::new();
    claim.extend_from_slice(&1u16.to_be_bytes());
    claim.push(b'a');
    claim.extend_from_slice(&((MAX_CLIPBOARD_MEDIA as u64) + 1).to_be_bytes());
    assert_eq!(ClipboardItem::decode(KIND_FILES, claim), Err(ItemError::TooLarge));
}

#[test]
fn received_file_names_are_one_safe_component() {
    for bad in ["", ".", "..", "a/b", "../x", "a\\b", "a\0b", "a\nb"] {
        assert_eq!(safe_file_name(bad), None, "{bad:?}");
        let item = ClipboardItem::Files(vec![ClipboardFile { name: bad.into(), data: vec![] }]);
        let bytes = item.encode().expect("bytes");
        assert_eq!(ClipboardItem::decode(KIND_FILES, bytes), Err(ItemError::Invalid), "{bad:?}");
    }
    assert_eq!(safe_file_name(&"x".repeat(MAX_FILE_NAME + 1)), None);
    assert_eq!(safe_file_name("..hidden"), Some("..hidden".into()));
}

#[test]
fn a_repeated_received_name_gets_a_number() {
    let mut bytes = Vec::new();
    for _ in 0..3 {
        bytes.extend_from_slice(&5u16.to_be_bytes());
        bytes.extend_from_slice(b"a.txt");
        bytes.extend_from_slice(&0u64.to_be_bytes());
    }
    let Ok(ClipboardItem::Files(files)) = ClipboardItem::decode(KIND_FILES, bytes) else {
        panic!("files")
    };
    let names: Vec<_> = files.iter().map(|f| f.name.as_str()).collect();
    assert_eq!(names, ["a.txt", "a 2.txt", "a 3.txt"]);
}

#[test]
fn a_truncated_or_bad_base64_media_payload_is_dropped() {
    let mut b = ClipboardSync::with_media(true);
    let bad = ClipboardPart {
        seq: 1,
        text: "@@@".into(),
        offset: None,
        total: None,
        kind: Some(KIND_PNG.into()),
    };
    assert_eq!(b.receive(bad), Err(PartError::Invalid));
    let mut cut = vec![0, 9, b'a'];
    cut.extend_from_slice(&0u64.to_be_bytes());
    assert_eq!(ClipboardItem::decode(KIND_FILES, cut), Err(ItemError::Invalid));
    // A part of another kind cannot continue an image being joined.
    let mut a = ClipboardSync::with_media(true);
    a.offer_item(ClipboardItem::Png(png(60_000)));
    let mut parts = drain(&mut a);
    assert!(parts.len() > 2);
    let mut b = ClipboardSync::with_media(true);
    assert_eq!(b.receive(parts.remove(0)), Ok(None));
    let mut wrong = parts.remove(0);
    wrong.kind = None;
    assert_eq!(b.receive(wrong), Err(PartError::OutOfOrder));
}

#[test]
fn the_preferred_item_follows_what_a_copy_means() {
    use PreferredKind::*;
    // Finder: names as text and an icon, but the files are the copy.
    assert_eq!(preferred(true, true, true, false), Some(Files));
    // A screenshot or Copy Image: the image comes first.
    assert_eq!(preferred(false, true, true, true), Some(Png));
    // An editor or spreadsheet: the text first, a rendered image after it.
    assert_eq!(preferred(false, true, true, false), Some(Text));
    assert_eq!(preferred(false, true, false, false), Some(Png));
    assert_eq!(preferred(false, false, false, false), None);
}

#[test]
fn the_largest_media_item_fits_one_record_per_part_and_its_time_is_bounded() {
    let mut a = ClipboardSync::with_media(true);
    assert_eq!(a.offer_item(ClipboardItem::Png(vec![0xff; MAX_CLIPBOARD_MEDIA])), Offer::Queued(1));
    let mut parts = 0u64;
    let mut now = 0;
    while let Some(due) = a.next_deadline_us() {
        now = now.max(due);
        if let Some(part) = a.next_part(now) {
            assert!(part.text.len() <= MAX_PART_ENCODED);
            parts += 1;
        }
    }
    // 16 MiB in base64 is about 22.4 MB: 1366 parts, under 14 s at the pace.
    assert_eq!(parts, ((MAX_CLIPBOARD_MEDIA.div_ceil(3) * 4).div_ceil(MAX_PART_ENCODED)) as u64);
    assert!(now < 14_000_000, "{now}");
}
