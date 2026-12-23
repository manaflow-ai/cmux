use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::*;

fn device(unique_id: &str, name: &str) -> DeviceInfo {
    DeviceInfo { unique_id: unique_id.into(), name: name.into(), model: MODEL.into() }
}

fn code(answer: Result<Value, Failure>) -> &'static str {
    match answer {
        Ok(value) => panic!("expected a refusal, got {value}"),
        Err(failure) => failure.code(),
    }
}

/// A solid BGRA frame, rows padded as CoreVideo pads them.
fn frame(width: u32, height: u32, bgra: [u8; 4]) -> Frame {
    let bytes_per_row = width * 4 + 16;
    let mut pixels = Vec::new();
    for _ in 0..height {
        for _ in 0..width {
            pixels.extend_from_slice(&bgra);
        }
        pixels.extend_from_slice(&[0xEE; 16]);
    }
    Frame { width, height, bytes_per_row, host_time_ns: 7, pixels: Arc::new(pixels) }
}

#[derive(Debug, PartialEq, Eq)]
enum Event {
    Opened(String),
    Stopped(String),
}

struct FakeStream {
    unique_id: String,
    events: Sender<Event>,
}

impl Stream for FakeStream {}

impl Drop for FakeStream {
    fn drop(&mut self) {
        let _ = self.events.send(Event::Stopped(self.unique_id.clone()));
    }
}

/// The fake helper's process id.
const FAKE_PID: u32 = 4242;

/// AVFoundation's part, faked: its devices, the grant, and the sinks of the open sessions, so a
/// test delivers frames from its own thread as the capture queue would.
struct Fake {
    devices: Vec<DeviceInfo>,
    camera: Mutex<Camera>,
    /// What the person answers macOS's Camera dialog (None: they have not yet), and how many
    /// times it was shown.
    answer: Option<Camera>,
    asked: Mutex<usize>,
    /// The apps activation was given back to after an answered dialog.
    handed_back: Mutex<Vec<i32>>,
    sinks: Mutex<Vec<(String, Arc<dyn FrameSink>)>>,
    events: Mutex<Sender<Event>>,
    /// A first frame each open delivers at once, from another thread.
    first: Option<Frame>,
    /// How long after the open the first frame arrives (a cold phone: seconds).
    first_after: Duration,
}

impl Fake {
    fn new(devices: Vec<DeviceInfo>, first: Option<Frame>) -> (Arc<Fake>, Receiver<Event>) {
        let (events, received) = channel();
        let fake = Fake {
            devices,
            camera: Mutex::new(Camera::Granted),
            answer: None,
            asked: Mutex::new(0),
            handed_back: Mutex::default(),
            sinks: Mutex::default(),
            events: Mutex::new(events),
            first,
            first_after: Duration::ZERO,
        };
        (Arc::new(fake), received)
    }

    fn sink(&self, unique_id: &str) -> Arc<dyn FrameSink> {
        let sinks = self.sinks.lock().unwrap();
        Arc::clone(&sinks.iter().rev().find(|(id, _)| id == unique_id).unwrap().1)
    }
}

impl Backend for Fake {
    fn camera(&self) -> Camera {
        *self.camera.lock().unwrap()
    }

    fn request_camera(&self, _wait: Duration) -> Option<Camera> {
        *self.asked.lock().unwrap() += 1;
        let answer = self.answer?;
        *self.camera.lock().unwrap() = answer;
        Some(answer)
    }

    fn pid(&self) -> u32 {
        FAKE_PID
    }

    fn hand_back(&self, pid: i32) {
        self.handed_back.lock().unwrap().push(pid);
    }

    fn devices(&self, _name: &str, _wait: Duration) -> Vec<DeviceInfo> {
        self.devices.clone()
    }

