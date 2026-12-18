use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

use serde_json::json;

use super::*;
use crate::iphone_bluetooth_link::{Link, NotReady, PSM_CONTROL, PSM_INTERRUPT};

/// A stand-in HID device: how starts go, when the channel opens, and a log of what was written
/// and slept.
#[derive(Default)]
struct Fake {
    start_error: Option<StartError>,
    /// The channel opens after this many reads of the state (None: never).
    opens_after: Option<usize>,
    reads: AtomicUsize,
    write_error: Option<WriteError>,
    /// Bluetooth turned off after the start.
    off: bool,
    log: Mutex<Vec<String>>,
}

impl Fake {
    fn connected() -> Fake {
        Fake { opens_after: Some(0), ..Fake::default() }
    }

    fn log(&self) -> Vec<String> {
        self.log.lock().unwrap().clone()
    }
}

impl Backend for Fake {
    fn start(&self, record: &[u8]) -> Result<(), StartError> {
        self.log.lock().unwrap().push(format!("start {}", record.len()));
        self.start_error.clone().map_or(Ok(()), Err)
    }

    fn connect(&self, address: &str) {
        self.log.lock().unwrap().push(format!("connect {address}"));
    }

    fn is_connected(&self) -> bool {
        let reads = self.reads.fetch_add(1, Ordering::SeqCst);
        self.opens_after.is_some_and(|after| reads >= after)
    }

    fn write(&self, report: &[u8]) -> Result<(), WriteError> {
        if let Some(error) = &self.write_error {
            return Err(error.clone());
        }
        let hex: String = report.iter().map(|byte| format!("{byte:02x}")).collect();
        self.log.lock().unwrap().push(format!("write {hex}"));
        Ok(())
    }

    fn sleep(&self, duration: Duration) {
        self.log.lock().unwrap().push(format!("sleep {}", duration.as_millis()));
    }

    fn powered(&self) -> bool {
        !self.off
    }
}

fn code(result: Result<Value, Failure>) -> &'static str {
    result.expect_err("refused").code()
}

#[test]
fn start_publishes_the_record_once() {
    let fake = Fake::default();
    let mut session = Session::default();
    let request = json!({"op": "start", "record": "0102ff"});
    assert_eq!(session.handle(&fake, &request).unwrap(), json!({"started": true}));
    assert_eq!(session.handle(&fake, &request).unwrap(), json!({"started": true}));
    assert_eq!(fake.log(), vec!["start 3"]);
}

#[test]
fn start_refusals_carry_the_swift_codes() {
    for (error, want) in [
        (StartError::Unavailable, "bluetooth_unavailable"),
        (StartError::PoweredOff, "bluetooth_off"),
        (StartError::Unauthorized, "permission"),
        (StartError::Refused, "failed"),
    ] {
        let fake = Fake { start_error: Some(error), ..Fake::default() };
        let mut session = Session::default();
        assert_eq!(code(session.handle(&fake, &json!({"op": "start", "record": "01"}))), want);
    }
    let fake = Fake { start_error: Some(StartError::Unauthorized), ..Fake::default() };
    let failure =
        Session::default().handle(&fake, &json!({"op": "start", "record": "01"})).unwrap_err();
    assert_eq!(failure.message(), "Bluetooth permission is not granted to cmux Computer Use");
}

/// Regression (2026-12-13): Bluetooth turned off after a start answered "started" forever, so the
/// app said Pair instead of Turn on Bluetooth and never republished the record once it came back.
#[test]
fn bluetooth_turned_off_after_a_start_starts_again() {
    let mut fake = Fake::default();
    let mut session = Session::default();
    let request = json!({"op": "start", "record": "01"});
    assert!(session.handle(&fake, &request).is_ok());
    fake.off = true;
    fake.start_error = Some(StartError::PoweredOff);
    assert_eq!(code(session.handle(&fake, &request)), "bluetooth_off");
    fake.off = false;
    fake.start_error = None;
    assert!(session.handle(&fake, &request).is_ok());
    assert!(session.handle(&fake, &request).is_ok());
    assert_eq!(fake.log(), vec!["start 1", "start 1", "start 1"]);
}

