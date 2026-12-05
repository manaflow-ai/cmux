use std::io::{Read, Write};
use std::net::TcpListener;
use std::time::{Duration, Instant};

use super::JsonPoster;
use serde_json::json;

fn server(response: Vec<u8>) -> (String, std::thread::JoinHandle<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let task = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
        let mut request = Vec::new();
        let mut byte = [0u8; 1];
        while !request.ends_with(b"\r\n\r\n") {
            stream.read_exact(&mut byte).unwrap();
            request.push(byte[0]);
        }
        let _ = stream.write_all(&response);
        String::from_utf8(request).unwrap()
    });
    (url, task)
}

#[test]
fn vm_receiver_client_http_never_redirects_bearer() {
    let target = TcpListener::bind("127.0.0.1:0").unwrap();
    target.set_nonblocking(true).unwrap();
    let (url,task)=server(format!("HTTP/1.1 307 Temporary Redirect\r\nLocation: http://{}/stolen\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",target.local_addr().unwrap()).into_bytes());
    let http = JsonPoster::allowing_http().unwrap();
    let (status, _) = http
        .request_until(
            &url,
            Some(&json!({})),
            Some("private-test-bearer"),
            Instant::now() + Duration::from_secs(1),
        )
        .unwrap();
    assert_eq!(status, 307);
    assert_eq!(target.accept().unwrap_err().kind(), std::io::ErrorKind::WouldBlock);
    assert!(
        task.join()
            .unwrap()
            .to_ascii_lowercase()
            .contains("authorization: bearer private-test-bearer")
    );
}

#[test]
fn vm_receiver_client_http_limits_body_with_and_without_content_length() {
    for length in [true, false] {
        let header = if length { "Content-Length: 1048577\r\n" } else { "" };
        let mut response =
            format!("HTTP/1.1 200 OK\r\n{header}Connection: close\r\n\r\n").into_bytes();
        response.extend(vec![b'x'; 1048577]);
        let (url, task) = server(response);
        assert!(
            JsonPoster::allowing_http()
                .unwrap()
                .request_until(&url, None, None, Instant::now() + Duration::from_secs(1))
                .is_err()
        );
        assert!(task.join().unwrap().starts_with("GET /test "));
    }
}

#[test]
fn vm_receiver_client_http_deadline_covers_stalled_response_body() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let (release, held) = std::sync::mpsc::channel::<()>();
    let task = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{").unwrap();
        let _ = held.recv_timeout(Duration::from_secs(2));
    });
    let http = JsonPoster::allowing_http().unwrap();
    let started = Instant::now();
    assert!(http.request_until(&url, None, None, started + Duration::from_millis(200)).is_err());
    let _ = release.send(());
    task.join().unwrap();
    assert!(started.elapsed() < Duration::from_secs(2));
}

#[test]
fn vm_receiver_client_http_refuses_get_credentials_before_io() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    assert!(
        JsonPoster::allowing_http()
            .unwrap()
            .request_until(
                &url,
                None,
                Some("private-test-bearer"),
                Instant::now() + Duration::from_secs(1)
            )
            .is_err()
    );
    assert_eq!(listener.accept().unwrap_err().kind(), std::io::ErrorKind::WouldBlock);
}

#[test]
fn vm_receiver_client_http_errors_do_not_echo_rejected_urls() {
    let url = "http://private-test-bearer@127.0.0.1/private-policy";
    let error = JsonPoster::allowing_http()
        .unwrap()
        .request_until(url, None, None, Instant::now() + Duration::from_secs(1))
        .unwrap_err();
    assert!(!error.contains(url) && !error.contains("private-test-bearer"));
}