    fn open(&self, unique_id: &str, sink: Arc<dyn FrameSink>) -> Result<Box<dyn Stream>, Failure> {
        let events = self.events.lock().unwrap().clone();
        let _ = events.send(Event::Opened(unique_id.into()));
        self.sinks.lock().unwrap().push((unique_id.into(), Arc::clone(&sink)));
        if let Some(first) = self.first.clone() {
            let after = self.first_after;
            std::thread::spawn(move || {
                // The phone's own delay, faked: nothing in the hub waits on this sleep.
                std::thread::sleep(after);
                sink.frame(first);
            });
        }
        Ok(Box::new(FakeStream { unique_id: unique_id.into(), events }))
    }
}

fn still(udid: &str, name: &str, path: &std::path::Path) -> Value {
    json!({"op": "capture", "udid": udid, "device_name": name, "path": path.display().to_string(),
           "points": [430, 932], "wait_ms": 2000})
}

fn temp(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("cmux-iphone-capture-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(name)
}

// MARK: matching

#[test]
fn the_capture_device_is_the_one_named_as_the_phone() {
    let devices = [device("A", "iPhone"), device("B", "iPhone (2)")];
    assert_eq!(pick_device(&devices, "iPhone (2)").unwrap().unique_id, "B");
    assert_eq!(pick_device(&devices, "iPhone").unwrap().unique_id, "A");
    // A camera of the same name is not a phone's screen.
    let camera =
        DeviceInfo { unique_id: "C".into(), name: "Lab".into(), model: "UVC Camera".into() };
    let with_camera = [camera, device("D", "Lab")];
    assert_eq!(pick_device(&with_camera, "Lab").unwrap().unique_id, "D");
}

#[test]
fn no_device_or_two_of_one_name_are_refused_rather_than_guessed() {
    let devices = [device("A", "iPhone"), device("B", "iPhone")];
    assert_eq!(pick_device(&devices, "iPhone").unwrap_err().code(), "capture_ambiguous");
    assert_eq!(pick_device(&devices, "Pad").unwrap_err().code(), "capture_no_device");
    assert_eq!(pick_device(&[], "iPhone").unwrap_err().code(), "capture_no_device");
}

#[test]
fn the_frame_shape_must_be_the_phones_screen() {
    // iPhone 16 Plus: 430x932 points at 3x, either orientation.
    assert!(shape_matches(1290, 2796, (430.0, 932.0)));
    assert!(shape_matches(2796, 1290, (430.0, 932.0)));
    assert!(shape_matches(1290, 2796, (932.0, 430.0)));
    // iPhone 17 Pro Max (440x956 at 3x) is not that phone.
    assert!(!shape_matches(1320, 2868, (430.0, 932.0)));
    // An iPad's 4:3 frame, and a non-whole scale.
    assert!(!shape_matches(2048, 2732, (430.0, 932.0)));
    assert!(!shape_matches(1075, 2330, (430.0, 932.0)));
    assert!(!shape_matches(0, 2796, (430.0, 932.0)));
}

#[test]
fn a_second_phone_of_this_worker_never_takes_a_device_already_bound() {
    let (fake, events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(430, 932, [1, 2, 3, 255])));
    let hub = Hub::new(fake);
    let watch = |udid: &str| json!({"op": "capture_watch", "udid": udid, "device_name": "iPhone"});
    hub.handle(&watch("one")).unwrap();
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Opened("A".into()));
    assert_eq!(code(hub.handle(&watch("two"))), "capture_ambiguous");
    hub.close();
}

// MARK: requests

