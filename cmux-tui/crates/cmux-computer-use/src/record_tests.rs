use super::*;
use crate::desktop::Point;
use crate::desktop::fake::FakeDesktop;

fn frame(width: u32, height: u32) -> RawFrame {
    RawFrame {
        width,
        height,
        rgba: vec![90; width as usize * height as usize * 4],
        scale: 2.0,
        origin: Point { x: 12.0, y: 24.0 },
    }
}

#[test]
fn recording_fit_reuses_already_sized_even_frame() {
    let raw = frame(1920, 1080);
    let allocation = raw.rgba.as_ptr();
    let fitted = fit(raw, 1920);
    assert_eq!((fitted.width, fitted.height), (1920, 1080));
    assert_eq!(fitted.rgba.as_ptr(), allocation);
    assert_eq!(fitted.rgba.len(), 1920 * 1080 * 4);
    assert!(fitted.rgba.iter().all(|&byte| byte == 90));
    assert_eq!(fitted.scale, 2.0);
    assert_eq!(fitted.origin.x, 12.0);
    assert_eq!(fitted.origin.y, 24.0);
}

#[test]
fn recording_fit_keeps_downscaling_and_even_dimension_correction() {
    let scaled = fit(frame(8, 4), 4);
    assert_eq!((scaled.width, scaled.height), (4, 2));
    assert_eq!(scaled.rgba, vec![90; 4 * 2 * 4]);
    assert_eq!(scaled.scale, 1.0);
    assert_eq!(scaled.origin.x, 12.0);
    assert_eq!(scaled.origin.y, 24.0);

    let odd = fit(frame(5, 3), 8);
    assert_eq!((odd.width, odd.height), (4, 2));
    assert_eq!(odd.rgba, vec![90; 4 * 2 * 4]);

    let narrow = fit(frame(1, 4), 4);
    assert_eq!((narrow.width, narrow.height), (2, 4));
    assert_eq!(narrow.rgba, vec![90; 2 * 4 * 4]);
}

fn fixture_file(path: &Path, modified: SystemTime) {
    let file = std::fs::File::create(path).unwrap();
    file.set_times(std::fs::FileTimes::new().set_modified(modified)).unwrap();
}

#[test]
fn recording_cleanup_removes_abandoned_partials_and_keeps_completed_files() {
    let recorder = Recorder::open(None);
    private_dir(&recorder.dir);
    let now = UNIX_EPOCH + Duration::from_secs(1_800_000_000);
    let old = now - PART_GRACE - Duration::from_secs(60);
    let recent = now - Duration::from_secs(60);
    let expired = recorder.dir.join("cmux-recording-00000000000000-1.part");
    let in_flight = recorder.dir.join("cmux-recording-00000000000001-1.part");
    let unrelated = recorder.dir.join("fixture.part");
    fixture_file(&expired, old);
    fixture_file(&in_flight, recent);
    fixture_file(&unrelated, old);

    let completed: Vec<_> = (0..=KEEP)
        .map(|i| {
            let path = recorder.dir.join(format!("cmux-recording-{i:014}-2.mp4"));
            fixture_file(&path, old);
            path
        })
        .collect();

    recorder.drop_leftovers_at(now);
    assert!(!expired.exists());
    assert!(in_flight.exists());
    assert!(unrelated.exists());
    assert!(!completed[0].exists());
    assert!(completed.iter().skip(1).all(|path| path.is_file()));
    std::fs::remove_dir_all(&recorder.dir).unwrap();
}

#[test]
fn recording_is_published_only_after_it_finishes() {
    let recorder = Recorder::open(None);
    let source = Source {
        desktop: Arc::new(FakeDesktop::standard()),
        config: Arc::new(RwLock::new(PolicyConfig::default())),
        sessions: Arc::new(Sessions::open(None)),
        stops: Arc::new(Stops::default()),
    };
    let id = recorder
        .start(
            source,
            "fixture",
            Options {
                display: None,
                fps: 10,
                limit: Duration::from_secs(30),
                max_edge: MIN_MAX_EDGE,
            },
        )
        .unwrap();

    let paths: Vec<_> = std::fs::read_dir(&recorder.dir)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    assert_eq!(paths.len(), 1);
    let partial = &paths[0];
    assert_eq!(partial.extension().and_then(|ext| ext.to_str()), Some("part"));
    let (_, summary) = recorder.stop("fixture", Some(&id)).unwrap();
    assert_eq!(summary.path, partial.with_extension("mp4"));
    assert!(!partial.exists());
    assert!(mp4::probe(&summary.path).is_ok());
    assert_eq!(recorder.file("fixture", &id).unwrap(), summary.path);
    std::fs::remove_dir_all(&recorder.dir).unwrap();
}
