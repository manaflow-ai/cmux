use super::*;

#[test]
fn chunks_round_trip_through_the_assembler() {
    let image: Vec<u8> = (0..(CHUNK_BYTES * 2 + 5)).map(|i| (i % 251) as u8).collect();
    let messages = chunks(&image, "public.png", "img");
    assert_eq!(messages.len(), 3);
    assert_eq!(messages[2].n, Some(3));
    let mut a = Assembler::new();
    assert_eq!(a.take(&messages[0]), Step::Partial);
    assert_eq!(a.take(&messages[1]), Step::Partial);
    assert_eq!(
        a.take(&messages[2]),
        Step::Complete { data: image, image_type: "public.png".into(), id: "img".into() }
    );
}

#[test]
fn chunks_refuse_empty_large_or_unknown_images() {
    assert!(chunks(&[], "public.png", "a").is_empty());
    assert!(chunks(&[1], "public.gif", "a").is_empty());
    assert!(chunks(&vec![0; MAXIMUM_BYTES + 1], "public.png", "a").is_empty());
}

#[test]
fn a_missing_chunk_fails_once_and_ignores_the_rest() {
    let image = vec![7u8; CHUNK_BYTES * 3];
    let messages = chunks(&image, "public.jpeg", "x");
    let mut a = Assembler::new();
    assert_eq!(a.take(&messages[0]), Step::Partial);
    assert_eq!(
        a.take(&messages[2]),
        Step::Failed { outcome: PasteImageOutcome::Incomplete, id: Some("x".into()) }
    );
    assert_eq!(a.take(&messages[1]), Step::Ignored);
    // A restart at chunk 0 takes it again.
    assert_eq!(a.take(&messages[0]), Step::Partial);
}

#[test]
fn bad_type_or_count_is_refused_and_a_missing_field_incomplete() {
    let mut m = chunks(&[1, 2, 3], "public.png", "y").remove(0);
    m.f = Some("public.gif".into());
    let mut a = Assembler::new();
    assert_eq!(
        a.take(&m),
        Step::Failed { outcome: PasteImageOutcome::Refused, id: Some("y".into()) }
    );
    m.f = Some("public.png".into());
    m.n = Some(MAXIMUM_CHUNKS + 1);
    assert_eq!(
        a.take(&m),
        Step::Failed { outcome: PasteImageOutcome::Refused, id: Some("y".into()) }
    );
    m.n = Some(1);
    m.s = Some("not base64!".into());
    assert_eq!(
        a.take(&m),
        Step::Failed { outcome: PasteImageOutcome::Incomplete, id: Some("y".into()) }
    );
}

#[test]
fn a_view_only_or_incapable_host_refuses_at_chunk_zero_only() {
    let messages = chunks(&vec![1; CHUNK_BYTES + 1], "public.png", "z");
    let mut a = Assembler::new();
    let caps = vec![PASTE_IMAGE_CAPABILITY.to_owned()];
    let refused = ChunkAnswer::Answer(Box::new(ScreenHostMessage::paste_image(
        PasteImageOutcome::Refused,
        Some("z".into()),
    )));
    assert_eq!(take_chunk(&mut a, &messages[0], true, &caps), refused);
    assert_eq!(take_chunk(&mut a, &messages[1], true, &caps), ChunkAnswer::Wait);
    assert_eq!(take_chunk(&mut a, &messages[0], false, &[]), refused);
    assert_eq!(take_chunk(&mut a, &messages[0], false, &caps), ChunkAnswer::Wait);
    assert!(matches!(take_chunk(&mut a, &messages[1], false, &caps), ChunkAnswer::Paste { .. }));
}