#[test]
fn requests_are_parsed_strictly() {
    for request in [
        json!({"op": "capture", "udid": "u", "device_name": "n", "path": "relative.png"}),
        json!({"op": "capture", "udid": "", "device_name": "n", "path": "/tmp/x.png"}),
        json!({"op": "capture", "udid": "u", "device_name": "n\n", "path": "/tmp/x.png"}),
        json!({"op": "capture", "udid": "u", "device_name": "n", "path": "/tmp/x.png", "wait_ms": 9000}),
        json!({"op": "capture", "udid": "u", "device_name": "n", "path": "/tmp/x.png", "points": [0, 1]}),
        json!({"op": "capture_watch", "udid": "u"}),
    ] {
        assert_eq!(Request::parse(&request).unwrap_err().code(), "bad_request", "{request}");
    }
    let parsed = Request::parse(&json!({"op": "capture", "udid": "u", "device_name": "iPhone (2)",
                                        "path": "/tmp/x.png", "points": [430, 932]}))
    .unwrap();
    let Request::Still { want, wait, .. } = parsed else { panic!("a still") };
    assert_eq!(want.points, Some((430.0, 932.0)));
    assert_eq!(wait, DEFAULT_WAIT);
    assert!(is_capture_op(&json!({"op": "capture_watch"})));
    assert!(!is_capture_op(&json!({"op": "write"})));
}

/// A fake whose Camera grant is `camera` and whose person answers its dialog `answer`.
fn camera_fake(camera: Camera, answer: Option<Camera>) -> Arc<Fake> {
    let (events, _received) = channel();
    Arc::new(Fake {
        devices: vec![device("A", "iPhone")],
        camera: Mutex::new(camera),
        answer,
        asked: Mutex::new(0),
        handed_back: Mutex::default(),
        sinks: Mutex::default(),
        events: Mutex::new(events),
        first: None,
        first_after: Duration::ZERO,
    })
}

#[test]
fn camera_not_granted_is_refused_without_asking() {
    for camera in [Camera::NotDetermined, Camera::Denied, Camera::Restricted, Camera::Unavailable] {
        let fake = camera_fake(camera, Some(Camera::Granted));
        let hub = Hub::new(fake.clone());
        assert_eq!(code(hub.handle(&still("u", "iPhone", &temp("never.png")))), "permission");
        let watch = json!({"op": "capture_watch", "udid": "u", "device_name": "iPhone"});
        assert_eq!(code(hub.handle(&watch)), "permission");
        assert_eq!(*fake.asked.lock().unwrap(), 0, "a capture asked for Camera ({camera:?})");
        hub.close();
    }
}

#[test]
fn camera_status_reads_the_grant_and_never_asks() {
    for (camera, wire) in [
        (Camera::NotDetermined, "not_determined"),
        (Camera::Denied, "denied"),
        (Camera::Restricted, "restricted"),
        (Camera::Granted, "granted"),
        (Camera::Unavailable, "unavailable"),
    ] {
        let fake = camera_fake(camera, Some(Camera::Granted));
        let hub = Hub::new(fake.clone());
        assert_eq!(
            hub.handle(&json!({"op": "camera_status"})).unwrap(),
            json!({"camera": wire, "pid": FAKE_PID})
        );
        assert_eq!(*fake.asked.lock().unwrap(), 0);
        hub.close();
    }
    assert!(is_capture_op(&json!({"op": "camera_status"})));
    assert!(is_capture_op(&json!({"op": "camera_request"})));
}

#[test]
fn camera_request_asks_once_while_undecided_and_answers_the_persons_choice() {
    let request = json!({"op": "camera_request"});
    for answer in [Camera::Granted, Camera::Denied] {
        let fake = camera_fake(Camera::NotDetermined, Some(answer));
        let hub = Hub::new(fake.clone());
        assert_eq!(
            hub.handle(&request).unwrap(),
            json!({"camera": answer.wire(), "asked": true, "answered": true})
        );
        assert_eq!(*fake.asked.lock().unwrap(), 1);
        // Decided now: a second press shows no dialog and answers the grant as it is.
        assert_eq!(
            hub.handle(&request).unwrap(),
            json!({"camera": answer.wire(), "asked": false, "answered": true})
        );
        assert_eq!(*fake.asked.lock().unwrap(), 1);
        hub.close();
    }
}

#[test]
fn camera_request_on_a_decided_grant_never_asks() {
    for camera in [Camera::Denied, Camera::Restricted, Camera::Granted, Camera::Unavailable] {
        let fake = camera_fake(camera, Some(Camera::Granted));
        let hub = Hub::new(fake.clone());
        assert_eq!(
            hub.handle(&json!({"op": "camera_request"})).unwrap(),
            json!({"camera": camera.wire(), "asked": false, "answered": true})
        );
        assert_eq!(*fake.asked.lock().unwrap(), 0);
        hub.close();
    }
}

