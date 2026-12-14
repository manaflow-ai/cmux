use super::*;

/// A `width` x `height` picture whose left `split` columns are black and the rest white.
fn split(width: u32, height: u32, split: u32) -> Rgb {
    let mut pixels = Vec::new();
    for _ in 0..height {
        for x in 0..width {
            let v = if x < split { 0 } else { 255 };
            pixels.extend_from_slice(&[v, v, v]);
        }
    }
    Rgb { width, height, pixels }
}

#[test]
fn a_picture_round_trips_through_png() {
    let picture = split(40, 20, 10);
    let decoded = decode(&encode(&picture).unwrap()).unwrap();
    assert_eq!((decoded.width, decoded.height), (40, 20));
    assert_eq!(decoded.pixels, picture.pixels);
}

#[test]
fn a_look_picture_encodes_as_jpeg() {
    let picture = split(40, 20, 10);
    let bytes = encode_jpeg(&picture).unwrap();
    assert!(bytes.starts_with(&[0xff, 0xd8]), "not a JPEG: {bytes:02x?}");
    assert!(bytes.ends_with(&[0xff, 0xd9]), "missing JPEG end marker");
}

#[test]
fn an_rgba_png_decodes_to_rgb() {
    let mut bytes = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut bytes, 2, 1);
        encoder.set_color(png::ColorType::Rgba);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&[1, 2, 3, 255, 4, 5, 6, 0]).unwrap();
    }
    let decoded = decode(&bytes).unwrap();
    assert_eq!(decoded.pixels, vec![1, 2, 3, 4, 5, 6]);
}

#[test]
fn shrink_keeps_the_aspect_and_never_enlarges() {
    let wide = split(2560, 1600, 100);
    let thumb = shrink(&wide, THUMB_WIDTH, None);
    assert_eq!((thumb.width, thumb.height), (320, 200));
    let look = shrink(&split(600, 1200, 1), LOOK_EDGE, Some(LOOK_EDGE));
    assert_eq!((look.width, look.height), (256, 512));
    let small = shrink(&split(100, 50, 1), FULL_WIDTH, None);
    assert_eq!((small.width, small.height), (100, 50));
}

#[test]
fn the_same_page_hashes_the_same_and_a_moved_one_does_not() {
    let a = split(800, 600, 200);
    let a_smaller = shrink(&a, 400, None);
    assert!(bits(dhash(&a), dhash(&a_smaller)) <= SAME);
    let b = split(800, 600, 600);
    assert!(bits(dhash(&a), dhash(&b)) > SAME);
}

#[test]
fn ui_files_are_the_ones_that_ask_for_a_frame() {
    for path in [
        "/w/webviews/src/App.tsx",
        "a/style.css",
        "index.html",
        "x/Sources/V.swift",
        "~/.config/cmux/cmux-next.json",
    ] {
        assert!(ui_path(path), "{path}");
    }
    for path in ["/w/README.md", "src/main.rs", "Cargo.lock", "notes.txt"] {
        assert!(!ui_path(path), "{path}");
    }
}

#[test]
fn a_finished_edit_or_shell_call_asks_and_others_do_not() {
    let edit = json!({"status": "completed", "locations": [{"path": "/w/App.tsx"}]});
    assert_eq!(trigger_of(Some("edit"), &edit), Some("edit"));
    assert_eq!(trigger_of(None, &edit), Some("edit"));
    let running = json!({"status": "in_progress", "locations": [{"path": "/w/App.tsx"}]});
    assert_eq!(trigger_of(Some("edit"), &running), None);
    let read = json!({"status": "completed", "locations": [{"path": "/w/App.tsx"}]});
    assert_eq!(trigger_of(Some("read"), &read), None);
    let rust = json!({"status": "completed", "rawInput": {"file_path": "/w/main.rs"}});
    assert_eq!(trigger_of(Some("edit"), &rust), None);
    let shell = json!({"status": "completed", "rawInput": {"command": "bun run build"}});
    assert_eq!(trigger_of(Some("execute"), &shell), Some("build"));
    let diff = json!({"status": "completed", "content": [{"type": "diff", "path": "/w/a.css"}]});
    assert_eq!(trigger_of(None, &diff), Some("edit"));
}

