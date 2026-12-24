//! Tests of daemon/connect.rs.

use super::*;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

async fn dial_unaccepted(socket: std::path::PathBuf) -> Result<()> {
    // bounded: test helper intentionally blocks on an unaccepted UnixListener inside tokio::time::timeout
    let mut stream = tokio::net::UnixStream::connect(&socket).await?;
    stream.write_all(b"hello\n").await?;
    let mut buf = [0u8; 16];
    let _ = stream.read(&mut buf).await?;
    Ok(())
}

#[tokio::test]
async fn start_and_connect_bounds_post_start_dial_against_wedged_listener() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    // Keep the listener bound without ever calling accept(), simulating a wedged accept loop.
    let _wedged = tokio::net::UnixListener::bind(&socket).unwrap();
    let timing = ConnectTiming {
        dial_bound: Duration::from_millis(80),
        probe_bound: Duration::from_millis(80),
        retry_delay: Duration::from_millis(10),
        handover_budget: Duration::from_secs(5),
    };
    let outcome = tokio::time::timeout(
        Duration::from_secs(1),
        start_and_connect_loop(
            dir.path(),
            &socket,
            || dial_unaccepted(socket.clone()),
            || async { Ok(r#"{"ready":true}"#.to_owned()) },
            None,
            timing,
        ),
    )
    .await;
    let err = outcome
        .expect("post-start dial must be bounded instead of hanging forever")
        .expect_err("wedged listener must fail the dial");
    assert!(err.to_string().contains("timed out"), "{err:#}");
}

#[tokio::test]
async fn start_and_connect_bounds_handover_retry_dial_against_wedged_listener() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    // Keep the listener bound without ever calling accept(), simulating a wedged lock holder.
    let _wedged = tokio::net::UnixListener::bind(&socket).unwrap();
    let timing = ConnectTiming {
        dial_bound: Duration::from_millis(80),
        probe_bound: Duration::from_millis(80),
        retry_delay: Duration::from_millis(10),
        handover_budget: Duration::from_secs(5),
    };
    let start_calls = Arc::new(AtomicUsize::new(0));
    let connect_calls = Arc::new(AtomicUsize::new(0));

    let start_calls_for_start = Arc::clone(&start_calls);
    let connect_calls_for_connect = Arc::clone(&connect_calls);
    let socket_for_connect = socket.clone();

    let outcome = tokio::time::timeout(
        Duration::from_secs(1),
        start_and_connect_loop(
            dir.path(),
            &socket,
            move || {
                let call = connect_calls_for_connect.fetch_add(1, Ordering::SeqCst);
                let socket = socket_for_connect.clone();
                async move {
                    if call == 0 {
                        Err(anyhow!("transient post-start connect failure"))
                    } else {
                        dial_unaccepted(socket).await
                    }
                }
            },
            move || {
                let call = start_calls_for_start.fetch_add(1, Ordering::SeqCst);
                async move {
                    if call == 0 {
                        Ok(r#"{"ready":false,"lockHeld":true}"#.to_owned())
                    } else {
                        Err(anyhow!("reached next iteration after bounded retry"))
                    }
                }
            },
            None,
            timing,
        ),
    )
    .await;
    let err = outcome
        .expect("handover retry dial must be bounded instead of hanging forever")
        .expect_err("second start returns sentinel error");
    assert!(err.to_string().contains("reached next iteration"), "{err:#}");
    assert_eq!(connect_calls.load(Ordering::SeqCst), 2);
    assert_eq!(start_calls.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn start_and_connect_bounds_lock_held_dials_against_wedged_listener() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    // Keep the listener bound without ever calling accept(), simulating a wedged lock holder.
    let _wedged = tokio::net::UnixListener::bind(&socket).unwrap();
    let timing = ConnectTiming {
        dial_bound: Duration::from_secs(30),
        probe_bound: Duration::from_millis(80),
        retry_delay: Duration::from_millis(10),
        handover_budget: Duration::from_secs(5),
    };
    let start_calls = Arc::new(AtomicUsize::new(0));
    let connect_calls = Arc::new(AtomicUsize::new(0));

    let start_calls_for_start = Arc::clone(&start_calls);
    let connect_calls_for_connect = Arc::clone(&connect_calls);
    let socket_for_connect = socket.clone();

    let outcome = tokio::time::timeout(
        Duration::from_secs(1),
        start_and_connect_loop(
            dir.path(),
            &socket,
            move || {
                connect_calls_for_connect.fetch_add(1, Ordering::SeqCst);
                dial_unaccepted(socket_for_connect.clone())
            },
            move || {
                let call = start_calls_for_start.fetch_add(1, Ordering::SeqCst);
                async move {
                    if call == 0 {
                        Ok(r#"{"ready":false,"lockHeld":true}"#.to_owned())
                    } else {
                        Err(anyhow!("looped after both bounded lockHeld dials"))
                    }
                }
            },
            None,
            timing,
        ),
    )
    .await;
    let err = outcome
        .expect("both lockHeld dials must use probe_bound instead of hanging")
        .expect_err("second start returns sentinel error");
    assert!(err.to_string().contains("looped after both bounded lockHeld dials"), "{err:#}");
    assert_eq!(connect_calls.load(Ordering::SeqCst), 2);
    assert_eq!(start_calls.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn start_and_connect_bounds_repeated_lock_held_without_live_pid() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    // No `daemon.lock` exists in `dir`, so `wait_on_holder_in` returns `Ok(None)` every iteration.
    // Even if `start` keeps reporting `lockHeld: true`, the loop must exit within `handover_budget`.
    let timing = ConnectTiming {
        dial_bound: Duration::from_millis(40),
        probe_bound: Duration::from_millis(40),
        retry_delay: Duration::from_millis(15),
        handover_budget: Duration::from_millis(100),
    };
    let start_calls = Arc::new(AtomicUsize::new(0));
    let start_calls_for_start = Arc::clone(&start_calls);

    let outcome = tokio::time::timeout(
        Duration::from_secs(1),
        start_and_connect_loop(
            dir.path(),
            &socket,
            || async { Err::<(), _>(anyhow!("still not accepting")) },
            move || {
                start_calls_for_start.fetch_add(1, Ordering::SeqCst);
                async { Ok(r#"{"ready":false,"lockHeld":true}"#.to_owned()) }
            },
            None,
            timing,
        ),
    )
    .await;
    let err = outcome
        .expect("repeated lockHeld retries must exit within handover_budget")
        .expect_err("permanently wedged lock holder must fail");
    assert!(err.to_string().contains("timed out"), "{err:#}");
    assert!(start_calls.load(Ordering::SeqCst) >= 1);
}