#[test]
fn camera_request_with_the_dialog_still_open_says_so() {
    let fake = camera_fake(Camera::NotDetermined, None);
    let hub = Hub::new(fake.clone());
    assert_eq!(
        hub.handle(&json!({"op": "camera_request"})).unwrap(),
        json!({"camera": "not_determined", "asked": true, "answered": false})
    );
    assert_eq!(*fake.asked.lock().unwrap(), 1);
    hub.close();
}

#[test]
fn a_granted_camera_lets_capture_start() {
    let hub = Hub::new(camera_fake(Camera::NotDetermined, Some(Camera::Granted)));
    let watch = json!({"op": "capture_watch", "udid": "u", "device_name": "iPhone"});
    assert_eq!(code(hub.handle(&watch)), "permission");
    hub.handle(&json!({"op": "camera_request"})).unwrap();
    assert!(hub.handle(&watch).is_ok());
    hub.close();
}

#[test]
fn the_wait_is_under_the_daemons_call_limit() {
    assert!(camera::REQUEST_WAIT < Duration::from_secs(20));
    assert_eq!(Camera::from_status(0), Camera::NotDetermined);
    assert_eq!(Camera::from_status(3), Camera::Granted);
    assert_eq!(Camera::from_status(9), Camera::Unavailable);
}

// MARK: the frame-to-still path

#[test]
fn a_still_is_the_newest_frame_as_png_with_its_rows_unpadded() {
    let (fake, _events) =
        Fake::new(vec![device("A", "iPhone (2)")], Some(frame(430, 932, [10, 20, 30, 255])));
    let hub = Hub::new(fake.clone());
    let path = temp("first.png");
    let answer = hub.handle(&still("u", "iPhone (2)", &path)).unwrap();
    assert_eq!((answer["width"].as_u64(), answer["height"].as_u64()), (Some(430), Some(932)));
    let decoder = png::Decoder::new(std::io::BufReader::new(std::fs::File::open(&path).unwrap()));
    let mut reader = decoder.read_info().unwrap();
    let mut pixels = vec![0; reader.output_buffer_size()];
    let info = reader.next_frame(&mut pixels).unwrap();
    assert_eq!((info.width, info.height), (430, 932));
    // BGRA 10,20,30 is RGBA 30,20,10, opaque, in every pixel (no padding bytes leaked in).
    assert!(pixels[..info.buffer_size()].chunks_exact(4).all(|px| px == [30, 20, 10, 255]));

    // A later frame is the next still, at once.
    fake.sink("A").frame(frame(430, 932, [0, 0, 200, 255]));
    let started = Instant::now();
    hub.handle(&still("u", "iPhone (2)", &path)).unwrap();
    assert!(started.elapsed() < Duration::from_millis(500));
    let decoder = png::Decoder::new(std::io::BufReader::new(std::fs::File::open(&path).unwrap()));
    let mut reader = decoder.read_info().unwrap();
    let mut pixels = vec![0; reader.output_buffer_size()];
    reader.next_frame(&mut pixels).unwrap();
    assert_eq!(&pixels[..4], &[200, 0, 0, 255]);
    hub.close();
}

#[test]
fn no_frame_in_time_is_no_frame_so_the_app_falls_back_to_its_stills() {
    let (fake, _events) = Fake::new(vec![device("A", "iPhone")], None);
    let hub = Hub::new(fake);
    let request = json!({"op": "capture", "udid": "u", "device_name": "iPhone",
                         "path": temp("none.png").display().to_string(), "wait_ms": 150});
    let started = Instant::now();
    assert_eq!(code(hub.handle(&request)), "capture_no_frame");
    assert!(started.elapsed() >= Duration::from_millis(150));
    assert!(started.elapsed() < Duration::from_secs(2));
    hub.close();
}