#[test]
fn a_failed_start_is_tried_again() {
    let mut fake = Fake { start_error: Some(StartError::Unavailable), ..Fake::default() };
    let mut session = Session::default();
    let request = json!({"op": "start", "record": "01"});
    assert!(session.handle(&fake, &request).is_err());
    fake.start_error = None;
    assert!(session.handle(&fake, &request).is_ok());
    assert_eq!(fake.log(), vec!["start 1", "start 1"]);
}

#[test]
fn malformed_requests_are_bad_requests() {
    let mut session = Session::default();
    let fake = Fake::default();
    for request in [
        json!({}),
        json!({"op": "dance"}),
        json!({"op": "start"}),
        json!({"op": "start", "record": ""}),
        json!({"op": "start", "record": "0g"}),
        json!({"op": "start", "record": "012"}),
        json!({"op": "connect", "address": "AA:BB:CC:DD:EE"}),
        json!({"op": "connect", "address": "AA:BB:CC:DD:EE:GG"}),
        json!({"op": "write"}),
        json!({"op": "write", "steps": [{"report": ""}]}),
        json!({"op": "write", "steps": [{"report": "a1".repeat(17)}]}),
        json!({"op": "write", "steps": [{"report": "a1", "after_ms": 10_001}]}),
        json!({"op": "write", "steps": [{"report": "a1", "after_ms": -1}]}),
        json!({"op": "capture", "udid": "u", "device_name": "n", "path": "relative.png"}),
        json!({"op": "capture", "udid": "", "device_name": "n", "path": "/tmp/x.png"}),
    ] {
        assert_eq!(code(session.handle(&fake, &request)), "bad_request", "{request}");
    }
    assert!(fake.log().is_empty(), "nothing reached the device: {:?}", fake.log());
}

#[test]
fn a_write_too_long_in_total_or_steps_is_refused_whole() {
    let mut session = Session::default();
    let fake = Fake::connected();
    let long: Vec<Value> = (0..2).map(|_| json!({"report": "a1", "after_ms": 8_000})).collect();
    assert_eq!(code(session.handle(&fake, &json!({"op": "write", "steps": long}))), "bad_request");
    let many: Vec<Value> = (0..=MAX_STEPS).map(|_| json!({"report": "a1"})).collect();
    assert_eq!(code(session.handle(&fake, &json!({"op": "write", "steps": many}))), "bad_request");
    assert!(fake.log().is_empty());
}

#[test]
fn write_sends_reports_in_order_with_their_waits() {
    let mut session = Session::default();
    let fake = Fake::connected();
    let request = json!({"op": "write", "steps": [
        {"report": "A10201", "after_ms": 50},
        {"report": "a10200"},
        {"report": "a10100", "after_ms": 0},
    ]});
    assert_eq!(session.handle(&fake, &request).unwrap(), json!({"written": 3}));
    assert_eq!(fake.log(), vec!["write a10201", "sleep 50", "write a10200", "write a10100"]);
}

#[test]
fn write_without_a_channel_is_not_connected() {
    let mut session = Session::default();
    let fake = Fake { write_error: Some(WriteError::NotConnected), ..Fake::default() };
    let request = json!({"op": "write", "steps": [{"report": "a1"}]});
    assert_eq!(code(session.handle(&fake, &request)), "bluetooth_not_connected");
    let fake = Fake { write_error: Some(WriteError::Failed("errno 32".into())), ..Fake::default() };
    assert_eq!(code(session.handle(&fake, &request)), "failed");
}

#[test]
fn connect_answers_at_once_when_open_and_waits_for_the_channel_otherwise() {
    let mut session = Session::default();
    let request = json!({"op": "connect", "address": "aa:bb:cc:dd:ee:ff"});
    let open = Fake::connected();
    assert_eq!(session.handle(&open, &request).unwrap(), json!({"connected": true}));
    assert!(open.log().is_empty(), "an open link is not reconnected");

    let later = Fake { opens_after: Some(3), ..Fake::default() };
    assert_eq!(session.handle(&later, &request).unwrap(), json!({"connected": true}));
    assert_eq!(later.log()[0], "connect aa:bb:cc:dd:ee:ff");
}

