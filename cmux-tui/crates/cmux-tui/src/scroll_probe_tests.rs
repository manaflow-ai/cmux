use super::*;

fn opts() -> Options {
    Options::parse(&["--socket".into(), "/x".into()]).unwrap()
}

/// A wrapped line's rows fill the width exactly, so each row starts with its own marker.
#[test]
fn every_row_of_a_wrapped_line_but_the_last_fills_the_width() {
    let cols = 120;
    for n in 1..400u64 {
        let segs = segments(n);
        for k in 0..segs {
            let row = expected_row(n, k, cols);
            assert!(row.len() as u64 <= cols, "{n}/{k}");
            if k + 1 < segs {
                assert_eq!(row.len() as u64, cols, "{n}/{k}");
            }
            assert_eq!(parse_row(&row, cols), Row::Numbered { n, k, intact: true });
        }
    }
}

#[test]
fn a_blank_or_missing_row_inside_the_viewport_is_counted() {
    let o = opts();
    let ordinals = Ordinals::new(last_line(&o));
    let cols = u64::from(o.cols);
    let mut rows: Vec<String> = (0..20).map(|i| row_at(&ordinals, i, cols)).collect();
    assert_eq!(check_viewport(&rows, false, cols, &ordinals).0.blank, 0);
    rows[5] = String::new();
    rows[9] = row_at(&ordinals, 30, cols);
    let (defects, top) = check_viewport(&rows, false, cols, &ordinals);
    assert_eq!((defects.blank, defects.missing, top), (1, 2, Some(0)));
    // At the live bottom, blank rows below the last numbered row are the screen's own.
    let mut bottom: Vec<String> = (0..10).map(|i| row_at(&ordinals, i, cols)).collect();
    bottom.extend(["STATUS 1/3".to_string(), String::new()]);
    assert_eq!(check_viewport(&bottom, true, cols, &ordinals).0.missing, 0);
    assert_eq!(check_viewport(&bottom, false, cols, &ordinals).0.missing, 1);
}

fn row_at(ordinals: &Ordinals, index: u64, cols: u64) -> String {
    let n = ordinals.0.iter().rposition(|start| *start <= index).unwrap() as u64;
    let n = (1..=n).rev().find(|n| ordinals.of(*n, 0).unwrap() <= index).unwrap();
    expected_row(n, index - ordinals.of(n, 0).unwrap(), cols)
}

/// A render frame showing the stream from index `top` on.
fn frame_at(ordinals: &Ordinals, top: u64, o: &Options) -> Value {
    let cols = u64::from(o.cols);
    let rows: Vec<Value> = (0..u64::from(o.rows))
        .map(|i| json!({"row": i, "runs": [{"text": row_at(ordinals, top + i, cols)}]}))
        .collect();
    json!({"event": "render-state", "size": {"rows": o.rows, "cols": o.cols}, "rows": rows})
}

/// cloud-journey-prod run 46636541782 (claude stub): over a Cloud link the first scroll back from the bottom
/// showed its `scroll-changed` and frame on the bulk lane well after the request. The probe took its top from
/// the bottom frame it still held 100 ms later (727), so the scroll's own frame (667, offset 667) read as
/// "daemon jump: top Some(727) -> Some(667)". The top is the first scrolled-back frame's; a later move nobody
/// asked for is still a jump.
#[test]
fn a_late_frame_of_the_first_scroll_back_is_not_a_jump() {
    let o = opts();
    let ordinals = Ordinals::new(last_line(&o));
    let (near, far) = UnixStream::pair().unwrap();
    let (sender, events) = mpsc::channel();
    std::thread::scope(|scope| {
        let control =
            Link { conn: Conn::Control, writer: near, paused: Arc::new(AtomicBool::new(false)) };
        let mut probe = Probe::new(&o, scope, sender.clone(), events, control);
        probe.handle(Conn::Render, frame_at(&ordinals, 727, &o));
        assert!(probe.daemon.at_bottom);
        // The daemon: answers the scroll at once on the control lane, then its scroll-changed
        // and frame come late on the bulk lane.
        let daemon_frames = sender.clone();
        let scrolled = frame_at(&ordinals, 667, &o);
        scope.spawn(move || {
            let mut line = String::new();
            BufReader::new(far).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request["cmd"], "scroll-surface");
            let _ =
                daemon_frames.send((Conn::Control, Some(json!({"id": request["id"], "ok": true}))));
            std::thread::sleep(Duration::from_millis(250));
            let _ = daemon_frames.send((
                Conn::Render,
                Some(json!({"event": "scroll-changed", "offset": 667, "at_bottom": false})),
            ));
            std::thread::sleep(Duration::from_millis(150));
            let _ = daemon_frames.send((Conn::Render, Some(scrolled)));
        });
        probe.scroll_daemon(-60).unwrap();
        assert_eq!((probe.d.jumps, probe.daemon.top), (0, Some(667)), "{:?}", probe.d.notes);
        assert_eq!(probe.daemon.solicited, 0);
        // A move with no scroll of the probe's is still a jump.
        probe.handle(Conn::Render, frame_at(&ordinals, 640, &o));
        assert_eq!(probe.d.jumps, 1, "{:?}", probe.d.notes);
    });
}
