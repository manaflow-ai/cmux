use super::*;
use crate::host::{Caller, Host};
use serde_json::json;
use std::time::{Duration, Instant};

fn caller() -> Caller {
    Caller {
        actor: "uid:501".into(),
        on_behalf_of: None,
        origin: "cli".into(),
        locality: Default::default(),
    }
}

/// A host the daemon just started on an agent connect: a webkit session
/// opened before the app's provider link is up waits for it (bounded),
/// instead of failing at once with engine_unavailable.
#[test]
fn a_webkit_session_waits_for_the_app_to_connect() {
    let engines = Arc::new(HostEngines::new(crate::host::agent_bundle()));
    let host = Host::new(engines, "/tmp");
    let opened = std::thread::spawn(move || {
        host.dispatch(&caller(), "browser.repl.open", &json!({"session": "w", "engine": "webkit"}))
    });
    std::thread::sleep(Duration::from_millis(200));
    let (app, host_end) = std::os::unix::net::UnixStream::pair().unwrap();
    let driver = crate::provider_link::ProviderDriver::start(
        host_end.try_clone().unwrap(),
        host_end,
        crate::driver::discard_events(),
        Vec::new(),
    )
    .unwrap();
    *engines.provider_slot().lock().unwrap() = Some(driver);
    engines.provider_changed();
    let result = opened.join().unwrap();
    assert!(result.is_ok(), "the session opened once the app connected: {result:?}");
    drop(app);
}

#[test]
fn without_an_app_the_session_fails_after_the_wait() {
    let wait = Duration::from_millis(150);
    let engines = Arc::new(HostEngines::new(crate::host::agent_bundle()).with_provider_wait(wait));
    let host = Host::new(engines, "/tmp");
    let started = Instant::now();
    let error = host
        .dispatch(&caller(), "browser.repl.open", &json!({"session": "w", "engine": "webkit"}))
        .unwrap_err();
    assert!(started.elapsed() >= wait, "it waited");
    assert!(error.message.contains("engine_unavailable"), "{error:?}");
}

fn connect_app(engines: &HostEngines) -> std::os::unix::net::UnixStream {
    let (app, host_end) = std::os::unix::net::UnixStream::pair().unwrap();
    let driver = crate::provider_link::ProviderDriver::start(
        host_end.try_clone().unwrap(),
        host_end,
        crate::driver::discard_events(),
        Vec::new(),
    )
    .unwrap();
    *engines.provider_slot().lock().unwrap() = Some(driver);
    engines.provider_changed();
    app
}

/// An agent in a cmux chat opens its session with no engine (`auto`) and
/// asks `tabs.list({ all: true })` for the person's tabs: with the app
/// connected that session is on the app's tabs, never an empty headless
/// browser (2026-12-16: "The REPL can't see the app's tabs here").
#[test]
fn auto_is_the_apps_engine_while_the_app_is_connected() {
    use crate::host::Engines;
    let engines = Arc::new(HostEngines::new(crate::host::agent_bundle()));
    assert_eq!(engines.auto_engine(true), "headless", "no app yet");
    let app = connect_app(&engines);
    assert_eq!(engines.auto_engine(true), "cef");
    // The shared `default` session never drives the person's tabs.
    assert_eq!(engines.auto_engine(false), "headless");

    let host = Host::new(engines.clone(), "/tmp");
    let opened =
        host.dispatch(&caller(), "browser.repl.open", &json!({"session": "agent-chat"})).unwrap();
    assert_eq!(opened["engine"], "cef", "{opened}");
    // Reopening with auto attaches to the same session on the same engine.
    let again = host
        .dispatch(
            &caller(),
            "browser.repl.open",
            &json!({"session": "agent-chat", "engine": "auto"}),
        )
        .unwrap();
    assert_eq!(again, json!({"session": "agent-chat", "engine": "cef", "created": false}));
    drop(app);
}

/// The first eval of a named session opens it on the app's tabs too.
#[test]
fn an_eval_that_opens_its_session_takes_the_apps_engine() {
    let engines = Arc::new(HostEngines::new(crate::host::agent_bundle()));
    let app = connect_app(&engines);
    let host = Host::new(engines, "/tmp");
    host.dispatch(&caller(), "browser.repl.eval", &json!({"session": "agent-chat", "code": "1"}))
        .unwrap();
    let list = host.dispatch(&caller(), "browser.repl.list", &json!({})).unwrap();
    let row =
        list.as_array().into_iter().flatten().find(|row| row["session"] == "agent-chat").cloned();
    assert_eq!(row.as_ref().map(|row| row["engine"].clone()), Some(json!("cef")), "{list}");
    drop(app);
}

/// A closed app link is no app: `auto` is headless again.
#[test]
fn auto_is_headless_once_the_app_left() {
    use crate::host::Engines;
    let engines = Arc::new(HostEngines::new(crate::host::agent_bundle()));
    let app = connect_app(&engines);
    *engines.provider_slot().lock().unwrap() = None;
    engines.provider_changed();
    assert_eq!(engines.auto_engine(true), "headless");
    drop(app);
}