#[test]
fn connect_gives_up_after_its_wait() {
    // The fake's sleep returns at once, so the wait is the real clock's 4 s: keep it bounded by
    // reading how many times the state was polled instead of sleeping in the test.
    struct Never(AtomicUsize);
    impl Backend for Never {
        fn start(&self, _: &[u8]) -> Result<(), StartError> {
            Ok(())
        }
        fn connect(&self, _: &str) {}
        fn is_connected(&self) -> bool {
            false
        }
        fn write(&self, _: &[u8]) -> Result<(), WriteError> {
            Ok(())
        }
        fn sleep(&self, duration: Duration) {
            self.0.fetch_add(1, Ordering::SeqCst);
            std::thread::sleep(duration.min(Duration::from_millis(5)));
        }
    }
    let never = Never(AtomicUsize::new(0));
    let request = json!({"op": "connect", "address": "AA:BB:CC:DD:EE:FF"});
    let started = Instant::now();
    assert_eq!(Session::default().handle(&never, &request).unwrap(), json!({"connected": false}));
    assert!(started.elapsed() >= CONNECT_WAIT);
    assert!(never.0.load(Ordering::SeqCst) > 1);
}

#[test]
fn capture_answers_no_frame_so_the_app_takes_devicectls_screenshot() {
    let request =
        json!({"op": "capture", "udid": "0000", "device_name": "iPhone", "path": "/tmp/s.png"});
    assert_eq!(code(Session::default().handle(&Fake::default(), &request)), "capture_no_frame");
}

#[test]
fn control_channel_replies_follow_the_hid_profile() {
    // SET_PROTOCOL, SET_IDLE, SET_REPORT: a successful handshake.
    assert_eq!(control_reply(0x71, None), vec![0x00]);
    assert_eq!(control_reply(0x90, None), vec![0x00]);
    assert_eq!(control_reply(0x52, Some(1)), vec![0x00]);
    // HID_CONTROL: nothing.
    assert!(control_reply(0x15, None).is_empty());
    // GET_REPORT: a zero report of the asked id and size.
    assert_eq!(control_reply(0x41, Some(1)).len(), 10);
    assert_eq!(control_reply(0x41, Some(2))[..2], [0xA1, 2]);
    assert_eq!(control_reply(0x41, Some(3)), vec![0xA1, 3, 0, 0]);
    assert_eq!(control_reply(0x41, None)[..2], [0xA1, 1]);
}

#[test]
fn queue_answers_in_order_and_refuses_without_a_device() {
    let lines = Arc::new(Mutex::new(Vec::<Value>::new()));
    let sink = Arc::clone(&lines);
    let answer: Answer = Arc::new(move |id, result| {
        if let Some(line) = reply_line(id, result) {
            sink.lock().unwrap().push(line);
        }
    });
    let none = Queue::start(None, Arc::clone(&answer));
    none.submit(Some(1), json!({"op": "start", "record": "01"}));
    none.submit(None, json!({"op": "start", "record": "01"}));
    assert_eq!(
        lines.lock().unwrap().clone(),
        vec![json!({"type": "iphone-bluetooth", "id": 1, "error": {
            "code": "bluetooth_unavailable",
            "message": "this Mac's Bluetooth cannot act as a keyboard and pointer"}})]
    );

    let queue = Queue::start(Some(Arc::new(Fake::connected())), answer);
    queue.submit(Some(2), json!({"op": "start", "record": "01"}));
    queue.submit(Some(3), json!({"op": "write", "steps": [{"report": "a1"}]}));
    let deadline = Instant::now() + Duration::from_secs(5);
    while lines.lock().unwrap().len() < 3 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    let lines = lines.lock().unwrap().clone();
    assert_eq!(lines[1], json!({"type": "iphone-bluetooth", "id": 2, "result": {"started": true}}));
    assert_eq!(lines[2], json!({"type": "iphone-bluetooth", "id": 3, "result": {"written": 1}}));
}

