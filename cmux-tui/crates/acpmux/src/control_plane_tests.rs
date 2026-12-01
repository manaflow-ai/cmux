use super::*;

#[test]
fn the_env_turns_it_off_only_by_an_off_word() {
    assert!(env_allows(None));
    assert!(env_allows(Some("1")));
    for off in ["0", "off", "false", "no", " 0 "] {
        assert!(!env_allows(Some(off)), "{off:?}");
    }
}

#[test]
fn a_process_that_is_not_the_daemon_serves_as_before() {
    // No `mark_daemon_process` in a test binary: no plane, no step below it.
    assert!(!enabled());
}

/// What a connection spawns lands on the main runtime, while the connection itself runs on the
/// control runtime: a handler's `tokio::spawn` must never fill the control plane with batch work.
#[test]
fn a_spawn_inside_a_connection_lands_on_the_main_runtime() {
    let main = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .thread_name("main-rt")
        .enable_all()
        .build()
        .unwrap();
    let control = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .thread_name("control-rt")
        .enable_all()
        .build()
        .unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let fut = async move {
        let here = std::thread::current().name().map(str::to_owned);
        let spawned = tokio::spawn(async { std::thread::current().name().map(str::to_owned) })
            .await
            .unwrap();
        tx.send((here, spawned)).unwrap();
    };
    control.spawn(OnMain { main: main.handle().clone(), inner: Box::pin(fut) });
    let (here, spawned) = rx.recv_timeout(std::time::Duration::from_secs(10)).unwrap();
    assert_eq!(here.as_deref(), Some("control-rt"));
    assert_eq!(spawned.as_deref(), Some("main-rt"));
}
