use super::*;
use cmux_rd_proto::clipboard::ClipboardFile;

fn atoms() -> Atoms {
    Atoms {
        clipboard: 100,
        primary: 1,
        targets: 101,
        utf8: 102,
        text: 103,
        text_plain: 104,
        incr: 105,
        png: 107,
        uri_list: 108,
        gnome_files: 109,
        transfer: 106,
    }
}

fn text(t: &str) -> Owned {
    Owned::Text(t.as_bytes().into())
}

#[test]
fn targets_and_every_text_target_are_answered_while_this_host_owns_a_text() {
    let a = atoms();
    let owned = text("hi");
    assert_eq!(
        answer_for(&a, Some(&owned), a.targets),
        Answer::Targets(vec![
            a.targets,
            a.utf8,
            Atom::from(AtomEnum::STRING),
            a.text,
            a.text_plain
        ])
    );
    for target in [a.utf8, a.text, a.text_plain] {
        assert_eq!(answer_for(&a, Some(&owned), target), Answer::Data(a.utf8, b"hi"[..].into()));
    }
    assert_eq!(
        answer_for(&a, Some(&owned), Atom::from(AtomEnum::STRING)),
        Answer::Data(Atom::from(AtomEnum::STRING), b"hi"[..].into())
    );
    // A text is not an image or files.
    assert_eq!(answer_for(&a, Some(&owned), a.png), Answer::Refuse);
    assert_eq!(answer_for(&a, Some(&owned), a.uri_list), Answer::Refuse);
}

#[test]
fn an_unknown_target_or_nothing_owned_is_refused() {
    let a = atoms();
    assert_eq!(answer_for(&a, Some(&text("x")), 999), Answer::Refuse);
    assert_eq!(answer_for(&a, None, a.targets), Answer::Refuse);
    assert_eq!(answer_for(&a, None, a.utf8), Answer::Refuse);
}

#[test]
fn an_owned_image_answers_only_as_png() {
    let a = atoms();
    let owned = Owned::Png(b"\x89PNG"[..].into());
    assert_eq!(answer_for(&a, Some(&owned), a.targets), Answer::Targets(vec![a.targets, a.png]));
    assert_eq!(answer_for(&a, Some(&owned), a.png), Answer::Data(a.png, b"\x89PNG"[..].into()));
    assert_eq!(answer_for(&a, Some(&owned), a.utf8), Answer::Refuse);
}

#[test]
fn owned_files_answer_as_a_uri_list_gnome_files_and_their_paths() {
    let a = atoms();
    let paths = vec![PathBuf::from("/tmp/x/a b.txt"), PathBuf::from("/tmp/x/c.png")];
    let owned = Owned::files(&paths);
    let Answer::Targets(targets) = answer_for(&a, Some(&owned), a.targets) else { panic!() };
    assert_eq!(&targets[..3], &[a.targets, a.uri_list, a.gnome_files]);
    assert!(targets.contains(&a.utf8));
    assert_eq!(
        answer_for(&a, Some(&owned), a.uri_list),
        Answer::Data(a.uri_list, b"file:///tmp/x/a%20b.txt\r\nfile:///tmp/x/c.png\r\n"[..].into())
    );
    assert_eq!(
        answer_for(&a, Some(&owned), a.gnome_files),
        Answer::Data(
            a.gnome_files,
            b"copy\nfile:///tmp/x/a%20b.txt\nfile:///tmp/x/c.png"[..].into()
        )
    );
    assert_eq!(
        answer_for(&a, Some(&owned), a.utf8),
        Answer::Data(a.utf8, b"/tmp/x/a b.txt\n/tmp/x/c.png"[..].into())
    );
}

#[test]
fn uri_lists_and_gnome_lists_parse_to_local_paths() {
    let paths = vec![PathBuf::from("/a b/é.txt"), PathBuf::from("/c")];
    assert_eq!(parse_uris(uri_list(&paths).as_bytes()), paths);
    assert_eq!(parse_uris(gnome_copied_files(&paths).as_bytes()), paths);
    let mixed = b"# comment\r\nhttps://x/y\r\nfile:///z\r\n\r\ncut\n";
    assert_eq!(parse_uris(mixed), vec![PathBuf::from("/z")]);
}