/// bluetoothd says "Unsupported" to a classic session it has no approval for: the worker reads the
/// authorization first, so a helper never asked is the permission step (and is asked), never
/// "this Mac's Bluetooth cannot act as a keyboard".
#[test]
fn bluetooth_not_yet_allowed_is_the_permission_step_and_is_asked_once() {
    assert_eq!(authorization_gate(Some(AUTHORIZATION_ALLOWED_ALWAYS)), Ok(()));
    assert_eq!(authorization_gate(None), Ok(()));
    for refused in [AUTHORIZATION_NOT_DETERMINED, 1, 2] {
        assert_eq!(authorization_gate(Some(refused)), Err(StartError::Unauthorized), "{refused}");
    }
    assert!(should_ask(Some(AUTHORIZATION_NOT_DETERMINED)));
    for settled in [Some(1), Some(2), Some(AUTHORIZATION_ALLOWED_ALWAYS), None] {
        assert!(!should_ask(settled), "{settled:?}");
    }
}

/// 2026-12-15: the 16 Plus tapped the Mac in its Bluetooth settings and got "Connection
/// Unsuccessful": the helper never listed the paired phones, so bluetoothd's inbound HID channels
/// found no known peer. It now listens for every paired iPhone (or device of unknown model), and
/// only those.
#[test]
fn only_phones_are_listened_for() {
    assert!(may_be_phone(Some("iPhone17,4")));
    assert!(may_be_phone(Some("iPhone19,4")));
    assert!(may_be_phone(None));
    assert!(may_be_phone(Some("")));
    assert!(!may_be_phone(Some("Device1,8194")));
    assert!(!may_be_phone(Some("MacBookPro18,2")));
    assert!(!may_be_phone(Some("iPad16,3")));
}

/// A device whose readiness is [`Link`]'s, as the macOS backend's is: `dead` lists the sockets
/// that hung up, `written` the socket each report went to.
#[derive(Default)]
struct Linked {
    link: Mutex<Link<&'static str, ()>>,
    dead: Mutex<Vec<i32>>,
    written: Mutex<Vec<i32>>,
}

impl Linked {
    fn ready(&self) -> Result<i32, NotReady> {
        let dead = self.dead.lock().unwrap().clone();
        self.link.lock().unwrap().ready(|fd| !dead.contains(&fd))
    }

    fn link(&self) -> std::sync::MutexGuard<'_, Link<&'static str, ()>> {
        self.link.lock().unwrap()
    }

    /// A connect of `peer` whose two channels open on `control` and `interrupt`.
    fn open(&self, peer: &'static str, control: i32, interrupt: i32) {
        let mut link = self.link();
        link.peer_connected(peer);
        link.open_requested(PSM_CONTROL);
        link.open_requested(PSM_INTERRUPT);
        assert!(link.channel_opened(peer, PSM_CONTROL, control, ()).0);
        assert!(link.channel_opened(peer, PSM_INTERRUPT, interrupt, ()).0);
    }
}

impl Backend for Linked {
    fn start(&self, _: &[u8]) -> Result<(), StartError> {
        Ok(())
    }
    fn connect(&self, _: &str) {}
    fn is_connected(&self) -> bool {
        self.ready().is_ok()
    }
    fn write(&self, _: &[u8]) -> Result<(), WriteError> {
        let fd = self.ready().map_err(|_| WriteError::NotConnected)?;
        self.written.lock().unwrap().push(fd);
        Ok(())
    }
    fn sleep(&self, _: Duration) {}
}

fn tap() -> Value {
    json!({"op": "write", "steps": [{"report": "a10201"}, {"report": "a10200"}]})
}

#[test]
fn a_link_with_both_channels_takes_reports_on_the_interrupt_channel() {
    let device = Linked::default();
    device.open("phone", 5, 6);
    assert!(device.is_connected());
    assert_eq!(Session::default().handle(&device, &tap()).unwrap(), json!({"written": 2}));
    assert_eq!(device.written.lock().unwrap().clone(), vec![6, 6]);
}