#[test]
fn a_frame_index_round_trips() {
    let frame = Frame {
        index: 2,
        seq: 9,
        trigger: "edit".into(),
        at: 1,
        width: 1280,
        height: 800,
        distance: 0.25,
        moved: 0.5,
        hash: u64::MAX,
        url: None,
        shape: Some(7),
        change: Some("+1 -1 +h1 Saved -h1 Save".into()),
    };
    let bytes = serde_json::to_vec(&vec![frame.clone()]).unwrap();
    let back: Vec<Frame> = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(back, vec![frame]);
}

/// The same picture is dropped unless the page's outline changed under it; with no outline on
/// either side it is pixel-only, as before.
#[test]
fn the_same_picture_is_kept_only_when_its_outline_changed() {
    let session = "ses_turn_frames_outline";
    let dir = tempfile::tempdir().unwrap();
    let picture = split(64, 32, 16);
    let outline = |lines: &[&str]| shape::of_lines(lines.iter().map(|l| (*l).to_owned()).collect());
    let first = Frame {
        index: 0,
        seq: 1,
        trigger: "turn-start".into(),
        at: 1,
        width: 64,
        height: 32,
        distance: 0.0,
        moved: 0.0,
        hash: dhash(&picture),
        url: None,
        shape: None,
        change: None,
    };
    let turn = Turn { id: "t1".into(), live: true, frames: vec![first], ..Default::default() };
    turns().insert(session.to_owned(), turn);
    shape::kept(session, "t1", Some(outline(&["h1 Draft", "button Save"])));
    let same = Some(outline(&["h1 Draft", "button Save"]));
    assert_eq!(keep(session, "t1", dir.path(), &picture, "edit", None, same), None);
    assert_eq!(keep(session, "t1", dir.path(), &picture, "edit", None, None), None);
    let saved = Some(outline(&["h1 Draft", "button Saved"]));
    let frame = keep(session, "t1", dir.path(), &picture, "edit", None, saved.clone()).unwrap();
    assert_eq!(frame.index, 1);
    assert_eq!(frame.change.as_deref(), Some("+1 -1 +button Saved -button Save"));
    assert_eq!(frame.shape, saved.as_ref().map(|s| s.hash));
    assert_eq!(read_index(dir.path())[1].change, frame.change);
    // The kept frame is the new last: the same outline again is dropped.
    assert_eq!(keep(session, "t1", dir.path(), &picture, "turn-end", None, saved), None);
    remove_session(session);
}

#[test]
fn a_chat_with_no_turn_reads_no_frames() {
    let reply = read("ses_no_turn_frames", &json!({"sinceSeq": 4}));
    assert_eq!(reply["frames"], json!([]));
    assert_eq!(reply["seq"], json!(4));
    assert_eq!(reply["live"], json!(false));
}

#[test]
fn customizing_the_app_is_told_from_paths_and_commands() {
    let settings = json!({"rawInput": {"file_path": "/Users/x/cmux-next.json"}});
    assert!(customizes_app(&settings));
    let run = json!({"rawInput": {"command": "cmux customize use dir:/w --watch"}});
    assert!(customizes_app(&run));
    let other = json!({"rawInput": {"command": "cargo test"}, "locations": [{"path": "/w/a.rs"}]});
    assert!(!customizes_app(&other));
}

fn live_turn(id: &str) -> Turn {
    Turn {
        id: id.to_owned(),
        workspace: "w".to_owned(),
        frames: Vec::new(),
        live: true,
        capturing: false,
        again: None,
        ending: false,
        settle_waiter: None,
        debounce: 0,
        kinds: HashMap::new(),
        chrome: false,
        simulator: false,
        cwd: PathBuf::from("/elsewhere"),
        touched: Vec::new(),
        mac_app: None,
    }
}