#[test]
fn vm_receiver_client_http_can_retry_after_cancelling_a_body() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let (release, held) = std::sync::mpsc::channel::<()>();
    let stalled = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{").unwrap();
        let _ = held.recv_timeout(Duration::from_secs(2));
    });
    let http = JsonPoster::allowing_http().unwrap();
    let answer = http.request_until(&url, None, None, Instant::now() + Duration::from_millis(200));
    let _ = release.send(());
    stalled.join().unwrap();
    assert!(answer.is_err());
    let (url, ready) = server(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}".to_vec());
    let (status, bytes) =
        http.request_until(&url, None, None, Instant::now() + Duration::from_secs(1)).unwrap();
    ready.join().unwrap();
    assert_eq!(status, 200);
    assert_eq!(bytes, b"{}");
}

#[tokio::test]
async fn vm_receiver_client_http_from_a_blocking_executor_thread() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let url = format!("http://{address}/test");
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(4))).unwrap();
        let mut headers = Vec::new();
        let mut byte = [0; 1];
        while !headers.ends_with(b"\r\n\r\n") && headers.len() < 8192 {
            if stream.read(&mut byte).ok() != Some(1) {
                return;
            }
            headers.push(byte[0]);
        }
        let _ = stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    });
    let answer = tokio::task::spawn_blocking(move || {
        JsonPoster::allowing_http().unwrap().request_until(
            &url,
            None,
            None,
            Instant::now() + Duration::from_secs(3),
        )
    })
    .await;
    // Also unblock accept if the client refused before connecting. Both owned
    // threads finish before the test reports the behavioral failure.
    let _ = std::net::TcpStream::connect(address);
    server.join().unwrap();
    let (status, bytes) = answer.unwrap().expect("HTTP refused a blocking executor thread");
    assert_eq!(status, 200);
    assert_eq!(bytes, b"{}");
}

#[test]
fn a_reset_drops_the_pooled_connection() {
    // After a pause the pooled connection is dead and nothing says so: a request on it hangs to its 20 s bound.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let accepted = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let counted = accepted.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            counted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            // Keep-alive: answer each request on the connection until it closes.
            std::thread::spawn(move || {
                let mut request = Vec::new();
                let mut byte = [0u8; 1];
                while stream.read_exact(&mut byte).is_ok() {
                    request.push(byte[0]);
                    if request.ends_with(b"\r\n\r\n") {
                        request.clear();
                        let ok = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
                        if stream.write_all(ok).is_err() {
                            return;
                        }
                    }
                }
            });
        }
    });
    let http = JsonPoster::allowing_http().unwrap();
    let get = || http.request_until(&url, None, None, Instant::now() + Duration::from_secs(2));
    assert_eq!(get().unwrap().0, 200);
    assert_eq!(get().unwrap().0, 200);
    let dials = || accepted.load(std::sync::atomic::Ordering::SeqCst);
    assert_eq!(dials(), 1, "the pool reuses its connection");
    http.reset();
    assert_eq!(get().unwrap().0, 200);
    assert_eq!(dials(), 2, "after a reset the next request dials a fresh connection");
}

#[test]
fn an_address_change_fails_the_request_in_flight_and_drops_the_pool() {
    // A late network attach can leave a connection dead with nothing saying so: the request fails at once instead of
    // at its 20 s bound, and the retry dials a fresh connection.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let accepted = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let counted = accepted.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            let dial = counted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            std::thread::spawn(move || {
                let mut request = Vec::new();
                let mut byte = [0u8; 1];
                while stream.read_exact(&mut byte).is_ok() {
                    request.push(byte[0]);
                    if request.ends_with(b"\r\n\r\n") {
                        request.clear();
                        let ok = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
                        if stream.write_all(ok).is_err() {
                            return;
                        }
                        // The first connection answers once, then goes silent like a dead route.
                        if dial == 0 {
                            let _ = stream.read_to_end(&mut Vec::new());
                            return;
                        }
                    }
                }
            });
        }
    });
    let network = tokio::sync::watch::Sender::new(0u64);
    let http = JsonPoster::allowing_http_on(&network).unwrap();
    let get = || http.request_until(&url, None, None, Instant::now() + Duration::from_secs(10));
    assert_eq!(get().unwrap().0, 200);
    let change = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(300));
        network.send_modify(|changes| *changes += 1);
        network
    });
    let started = Instant::now();
    assert!(get().is_err(), "the pooled connection is silent");
    let _network = change.join().unwrap();
    assert!(started.elapsed() < Duration::from_secs(5), "the change failed the request at once");
    assert_eq!(get().unwrap().0, 200);
    assert_eq!(
        accepted.load(std::sync::atomic::Ordering::SeqCst),
        2,
        "the retry dialed a fresh connection"
    );
}