#[test]
fn the_copy_s_target_order_tells_an_image_copy_from_a_text_copy() {
    let a = atoms();
    // A screenshot tool or a browser's Copy Image: the image first.
    let shot = offered_of(&a, &[a.targets, a.png, a.utf8]);
    assert_eq!((shot.image, shot.text, shot.image_first), (true, true, true));
    // An office suite copy: text first, a rendered image after it.
    let doc = offered_of(&a, &[a.targets, a.utf8, a.png]);
    assert_eq!((doc.image, doc.text, doc.image_first), (true, true, false));
    // A file manager copy: files, uri-list preferred over the GNOME list.
    let files = offered_of(&a, &[a.targets, a.gnome_files, a.uri_list, a.utf8]);
    assert_eq!(files.files, Some(a.uri_list));
    let gnome = offered_of(&a, &[a.gnome_files, a.utf8]);
    assert_eq!(gnome.files, Some(a.gnome_files));
    assert_eq!(offered_of(&a, &[a.utf8]).files, None);
}

#[test]
fn a_large_answer_goes_in_incr_parts() {
    assert!(whole(1000, 1 << 24));
    assert!(!whole(INCR_CHUNK + 1, 1 << 24));
    // A server without BIG-REQUESTS (256 KiB requests) gets parts sooner.
    assert!(!whole(INCR_CHUNK, 1 << 18));
}

#[test]
fn latin1_bytes_read_as_their_characters() {
    assert_eq!(text_of(b"caf\xe9".to_vec()), TextRead::Text("café".into()));
    assert_eq!(text_of("naïve".as_bytes().to_vec()), TextRead::Text("naïve".into()));
}

fn test_display() -> Option<String> {
    let display = std::env::var("CMUX_RD_X11_TEST_DISPLAY").ok();
    if display.is_none() {
        eprintln!("skipped: no CMUX_RD_X11_TEST_DISPLAY");
    }
    display
}

fn wait_change(board: &mut X11Clipboard, before: i64) {
    let deadline = Instant::now() + Duration::from_secs(2);
    while board.change_count() == before && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_ne!(board.change_count(), before, "the other app's copy is a change");
}

/// The round trip on a real X server: `CMUX_RD_X11_TEST_DISPLAY=:99 cargo test` (CI and the
/// fleet's Xvfb hosts); skipped where there is none.
#[test]
fn a_copy_on_one_connection_is_counted_and_read_on_another() {
    let Some(display) = test_display() else { return };
    let mut host = X11Clipboard::open(&display).expect("host clipboard");
    let mut other_app = X11Clipboard::open(&display).expect("other app's clipboard");
    let before = host.change_count();
    other_app.write_text("from another app ✓").expect("write");
    wait_change(&mut host, before);
    assert_eq!(host.read_text(1 << 20), TextRead::Text("from another app ✓".into()));
    // A text copy is not an image or files.
    assert_eq!(host.read_media(16 << 20), MediaRead::None);
    // The viewer's paste lands where any app reads it, and is not counted as a change here.
    let seen = other_app.change_count();
    host.write_text("from the viewer").expect("write");
    assert_eq!(other_app.read_text(1 << 20), TextRead::Text("from the viewer".into()));
    std::thread::sleep(Duration::from_millis(150));
    assert_eq!(host.change_count(), before + 1, "this host's own write is not a change");
    assert_ne!(other_app.change_count(), seen);
    assert_eq!(host.read_text(4), TextRead::TooLarge("from the viewer".len()));
}

/// An image larger than one request goes both ways in INCR parts; files land on disk and
/// read back. Same display as above.
#[test]
fn an_image_and_files_go_both_ways_on_a_real_display() {
    let Some(display) = test_display() else { return };
    let mut host = X11Clipboard::open(&display).expect("host clipboard");
    let mut other_app = X11Clipboard::open(&display).expect("other app's clipboard");
    let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
    png.extend((0..3_000_000usize).map(|i| (i * 7 % 253) as u8));
    let before = host.change_count();
    other_app.write_media(&ClipboardItem::Png(png.clone())).expect("write image");
    wait_change(&mut host, before);
    assert_eq!(host.read_media(16 << 20), MediaRead::Item(ClipboardItem::Png(png.clone())));
    assert_eq!(host.read_media(1000), MediaRead::TooLarge(png.len()));
    // An image copy offers no text.
    assert_eq!(host.read_text(1 << 20), TextRead::None);

    let files = vec![
        ClipboardFile { name: "notes é.txt".into(), data: b"hello".to_vec() },
        ClipboardFile { name: "big.bin".into(), data: vec![7; 600_000] },
    ];
    let before = other_app.change_count();
    host.write_media(&ClipboardItem::Files(files.clone())).expect("write files");
    wait_change(&mut other_app, before);
    assert_eq!(other_app.read_media(16 << 20), MediaRead::Item(ClipboardItem::Files(files)));
    let TextRead::Text(paths) = other_app.read_text(1 << 20) else { panic!("paths as text") };
    assert!(paths.ends_with("big.bin"), "{paths}");
}