/// 2026-12-17 (preview14): the control channel failed to open ("Failed to open L2CAP channel"),
/// the interrupt channel opened, and every report answered ok while the phone showed nothing.
#[test]
fn write_with_no_control_channel_is_not_connected() {
    let device = Linked::default();
    {
        let mut link = device.link();
        link.peer_connected("phone");
        link.open_requested(PSM_CONTROL);
        link.open_requested(PSM_INTERRUPT);
        // The failure names no channel: it is the oldest one asked for, control.
        assert_eq!(link.channel_failed(None).0, Some(PSM_CONTROL));
        assert!(link.channel_opened("phone", PSM_INTERRUPT, 6, ()).0);
    }
    assert_eq!(device.ready(), Err(NotReady::Missing(PSM_CONTROL)));
    assert!(!device.is_connected());
    assert_eq!(code(Session::default().handle(&device, &tap())), "bluetooth_not_connected");
    assert!(device.written.lock().unwrap().is_empty());

    // A control channel that opens on a bad socket is not open either.
    let (taken, _) = device.link().channel_opened("phone", PSM_CONTROL, -1, ());
    assert!(!taken);
    assert_eq!(code(Session::default().handle(&device, &tap())), "bluetooth_not_connected");
}

/// 2026-12-17 (preview14): a link dropped without this side's disconnect callback ("not found"),
/// the phone came back, and reports went to the earlier link's sockets.
#[test]
fn stale_channels_after_a_reconnect_are_not_connected() {
    let device = Linked::default();
    device.open("phone", 5, 6);
    // The phone connects again: the earlier link's channels are forgotten at once.
    device.link().peer_connected("phone");
    assert_eq!(device.ready(), Err(NotReady::Missing(PSM_CONTROL)));
    assert_eq!(code(Session::default().handle(&device, &tap())), "bluetooth_not_connected");
    // Only the new link's interrupt channel opens: still not connected.
    assert!(device.link().channel_opened("phone", PSM_INTERRUPT, 8, ()).0);
    assert_eq!(code(Session::default().handle(&device, &tap())), "bluetooth_not_connected");
    assert!(device.written.lock().unwrap().is_empty());
    // Both open on the new link: reports go to the new interrupt socket, never the old one.
    assert!(device.link().channel_opened("phone", PSM_CONTROL, 7, ()).0);
    assert!(Session::default().handle(&device, &tap()).is_ok());
    assert_eq!(device.written.lock().unwrap().clone(), vec![8, 8]);
}

#[test]
fn a_disconnect_of_any_peer_or_a_dead_socket_is_not_connected() {
    let device = Linked::default();
    device.open("phone", 5, 6);
    device.link().peer_disconnected();
    assert_eq!(device.ready(), Err(NotReady::NoLink));

    // A link whose drop never reached the callbacks: its socket hung up.
    device.open("phone", 5, 6);
    device.dead.lock().unwrap().push(6);
    assert_eq!(device.ready(), Err(NotReady::Dead(PSM_INTERRUPT)));
    assert_eq!(code(Session::default().handle(&device, &tap())), "bluetooth_not_connected");
    device.dead.lock().unwrap().clear();
    device.dead.lock().unwrap().push(5);
    assert_eq!(device.ready(), Err(NotReady::Dead(PSM_CONTROL)));

    // A channel closes: not connected until it opens again.
    device.dead.lock().unwrap().clear();
    assert!(device.is_connected());
    let closed = device.link().channel_closed(|_| true);
    assert_eq!(closed.map(|(psm, _)| psm), Some(PSM_CONTROL));
    assert!(!device.is_connected());
}

#[test]
fn channels_of_two_peers_are_never_one_link() {
    let device = Linked::default();
    device.link().peer_connected("first");
    assert!(device.link().channel_opened("first", PSM_CONTROL, 5, ()).0);
    // Another phone's channel starts its own link; the first phone's control is not its.
    assert!(device.link().channel_opened("second", PSM_INTERRUPT, 6, ()).0);
    assert_eq!(device.ready(), Err(NotReady::Missing(PSM_CONTROL)));
    let generation = device.link().generation();
    assert!(device.link().channel_opened("second", PSM_CONTROL, 7, ()).0);
    assert_eq!(device.link().generation(), generation);
    assert_eq!(device.ready(), Ok(6));
}