#[test]
fn an_address_change_between_requests_drops_the_pool() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let accepted = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let counted = accepted.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            counted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            std::thread::spawn(move || {
                let mut request = Vec::new();
                let mut byte = [0u8; 1];
                while stream.read_exact(&mut byte).is_ok() {
                    request.push(byte[0]);
                    if request.ends_with(b"\r\n\r\n") {
                        request.clear();
                        let ok = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
                        if stream.write_all(ok).is_err() {
                            return;
                        }
                    }
                }
            });
        }
    });
    let network = tokio::sync::watch::Sender::new(0u64);
    let http = JsonPoster::allowing_http_on(&network).unwrap();
    let get = || http.request_until(&url, None, None, Instant::now() + Duration::from_secs(2));
    assert_eq!(get().unwrap().0, 200);
    network.send_modify(|changes| *changes += 1);
    assert_eq!(get().unwrap().0, 200);
    assert_eq!(
        accepted.load(std::sync::atomic::Ordering::SeqCst),
        2,
        "the change dropped the pooled connection"
    );
}

/// A listener whose accept queue is full: the kernel drops a new connect's
/// SYN (`tcp_abort_on_overflow` off, Linux's default), so the connect hangs
/// with nothing failing it, as one sent over a fresh Cloud machine's old
/// addresses or routes before its late network attach does. At `attach` the
/// queue is drained and every later connection gets a 200.
#[cfg(target_os = "linux")]
fn attaches_late(attach: Duration) -> (String, std::thread::JoinHandle<()>) {
    use std::os::fd::AsRawFd;
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    // SAFETY: listen(2) on a socket this test owns, to shrink its backlog.
    assert_eq!(unsafe { libc::listen(listener.as_raw_fd(), 0) }, 0);
    let address = listener.local_addr().unwrap();
    let filler = std::net::TcpStream::connect(address).unwrap();
    let task = std::thread::spawn(move || {
        std::thread::sleep(attach);
        drop(filler);
        let _ = listener.accept();
        listener.set_nonblocking(true).unwrap();
        let until = Instant::now() + Duration::from_secs(15);
        while Instant::now() < until {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    stream.set_nonblocking(false).unwrap();
                    stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
                    let mut request = Vec::new();
                    let mut byte = [0u8; 1];
                    while !request.ends_with(b"\r\n\r\n") && stream.read_exact(&mut byte).is_ok() {
                        request.push(byte[0]);
                    }
                    let _ = stream.write_all(
                        b"HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}",
                    );
                }
                Err(_) => std::thread::sleep(Duration::from_millis(10)),
            }
        }
    });
    (format!("http://{address}/bind"), task)
}

/// A request whose connect hangs until the network attaches answers about one
/// connect timeout after the attach, not at the 10 s connect bound (an error
/// then, so the caller's retry came after its backoff) or the 20 s request
/// bound.
#[cfg(target_os = "linux")]
#[test]
fn a_connect_that_hangs_until_the_network_attaches_is_made_again() {
    const ATTACH: Duration = Duration::from_millis(7_500);
    let (url, task) = attaches_late(ATTACH);
    let http = JsonPoster::allowing_http().unwrap();
    let started = Instant::now();
    let answer =
        http.request_until(&url, Some(&json!({})), None, started + Duration::from_secs(15));
    let took = started.elapsed();
    eprintln!(
        "connect-hang harness: attach {ATTACH:?}, answered {:?} in {took:?}",
        answer.as_ref().map(|a| a.0)
    );
    assert_eq!(answer.unwrap().0, 200);
    // One connect timeout (2 s) after the attach, plus slack for a loaded host.
    assert!(took < ATTACH + Duration::from_millis(3_500), "{took:?}");
    task.join().unwrap();
}