#[test]
fn a_frame_of_another_screens_shape_ends_the_session_as_a_mismatch() {
    // The capture device named like the phone shows a 17 Pro Max's screen.
    let (fake, events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(440, 956, [0, 0, 0, 255])));
    let hub = Hub::new(fake);
    let request = json!({"op": "capture", "udid": "u", "device_name": "iPhone",
                         "path": temp("mismatch.png").display().to_string(), "points": [430, 932]});
    assert_eq!(code(hub.handle(&request)), "capture_mismatch");
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Opened("A".into()));
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Stopped("A".into()));
    hub.close();
}

#[test]
fn an_unplugged_phone_ends_its_session_and_a_replugged_one_starts_anew() {
    let (fake, events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(430, 932, [1, 1, 1, 255])));
    let hub = Hub::new(fake.clone());
    hub.handle(&still("u", "iPhone", &temp("plug.png"))).unwrap();
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Opened("A".into()));
    fake.sink("A").ended();
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Stopped("A".into()));
    assert!(!hub.running("u"));
    // The old session's sink delivers nothing to the next one.
    let old = fake.sink("A");
    hub.handle(&still("u", "iPhone", &temp("plug.png"))).unwrap();
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Opened("A".into()));
    old.frame(frame(440, 956, [0; 4]));
    assert!(hub.running("u"), "a stale frame of the ended session is not checked against this one");
    hub.close();
}

// MARK: lifetime

#[test]
fn an_idle_session_stops_after_its_linger_and_a_watched_one_never_does() {
    let start = Instant::now();
    assert_eq!(stop_at(0, start, LINGER), Some(start + LINGER));
    assert_eq!(stop_at(1, start, LINGER), None);
}

#[test]
fn one_session_per_phone_started_on_demand_and_stopped_when_nobody_needs_it() {
    let (fake, events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(430, 932, [1, 1, 1, 255])));
    let hub = Hub::with_linger(fake, Duration::from_millis(200));
    assert!(!hub.running("u"), "nothing runs before a request");
    hub.handle(&still("u", "iPhone", &temp("life.png"))).unwrap();
    hub.handle(&still("u", "iPhone", &temp("life.png"))).unwrap();
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Opened("A".into()));
    // The reaper stops it once the linger passes, with no request in between.
    assert_eq!(events.recv_timeout(Duration::from_secs(3)).unwrap(), Event::Stopped("A".into()));
    assert!(!hub.running("u"));
    // The next request starts it again.
    hub.handle(&still("u", "iPhone", &temp("life.png"))).unwrap();
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Opened("A".into()));
    hub.close();
}

/// Connects to a watch's frame port with its secret.
fn connect(answer: &Value) -> TcpStream {
    let port = answer["port"].as_u64().unwrap();
    let mut stream = TcpStream::connect(("127.0.0.1", u16::try_from(port).unwrap())).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
    writeln!(stream, "{}", answer["secret"].as_str().unwrap()).unwrap();
    stream
}

fn read_frame(stream: &mut TcpStream) -> (FrameHeader, Vec<u8>) {
    let mut header = [0u8; FrameHeader::LEN];
    stream.read_exact(&mut header).unwrap();
    let header = FrameHeader::decode(&header).expect("a valid header");
    let mut payload = vec![0; header.payload_len as usize];
    stream.read_exact(&mut payload).unwrap();
    (header, payload)
}

