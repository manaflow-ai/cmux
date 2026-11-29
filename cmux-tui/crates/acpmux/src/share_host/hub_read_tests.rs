use super::*;
use std::cell::{Cell, RefCell};

fn eagain() -> Box<dyn std::error::Error + Send + Sync> {
    // A read past SO_RCVTIMEO: EAGAIN, which std reads as `WouldBlock` (os error 35 on a Mac, as
    // the daemon's log printed it; 11 on Linux).
    Box::new(io::Error::from_raw_os_error(libc::EAGAIN))
}

#[test]
fn the_logged_failures_are_transient() {
    assert!(transient(&*eagain()));
    assert!(transient(&*Box::<dyn std::error::Error + Send + Sync>::from(io::Error::from(
        io::ErrorKind::TimedOut
    ))));
    assert!(transient(&*Box::<dyn std::error::Error + Send + Sync>::from(io::Error::from(
        io::ErrorKind::UnexpectedEof
    ))));
    assert!(transient(&*Box::<dyn std::error::Error + Send + Sync>::from(io::Error::from(
        io::ErrorKind::ConnectionReset
    ))));
    assert!(transient(&*Box::<dyn std::error::Error + Send + Sync>::from(
        "response body is cut short"
    )));
    let unavailable: Box<dyn std::error::Error + Send + Sync> =
        Box::new(HubError { status: 503, code: "unavailable".into(), message: String::new() });
    assert!(transient(&*unavailable));
}

#[test]
fn a_refusal_is_not_tried_again() {
    let removed = HubError { status: 403, code: "device_removed".into(), message: String::new() };
    let e: Box<dyn std::error::Error + Send + Sync> = Box::new(removed);
    assert!(!transient(&*e));
    let tries = Cell::new(0);
    let out: Res<()> = retrying(
        "read",
        BACKGROUND,
        || false,
        |_| {},
        || {
            tries.set(tries.get() + 1);
            Err(Box::new(HubError {
                status: 403,
                code: "device_removed".into(),
                message: String::new(),
            }))
        },
    );
    assert!(out.is_err());
    assert_eq!(tries.get(), 1);
}

#[test]
fn a_timeout_is_read_again_after_the_waits() {
    let slept = RefCell::new(Vec::new());
    let tries = Cell::new(0);
    let out = retrying(
        "read",
        BACKGROUND,
        || false,
        |d| slept.borrow_mut().push(d),
        || {
            tries.set(tries.get() + 1);
            if tries.get() < 3 { Err(eagain()) } else { Ok(7) }
        },
    );
    assert_eq!(out.unwrap(), 7);
    assert_eq!(*slept.borrow(), vec![Duration::from_secs(1), Duration::from_secs(2)]);
}

#[test]
fn tries_end_at_the_last_wait_or_a_stop() {
    let tries = Cell::new(0);
    let out: Res<()> = retrying(
        "read",
        BACKGROUND,
        || false,
        |_| {},
        || {
            tries.set(tries.get() + 1);
            Err(eagain())
        },
    );
    assert!(out.is_err());
    assert_eq!(tries.get(), BACKGROUND.len() + 1);
    tries.set(0);
    let _: Res<()> = retrying(
        "read",
        BACKGROUND,
        || true,
        |_| {},
        || {
            tries.set(tries.get() + 1);
            Err(eagain())
        },
    );
    assert_eq!(tries.get(), 1);
}

#[test]
fn asks_during_a_read_make_one_more_read() {
    let mut reads = DeviceReads::default();
    assert!(reads.ask());
    // Thirty `devices.changed` pushes (thirty Macs reconnecting) while the first read runs.
    for _ in 0..30 {
        assert!(!reads.ask());
    }
    assert!(reads.finished(), "one more read for every ask that came meanwhile");
    assert!(!reads.finished(), "and then the reader stops");
    assert!(reads.ask(), "a later ask starts it again");
}

#[test]
fn an_older_read_never_replaces_a_newer_list() {
    let mut reads = DeviceReads::default();
    let slow = reads.start();
    let fast = reads.start();
    assert!(reads.apply(fast));
    assert!(!reads.apply(slow));
}