/// A connect refused at once is no hang: it fails at once, as before, and is
/// not made again in a loop until the deadline.
#[test]
fn a_refused_connect_fails_at_once() {
    let closed = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let http = JsonPoster::allowing_http().unwrap();
    let started = Instant::now();
    let answer = http.request_until(
        &format!("http://{closed}/bind"),
        Some(&json!({})),
        None,
        started + Duration::from_secs(5),
    );
    assert!(answer.is_err());
    assert!(started.elapsed() < Duration::from_secs(1), "{:?}", started.elapsed());
}

/// A raw request sends its bytes as they are and reads an answer past the JSON routes' 1 MiB,
/// up to its own limit and no further.
#[test]
fn a_raw_request_carries_bytes_both_ways_within_its_own_limit() {
    use super::{Payload, RawRequest};
    let sent: Vec<u8> = (0..=255u8).cycle().take(3000).collect();
    let answer = vec![0xA5u8; 1024 * 1024 + 7];
    for limit in [answer.len(), answer.len() - 1] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/chunk", listener.local_addr().unwrap());
        let (body, expect) = (answer.clone(), sent.len());
        let task = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let mut request = Vec::new();
            let mut byte = [0u8; 1];
            while !request.ends_with(b"\r\n\r\n") {
                stream.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            let mut got = vec![0u8; expect];
            stream.read_exact(&mut got).unwrap();
            let head = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(&body);
            (String::from_utf8_lossy(&request).to_ascii_lowercase(), got)
        });
        let http = JsonPoster::allowing_http().unwrap();
        let reply = http.request_raw(&RawRequest {
            method: "PUT",
            url: &url,
            payload: Some(Payload::Bytes(&sent)),
            bearer: Some("private-test-bearer"),
            headers: &[("x-cmux-auto-epoch", "3")],
            within: Duration::from_secs(5),
            limit,
        });
        if limit == answer.len() {
            let reply = reply.unwrap();
            assert_eq!(reply.status, 200);
            assert!(reply.bytes == answer, "the answer's bytes come back as sent");
            let (head, got) = task.join().unwrap();
            assert!(head.starts_with("put /chunk "));
            assert!(head.contains("content-type: application/octet-stream"));
            assert!(head.contains("x-cmux-auto-epoch: 3"));
            assert!(head.contains("authorization: bearer private-test-bearer"));
            assert!(got == sent, "the request's bytes arrive as sent");
        } else {
            assert_eq!(reply.unwrap_err(), "Cloud response too large");
            let _ = task.join();
        }
    }
}

/// The delayed-attach harness (scripts in the PR that adds it): run inside a
/// network namespace where `CMUX_ATTACH_URL`'s address is attached some
/// seconds after this starts. Prints how long the request took.
#[test]
#[ignore = "needs a network namespace whose address attaches late"]
fn attach_harness_request() {
    let url = std::env::var("CMUX_ATTACH_URL").expect("CMUX_ATTACH_URL");
    let http = JsonPoster::allowing_http().unwrap();
    let started = Instant::now();
    let answer =
        http.request_until(&url, Some(&json!({})), None, started + Duration::from_secs(20));
    let took = started.elapsed();
    println!(
        "attach-harness: answered {:?} in {:.2}s",
        answer.as_ref().map(|a| a.0),
        took.as_secs_f64()
    );
}