#[test]
fn a_frame_connection_streams_frames_and_holds_the_session_until_it_closes() {
    let (fake, events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(430, 932, [9, 9, 9, 255])));
    let hub = Hub::with_linger(fake.clone(), Duration::from_millis(400));
    let answer =
        hub.handle(&json!({"op": "capture_watch", "udid": "u", "device_name": "iPhone"})).unwrap();
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Opened("A".into()));
    let mut stream = connect(&answer);
    let (header, payload) = read_frame(&mut stream);
    assert_eq!((header.width, header.height, header.pixel_format), (430, 932, BGRA));
    assert_eq!(header.bytes_per_row, 430 * 4 + 16);
    assert_eq!(payload.len(), header.payload_len as usize);
    fake.sink("A").frame(frame(430, 932, [5, 6, 7, 255]));
    let (next, payload) = read_frame(&mut stream);
    assert!(next.seq > header.seq);
    assert_eq!(&payload[..4], &[5, 6, 7, 255]);
    // Well past the linger, the open connection keeps it running.
    assert!(events.recv_timeout(Duration::from_millis(900)).is_err());
    assert!(hub.running("u"));
    // The pane hides: the connection closes and the session stops.
    drop(stream);
    assert_eq!(events.recv_timeout(Duration::from_secs(3)).unwrap(), Event::Stopped("A".into()));
    hub.close();
}

#[test]
fn a_wrong_or_reused_secret_gets_no_frames() {
    let (fake, _events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(430, 932, [9, 9, 9, 255])));
    let hub = Hub::new(fake);
    let answer =
        hub.handle(&json!({"op": "capture_watch", "udid": "u", "device_name": "iPhone"})).unwrap();
    let mut wrong = connect(&json!({"port": answer["port"], "secret": "00"}));
    let mut byte = [0u8; 1];
    assert!(matches!(wrong.read(&mut byte), Ok(0) | Err(_)), "closed at once");
    let mut first = connect(&answer);
    read_frame(&mut first);
    let mut again = connect(&answer);
    assert!(matches!(again.read(&mut byte), Ok(0) | Err(_)), "a secret opens one connection");
    hub.close();
}

#[test]
fn an_unplugged_phone_ends_its_frame_connections() {
    let (fake, _events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(430, 932, [9, 9, 9, 255])));
    let hub = Hub::new(fake.clone());
    let answer =
        hub.handle(&json!({"op": "capture_watch", "udid": "u", "device_name": "iPhone"})).unwrap();
    let mut stream = connect(&answer);
    read_frame(&mut stream);
    fake.sink("A").ended();
    let mut byte = [0u8; 1];
    assert!(
        matches!(stream.read(&mut byte), Ok(0) | Err(_)),
        "EOF: the app shows its stills again"
    );
    hub.close();
}

// MARK: the wire

#[test]
fn frame_headers_round_trip_and_bad_ones_are_refused() {
    let header = FrameHeader::of(&frame(430, 932, [0; 4]), 3);
    let bytes = header.encode();
    assert_eq!(&bytes[..4], b"CXF1");
    assert_eq!(FrameHeader::decode(&bytes), Some(header));
    let mut magic = bytes;
    magic[0] = b'X';
    assert_eq!(FrameHeader::decode(&magic), None);
    let mut short = bytes;
    short[20..24].copy_from_slice(&1u32.to_le_bytes());
    assert_eq!(FrameHeader::decode(&short), None, "payload must be its rows");
    let mut huge = FrameHeader { width: MAX_SIDE + 1, ..header };
    huge.bytes_per_row = huge.width * 4;
    huge.payload_len = huge.bytes_per_row * huge.height;
    assert_eq!(FrameHeader::decode(&huge.encode()), None);
}

#[test]
fn submitted_requests_answer_off_the_callers_thread() {
    let (fake, _events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(430, 932, [1, 1, 1, 255])));
    let hub = Hub::new(fake);
    let (answers, answered) = channel();
    hub.submit(still("u", "iPhone", &temp("submit.png")), move |answer| {
        let _ = answers.send(answer.is_ok());
    });
    assert_eq!(answered.recv_timeout(Duration::from_secs(3)), Ok(true));
    hub.close();
}

