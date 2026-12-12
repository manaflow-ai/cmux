//! The machine's own pause gate, end to end in its own process (the gate is process-wide, so no other test's
//! request can be refused by it): `cloud_http::pausing_now`, the plain hook cmux-host's Auto mode socket runs when
//! `_acpmux/watchdog_hold` says the VM is about to pause, closes every Cloud poster's idle keep-alive while the
//! guest still runs and dials nothing until `cloud_http::resumed`. Before it was wired, the hook only failed
//! requests in flight: the idle pools stayed open, and the far end's answer or close woke the paused VM
//! (cmuxterm-hq run 46583327754, 1 h round: `lastrcv=4` on cmux-host's socket to `:443` at the 05:04:39Z wake).
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all intact."

use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use cmux_server::cloud_http::{self, JsonPoster};

/// A keep-alive server answering `{}`: its URL, how many connections it took, and how many closed.
fn keep_alive() -> (String, Arc<AtomicUsize>, Arc<AtomicUsize>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let dials = Arc::new(AtomicUsize::new(0));
    let closed = Arc::new(AtomicUsize::new(0));
    let (d, c) = (dials.clone(), closed.clone());
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            d.fetch_add(1, Ordering::SeqCst);
            let c = c.clone();
            std::thread::spawn(move || {
                let mut request = Vec::new();
                let mut byte = [0u8; 1];
                while stream.read_exact(&mut byte).is_ok() {
                    request.push(byte[0]);
                    if request.ends_with(b"\r\n\r\n") {
                        request.clear();
                        if stream
                            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
                            .is_err()
                        {
                            break;
                        }
                    }
                }
                c.fetch_add(1, Ordering::SeqCst);
            });
        }
    });
    (url, dials, closed)
}

#[test]
fn the_pre_pause_hook_closes_the_idle_pools_and_holds_requests_until_the_resume() {
    let (url, dials, closed) = keep_alive();
    let http = JsonPoster::allowing_http().unwrap();
    let get = || http.request_until(&url, None, None, Instant::now() + Duration::from_secs(2));
    assert_eq!(get().unwrap().0, 200);
    assert_eq!(dials.load(Ordering::SeqCst), 1);

    cloud_http::pausing_now();
    let until = Instant::now() + Duration::from_secs(5);
    while closed.load(Ordering::SeqCst) == 0 {
        assert!(Instant::now() < until, "the idle keep-alive closed before the pause");
        std::thread::sleep(Duration::from_millis(10));
    }
    let refused = get().unwrap_err();
    assert!(refused.contains("pausing"), "{refused}");
    assert_eq!(dials.load(Ordering::SeqCst), 1, "nothing dialed during the pause");

    cloud_http::resumed();
    assert_eq!(get().unwrap().0, 200);
    assert_eq!(
        dials.load(Ordering::SeqCst),
        2,
        "the resume's first request dials a fresh connection"
    );
}