#[test]
fn a_live_build_asks_for_a_build_frame_of_the_running_turn() {
    let session = "rfd0152-built-running";
    turns().insert(session.to_owned(), live_turn("t1"));
    let reply = built(Some(session), "rust", None);
    assert_eq!(reply["asked"], true, "{reply}");
    assert_eq!(reply["turnId"], "t1");
    let all = turns();
    let turn = &all[session];
    // A live build changes the app itself: its window is the fallback page.
    assert!(turn.chrome);
    // A pending edit frame of the same burst is this one.
    assert_eq!(turn.debounce, 1);
}

#[test]
fn a_live_build_with_no_running_turn_takes_nothing() {
    assert_eq!(built(Some("rfd0152-built-none"), "swift", None)["asked"], false);
    let session = "rfd0152-built-ended";
    let mut ended = live_turn("t2");
    ended.live = false;
    turns().insert(session.to_owned(), ended);
    let reply = built(Some(session), "chromium", None);
    assert_eq!(reply["asked"], false);
    assert!(!turns()[session].chrome, "an ended turn is left as it was");
}

#[test]
fn a_live_build_from_an_unknown_source_is_refused() {
    let session = "rfd0152-built-unknown";
    turns().insert(session.to_owned(), live_turn("t3"));
    let reply = built(Some(session), "gradle", None);
    assert_eq!(reply["asked"], false);
    assert!(reply["reason"].as_str().unwrap().contains("rust"), "{reply}");
    assert!(!turns()[session].chrome);
}

#[test]
fn a_turn_worked_in_a_tree_by_its_folder_or_a_path_it_named() {
    let tree = Path::new("/w/cmux");
    assert!(worked_in(tree, Path::new("/w/cmux/webviews"), &[]));
    assert!(worked_in(tree, Path::new("/home/me"), &["/w/cmux/a.rs".to_owned()]));
    assert!(worked_in(tree, Path::new("/w"), &["cmux/b.swift".to_owned()]));
    assert!(!worked_in(tree, Path::new("/w/cmux-other"), &["/w/cmux2/a.rs".to_owned()]));
    assert!(!worked_in(Path::new("/"), Path::new("/w/cmux"), &[]), "/ is no tree");
    assert!(!worked_in(Path::new("cmux"), Path::new("/w/cmux"), &[]), "nor a relative one");
}

#[test]
fn a_live_build_reaches_every_chat_that_worked_in_its_tree() {
    let (own, other, away) = ("rfd0152-tree-own", "rfd0152-tree-other", "rfd0152-tree-away");
    let tree = Path::new("/rfd0152/tree");
    turns().insert(own.to_owned(), live_turn("o1"));
    let mut editing = live_turn("e1");
    editing.touched.push("/rfd0152/tree/webviews/a.tsx".to_owned());
    turns().insert(other.to_owned(), editing);
    turns().insert(away.to_owned(), live_turn("a1"));
    let reply = built(Some(own), "rust", Some(tree));
    assert_eq!(reply["asked"], true, "{reply}");
    assert_eq!(reply["turnId"], "o1", "the loop's own chat is named first");
    let asked: Vec<&str> = reply["chats"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["sessionId"].as_str().unwrap())
        .collect();
    assert!(asked.contains(&own) && asked.contains(&other), "{reply}");
    assert!(!asked.contains(&away), "a chat that never touched the tree gets none: {reply}");
    assert!(turns()[other].chrome);
    assert!(!turns()[away].chrome);
}

#[test]
fn a_loop_from_a_plain_terminal_reaches_the_chats_in_its_tree() {
    let session = "rfd0152-tree-terminal";
    let mut turn = live_turn("p1");
    turn.cwd = PathBuf::from("/rfd0152/plain/cmux-tui");
    turns().insert(session.to_owned(), turn);
    let reply = built(None, "swift", Some(Path::new("/rfd0152/plain")));
    assert_eq!(reply["asked"], true, "{reply}");
    assert_eq!(reply["turnId"], Value::Null);
    assert_eq!(reply["chats"][0]["turnId"], "p1");
    let none = built(None, "swift", Some(Path::new("/rfd0152/nobody")));
    assert_eq!(none["asked"], false);
    assert!(none["reason"].as_str().unwrap().contains("tree"), "{none}");
}