/// A keep-alive server that counts its dials, answers each request at once, and also notes each connection the
/// client closed (the guest's FIN reaching the far end before the pause, not the far end's after it).
fn counting_keep_alive() -> (
    String,
    std::sync::Arc<std::sync::atomic::AtomicUsize>,
    std::sync::Arc<std::sync::atomic::AtomicUsize>,
) {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let dials = std::sync::Arc::new(AtomicUsize::new(0));
    let closed = std::sync::Arc::new(AtomicUsize::new(0));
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
                        let ok = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
                        if stream.write_all(ok).is_err() {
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

fn wait_for(what: &str, mut done: impl FnMut() -> bool) {
    let until = Instant::now() + Duration::from_secs(5);
    while !done() {
        assert!(Instant::now() < until, "{what}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn a_pause_closes_every_idle_pool_and_no_request_dials_until_the_resume() {
    // paused-vm-wake: an idle pooled keep-alive whose far end closes it mid-pause wakes the guest. Told a pause is
    // coming, the guest closes it itself, while it still runs, and dials nothing until the resume.
    use std::sync::atomic::Ordering;
    static GATE: super::Gate = super::Gate::new();
    let (url, dials, closed) = counting_keep_alive();
    let network = tokio::sync::watch::Sender::new(0u64);
    let a = JsonPoster::allowing_http_gated(&network, &GATE).unwrap();
    let b = JsonPoster::allowing_http_gated(&network, &GATE).unwrap();
    let get = |http: &JsonPoster| {
        http.request_until(&url, None, None, Instant::now() + Duration::from_secs(2))
    };
    assert_eq!(get(&a).unwrap().0, 200);
    assert_eq!(get(&b).unwrap().0, 200);
    assert_eq!(dials.load(Ordering::SeqCst), 2, "each poster pools one connection");
    assert_eq!(closed.load(Ordering::SeqCst), 0);

    assert_eq!(GATE.pausing(&network, Duration::from_secs(30)), 2, "both idle pools closed");
    wait_for("the far end saw both connections closed before the pause", || {
        closed.load(Ordering::SeqCst) == 2
    });

    let refused = get(&a).unwrap_err();
    assert!(refused.contains("pausing"), "{refused}");
    assert!(get(&b).is_err());
    assert_eq!(dials.load(Ordering::SeqCst), 2, "no request dialed during the quiet");

    GATE.resumed();
    assert_eq!(get(&a).unwrap().0, 200);
    assert_eq!(
        dials.load(Ordering::SeqCst),
        3,
        "after the resume the next request dials a fresh connection"
    );
}

#[test]
fn a_pause_fails_a_held_request_in_flight_at_once() {
    // A held long-poll (the carrier ticket ask's 25 s wait, Auto mode's assignments) answered mid-pause wakes the
    // guest: the pause fails it now, and its connection closes before the pause.
    static GATE: super::Gate = super::Gate::new();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/test", listener.local_addr().unwrap());
    let (closed_tx, closed_rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        // Holds the answer back, as a long-poll does, until the client hangs up.
        let _ = stream.read_to_end(&mut Vec::new());
        let _ = closed_tx.send(());
    });
    let network = tokio::sync::watch::Sender::new(0u64);
    let http = JsonPoster::allowing_http_gated(&network, &GATE).unwrap();
    let pause = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(300));
        let closed = GATE.pausing(&network, Duration::from_secs(30));
        (closed, network)
    });
    let started = Instant::now();
    assert!(
        http.request_until(&url, None, None, Instant::now() + Duration::from_secs(20)).is_err()
    );
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "the pause failed the held request at once"
    );
    let (closed, _network) = pause.join().unwrap();
    assert_eq!(closed, 0, "the pool was in use, so the request closed it itself");
    closed_rx
        .recv_timeout(Duration::from_secs(5))
        .expect("the held connection closed before the pause");
    GATE.resumed();
}

#[test]
fn a_pause_that_never_lands_ends_its_quiet_at_the_bound() {
    static GATE: super::Gate = super::Gate::new();
    let network = tokio::sync::watch::Sender::new(0u64);
    GATE.pausing(&network, Duration::from_millis(100));
    assert!(GATE.quiet());
    std::thread::sleep(Duration::from_millis(200));
    assert!(!GATE.quiet(), "the host is not left offline by a pause that did not come");
}