#[test]
fn a_cold_first_frame_three_seconds_late_still_makes_the_default_still() {
    // 2026-12-19, the real worker on an iPhone 16 Plus: a cold first still failed at the old
    // 2.5 s default (capture_no_frame after 2,509 ms); a later one took 2,095 ms.
    let (fake, _events) =
        Fake::new(vec![device("A", "iPhone")], Some(frame(430, 932, [1, 2, 3, 255])));
    let mut fake = Arc::try_unwrap(fake).ok().unwrap();
    fake.first_after = Duration::from_secs(3);
    let hub = Hub::new(Arc::new(fake));
    let request = json!({"op": "capture", "udid": "u", "device_name": "iPhone",
                         "path": temp("cold.png").display().to_string()});
    let started = Instant::now();
    let answer = hub.handle(&request).unwrap();
    assert!(started.elapsed() >= Duration::from_secs(3));
    assert_eq!(answer["width"], 430);
    assert!(DEFAULT_WAIT >= Duration::from_secs(5) && DEFAULT_WAIT <= MAX_WAIT);
    hub.close();
}

#[test]
fn a_reader_that_stops_reading_ends_its_connection_and_the_session_stops() {
    // Frames larger than the loopback buffers, so a reader that never reads blocks the write.
    let big = || frame(1290, 2796, [4, 4, 4, 255]);
    let (fake, events) = Fake::new(vec![device("A", "iPhone")], Some(big()));
    let hub = Hub::with_linger(fake.clone(), Duration::from_millis(200));
    let answer = hub
        .handle(&json!({"op": "capture_watch", "udid": "u", "device_name": "iPhone",
                        "points": [430, 932]}))
        .unwrap();
    assert_eq!(events.recv_timeout(Duration::from_secs(2)).unwrap(), Event::Opened("A".into()));
    // Sends its secret, then never reads, and never closes.
    let stalled = connect(&answer);
    let sink = fake.sink("A");
    let feeding = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let feeder = {
        let feeding = Arc::clone(&feeding);
        std::thread::spawn(move || {
            while feeding.load(std::sync::atomic::Ordering::SeqCst) {
                sink.frame(big());
                std::thread::sleep(Duration::from_millis(25));
            }
        })
    };
    // The write times out (WRITE_WAIT), the watcher goes, and the linger then stops the session.
    let stopped = events.recv_timeout(WRITE_WAIT + Duration::from_secs(8));
    feeding.store(false, std::sync::atomic::Ordering::SeqCst);
    feeder.join().unwrap();
    assert_eq!(stopped.unwrap(), Event::Stopped("A".into()));
    assert!(!hub.running("u"));
    drop(stalled);
    hub.close();
}

/// macOS shows a background helper's Camera dialog only while it is the active app, so the app
/// yields activation to the pid `camera_status` names and passes its own as `return_pid`; the
/// helper gives activation back once the person answered, and keeps it while the dialog is open
/// (2026-12-22: tccd delayed the dialog unseen and the live screen never started).
#[test]
fn camera_request_gives_activation_back_only_after_an_answer() {
    let request = json!({"op": "camera_request", "return_pid": 77});
    let answered = camera_fake(Camera::NotDetermined, Some(Camera::Granted));
    let hub = Hub::new(answered.clone());
    assert_eq!(hub.handle(&request).unwrap()["answered"], json!(true));
    assert_eq!(*answered.handed_back.lock().unwrap(), vec![77]);
    // Decided now: nothing was asked, so nothing is handed back.
    hub.handle(&request).unwrap();
    assert_eq!(*answered.handed_back.lock().unwrap(), vec![77]);
    hub.close();

    let open = camera_fake(Camera::NotDetermined, None);
    let hub = Hub::new(open.clone());
    assert_eq!(hub.handle(&request).unwrap()["answered"], json!(false));
    assert!(open.handed_back.lock().unwrap().is_empty(), "the open dialog lost activation");
    // No return_pid (an older app): answered, nothing handed back.
    let plain = camera_fake(Camera::NotDetermined, Some(Camera::Denied));
    let hub2 = Hub::new(plain.clone());
    hub2.handle(&json!({"op": "camera_request"})).unwrap();
    assert!(plain.handed_back.lock().unwrap().is_empty());
    hub.close();
    hub2.close();
}