#[test]
fn window_frames_follow_the_swift_live_build_only_while_its_socket_is_there() {
    let home = tempfile::tempdir().unwrap();
    assert_eq!(live_socket(home.path()), None);
    let named = home.path().join(LIVE_PREVIEW);
    std::fs::create_dir_all(named.parent().unwrap()).unwrap();
    let socket = home.path().join("cmux-debug-swift-ui.sock");
    std::fs::write(&named, json!({"socket": socket, "tag": "swift-ui"}).to_string()).unwrap();
    assert_eq!(live_socket(home.path()), None, "a stale name whose socket is gone");
    std::fs::write(&socket, b"").unwrap();
    assert_eq!(live_socket(home.path()), Some(socket));
    std::fs::write(&named, b"{\"socket\": \"\"}").unwrap();
    assert_eq!(live_socket(home.path()), None);
}

#[test]
fn driving_the_simulator_is_told_from_commands_and_ios_swift_paths() {
    for command in [
        "xcrun simctl launch booted dev.cmux.ios",
        "xcodebuild -scheme App -sdk iphonesimulator build",
        "xcodebuild test -destination 'platform=iOS Simulator,name=iPhone 17'",
    ] {
        assert!(drives_simulator(&json!({"rawInput": {"command": command}})), "{command}");
    }
    let edit = json!({"locations": [{"path": "/w/cmux-next-ios/App/RootView.swift"}]});
    assert!(drives_simulator(&edit));
    let ios = json!({"rawInput": {"file_path": "/w/ios/Sources/Feed.swift"}});
    assert!(drives_simulator(&ios));
    let mac = json!({"locations": [{"path": "/w/Packages/macOS/CmuxNext/Sources/Tabs/Bar.swift"}]});
    assert!(!drives_simulator(&mac));
    let web =
        json!({"rawInput": {"command": "bun run build"}, "locations": [{"path": "/w/ios/x.tsx"}]});
    assert!(!drives_simulator(&web));
}

/// A stand-in `xcrun` that copies a fixture PNG to its last argument (`simctl io booted screenshot
/// --type=png OUT`), and one that fails as simctl does with no simulator booted.
#[cfg(unix)]
#[test]
fn a_simulator_capture_reads_back_the_png_simctl_wrote_and_fails_without_one() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = std::env::temp_dir().join(format!("acpmux-sim-shot-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let fixture = dir.join("screen.png");
    std::fs::write(&fixture, encode(&split(1179, 2556, 600)).unwrap()).unwrap();
    let booted = dir.join("xcrun-booted");
    std::fs::write(
        &booted,
        format!(
            "#!/bin/sh\n[ \"$1 $2 $3 $4 $5\" = 'simctl io booted screenshot --type=png' ] || exit 3\ncp '{}' \"$6\"\n",
            fixture.display()
        ),
    )
    .unwrap();
    let none = dir.join("xcrun-none");
    std::fs::write(&none, "#!/bin/sh\necho 'No devices are booted.' >&2\nexit 149\n").unwrap();
    for script in [&booted, &none] {
        std::fs::set_permissions(script, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
    let (out, booted_c, none_c) = (dir.join("out.png"), booted.clone(), none.clone());
    let (ok, missing) = runtime.block_on(async move {
        tokio::task::spawn_blocking(move || {
            let ok = simulator_shot_with(booted_c.as_os_str(), &out)
                && decode(&std::fs::read(&out).unwrap())
                    .is_some_and(|p| (p.width, p.height) == (1179, 2556));
            let _ = std::fs::remove_file(&out);
            (ok, simulator_shot_with(none_c.as_os_str(), &out))
        })
        .await
        .unwrap()
    });
    let _ = std::fs::remove_dir_all(&dir);
    assert!(ok, "the booted simulator's picture reads back");
    assert!(!missing, "no simulator booted: no frame");
}

/// The duress number for a simulator frame: the daemon's own work on one 1179x2556 capture (decode,
/// dHash, 1280 and 320 px encodes), what each frame costs beyond simctl itself.
#[test]
#[ignore = "measurement: cargo test -p acpmux --lib --release simulator_frame_cost -- --ignored --nocapture"]
fn simulator_frame_cost() {
    let bytes = encode(&split(1179, 2556, 600)).unwrap();
    let rounds = 20;
    let started = std::time::Instant::now();
    for _ in 0..rounds {
        let picture = decode(&bytes).unwrap();
        let _ = dhash(&picture);
        let _ = encode(&shrink(&picture, FULL_WIDTH, None)).unwrap();
        let _ = encode(&shrink(&picture, THUMB_WIDTH, None)).unwrap();
    }
    let each = started.elapsed() / rounds;
    println!("simulator frame: {} KB in, {each:?} of daemon CPU each", bytes.len() / 1024);
}

#[test]
fn a_replaced_capture_worker_leaves_the_new_turns_queue_and_busy_flag_alone() {
    let session = "turn-frames-replaced-worker";
    let mut old = live_turn("old");
    old.capturing = true;
    turns().insert(session.to_owned(), old);
    let mut calls = Vec::new();
    run_captures(session, "old", "edit", |trigger| {
        calls.push(trigger);
        if trigger == "edit" {
            let mut new = live_turn("new");
            new.capturing = true;
            new.again = Some("turn-end");
            turns().insert(session.to_owned(), new);
        }
    });
    assert_eq!(calls, ["edit"]);
    let mut all = turns();
    let new = all.remove(session).unwrap();
    assert_eq!(new.again, Some("turn-end"));
    assert!(new.capturing);
}

#[test]
fn a_delayed_request_cannot_enqueue_a_capture_on_a_replacement_turn() {
    let session = "turn-frames-stale-request";
    let mut new = live_turn("new");
    new.capturing = true;
    new.again = Some("build");
    turns().insert(session.to_owned(), new);
    ask(session, "old", "turn-end");
    let new = turns().remove(session).unwrap();
    assert_eq!(new.again, Some("build"));
    assert!(new.capturing);
}

#[test]
fn the_current_worker_drains_its_end_frame_and_releases_its_own_queue() {
    let session = "turn-frames-current-worker";
    let mut turn = live_turn("current");
    turn.capturing = true;
    turns().insert(session.to_owned(), turn);
    let mut calls = Vec::new();
    run_captures(session, "current", "edit", |trigger| {
        calls.push(trigger);
        if trigger == "edit" {
            ask(session, "current", "turn-end");
            ask(session, "current", "build");
        }
    });
    let turn = turns().remove(session).unwrap();
    assert_eq!(calls, ["edit", "turn-end"]);
    assert_eq!(turn.again, None);
    assert!(!turn.capturing);
}

#[test]
fn a_delayed_build_cannot_queue_after_the_turn_ends() {
    let session = "turn-frames-stale-build";
    let mut turn = live_turn("ended");
    turn.live = false;
    turn.capturing = true;
    turns().insert(session.to_owned(), turn);
    ask(session, "ended", "build");
    let turn = turns().remove(session).unwrap();
    assert_eq!(turn.again, None);
    assert!(turn.capturing);
}

#[test]
fn history_reads_a_committed_current_frame_before_the_index_is_written() {
    let session = "turn-frames-history-current";
    let dir = tempfile::tempdir().unwrap();
    let mut turn = live_turn("t1");
    turn.live = false;
    let frame = Frame {
        index: 0,
        seq: 8,
        trigger: "turn-end".into(),
        at: 1,
        width: 1,
        height: 1,
        distance: 0.0,
        moved: 0.0,
        hash: 0,
        url: None,
        shape: None,
        change: None,
    };
    turn.frames.push(frame);
    let path = turn_dir(dir.path(), session, "t1").unwrap();
    std::fs::create_dir_all(&path).unwrap();
    std::fs::write(path.join("0.thumb.png"), b"thumbnail").unwrap();
    turns().insert(session.to_owned(), turn);
    let reply = read_at(dir.path(), session, &json!({"turnId": "t1"}));
    turns().remove(session);
    assert_eq!(reply["frames"][0]["seq"], 8);
    assert_eq!(reply["pending"], false);
}

#[test]
fn an_ended_turn_reports_pending_until_its_final_capture_has_settled() {
    let session = "turn-frames-history-pending";
    let dir = tempfile::tempdir().unwrap();
    let mut turn = live_turn("t1");
    turn.live = false;
    turn.ending = true;
    turns().insert(session.to_owned(), turn);
    let history = || read_at(dir.path(), session, &json!({"turnId": "t1"}));
    let latest = || read_at(dir.path(), session, &json!({"sinceSeq": 0}));
    assert_eq!(history()["pending"], true);
    assert_eq!(latest()["live"], false);
    assert_eq!(latest()["pending"], true);
    let mut receiver = pending_capture(session, "t1").unwrap();
    {
        let mut all = turns();
        let turn = all.get_mut(session).unwrap();
        turn.ending = false;
        turn.capturing = true;
        turn.notify_settled();
    }
    assert!(!receiver.has_changed().unwrap());
    assert_eq!(history()["pending"], true);
    run_captures(session, "t1", "turn-end", |_| {});
    assert!(*receiver.borrow_and_update());
    assert_eq!(history()["pending"], false);
    assert_eq!(latest()["pending"], false);
    assert!(pending_capture(session, "t1").is_none());
    turns().remove(session);
}

#[test]
fn replacing_a_turn_releases_its_waiter_and_leaves_the_new_turn_pending() {
    let session = "turn-frames-history-replaced";
    turns().insert(session.to_owned(), live_turn("old"));
    let receiver = pending_capture(session, "old").unwrap();
    turns().insert(session.to_owned(), live_turn("new"));
    assert!(receiver.has_changed().is_err());
    assert!(pending_capture(session, "old").is_none());
    assert!(pending_capture(session, "new").is_some());
    turns().remove(session);
}

#[test]
fn a_committed_final_frame_remains_readable_after_its_turn_is_replaced() {
    let session = "turn-frames-committed-history";
    let dir = tempfile::tempdir().unwrap();
    let path = turn_dir(dir.path(), session, "old").unwrap();
    std::fs::create_dir_all(&path).unwrap();
    let picture = split(64, 32, 16);
    let mut turn = live_turn("old");
    turn.frames.push(Frame {
        index: 0,
        seq: 1,
        trigger: "turn-start".into(),
        at: 1,
        width: picture.width,
        height: picture.height,
        distance: 0.0,
        moved: 0.0,
        hash: !dhash(&picture),
        url: None,
        shape: None,
        change: None,
    });
    turns().insert(session.to_owned(), turn);
    let index_write_seen = std::rc::Rc::new(std::cell::Cell::new(false));
    let seen = index_write_seen.clone();
    let seam = crate::config::seams::on_mid_write(move |path| {
        if path
            .file_name()
            .is_some_and(|name| name.to_string_lossy().starts_with(".frames.json.tmp-"))
        {
            seen.set(true);
            assert!(TURNS.try_lock().is_err(), "turn replacement could overtake index publication");
        }
        Ok(())
    });
    let frame = keep(session, "old", &path, &picture, "turn-end", None, None).unwrap();
    drop(seam);
    assert!(index_write_seen.get(), "the index write was exercised");
    turns().insert(session.to_owned(), live_turn("new"));
    let reply = read_at(dir.path(), session, &json!({"turnId": "old"}));
    turns().remove(session);
    shape::forget(session);
    assert_eq!(reply["frames"][0]["seq"], frame.seq);
    assert_eq!(reply["frames"][0]["trigger"], "turn-end");
    assert_eq!(reply["pending"], false);
}
