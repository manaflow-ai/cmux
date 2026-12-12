//! Streams an app opens (`streams.rs`, FEEDBACK 5) through a real host process: the open is
//! checked and answered before any item, items flow within the credit window, and a close, a
//! grant change or a refused open stops the stream.

use cmux_app_host::protocol::STREAM_WINDOW;

use super::*;

const APP: &str = "cmux/streamer";

/// A fixture with `cmux/streamer`, which asks for `terminal:execute` (what `terminal.attach`
/// needs) and holds it.
fn streamer() -> Fixture {
    let root = temp_dir();
    write_app(&root.0.join("bundled"), "streamer", APP, json!({ "terminal:execute": "Watch." }));
    let f = fixture_with(&[], Duration::from_secs(60), root);
    f.install(APP);
    f.set("grant", APP, Origin::User, |o| o.grant = Some(("terminal:execute".into(), true)))
        .unwrap();
    f.supervisor.logs(CLIENT, APP, true);
    f
}

fn open(f: &Fixture, app: &str, stream: Value) {
    f.mount("m1", app, "cmux.section/1", json!({ "open_stream": stream }));
}

fn log(f: &Fixture, what: &str, pred: impl Fn(&str) -> bool) -> String {
    f.wait(what, |e| e["event"] == "apps-log" && e["message"].as_str().is_some_and(&pred))["message"]
        .as_str()
        .unwrap()
        .to_string()
}

/// Every log line of `app` so far, oldest first.
fn lines(f: &Fixture, app: &str) -> Vec<String> {
    f.supervisor.logs(CLIENT, app, false)["lines"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|line| line["message"].as_str().map(str::to_string))
        .collect()
}

fn items(lines: &[String]) -> usize {
    lines.iter().filter(|l| l.starts_with(&format!("event-body {STREAM_SUB} {{\"item\""))).count()
}

/// The host has handled everything it was sent before this: its own lines come in order.
fn barrier(f: &Fixture, app: &str, name: &str) {
    let key = super::super::supervisor::HostKey { app: app.into(), preview: false };
    let process = f.supervisor.inner.lock().unwrap().hosts[&key].process.clone().unwrap();
    process.send(&ToHost::Settings { values: json!({ "test_event_barrier": name }) });
    log(f, name, |m| m == name);
}

#[test]
fn an_app_reads_every_item_of_a_stream_it_opened_after_the_open_is_answered() {
    let f = streamer();
    open(
        &f,
        APP,
        json!({ "consume": true, "params": { "terminal": "term_1", "items": 10, "end": true } }),
    );
    log(&f, "the end", |m| m.starts_with(&format!("event-body {STREAM_SUB} {{\"end\"")));
    let lines = lines(&f, APP);
    let opened = lines.iter().position(|l| l.starts_with("stream-open true")).expect("open answer");
    let first = lines.iter().position(|l| l.starts_with(&format!("event {STREAM_SUB}"))).unwrap();
    assert!(opened < first, "an item reached the app before the open's answer: {lines:?}");
    assert!(lines[opened].contains("stream_test"), "{lines:?}");
    assert_eq!(items(&lines), 10, "{lines:?}");
    let ended = lines.iter().filter(|l| l.contains("\"end\"")).collect::<Vec<_>>();
    assert_eq!(ended.len(), 1, "{lines:?}");
    assert!(ended[0].contains("completed"), "{lines:?}");
    // The end forgot the stream: the host holds none.
    let key = super::super::supervisor::HostKey { app: APP.into(), preview: false };
    assert!(f.supervisor.inner.lock().unwrap().hosts[&key].streams.is_empty());
}

/// An app that answers no item gets the window and no more: the producer waits for credit.
#[test]
fn an_app_that_consumes_nothing_gets_only_the_window() {
    let f = streamer();
    open(&f, APP, json!({ "params": { "terminal": "term_1", "items": 50 } }));
    let last = format!("event-body {STREAM_SUB} {{\"item\":{{\"n\":{}}}}}", STREAM_WINDOW - 1);
    log(&f, "the window's last item", |m| m == last);
    barrier(&f, APP, "after the window");
    assert_eq!(items(&lines(&f, APP)), STREAM_WINDOW);
    assert!(!f.router.streams.lock().unwrap()[0].is_closed());
}

#[test]
fn closing_a_stream_stops_its_producer() {
    let f = streamer();
    open(
        &f,
        APP,
        json!({ "consume": true, "close_after": 2, "params": { "terminal": "term_1", "items": 1000 } }),
    );
    log(&f, "the second item", |m| {
        m == format!("event-body {STREAM_SUB} {{\"item\":{{\"n\":1}}}}")
    });
    barrier(&f, APP, "after the close");
    assert!(f.router.streams.lock().unwrap()[0].is_closed(), "unsubscribe left the stream open");
    assert!(items(&lines(&f, APP)) <= 2 + STREAM_WINDOW);
}

#[test]
fn a_grant_change_closes_the_stream_opened_under_the_old_grant() {
    let f = streamer();
    open(&f, APP, json!({ "params": { "terminal": "term_1", "items": 1 } }));
    log(&f, "the item", |m| m.starts_with(&format!("event-body {STREAM_SUB}")));
    f.set("revoke", APP, Origin::User, |o| o.grant = Some(("terminal:execute".into(), false)))
        .unwrap();
    assert!(f.router.streams.lock().unwrap()[0].is_closed());
}

#[test]
fn an_open_without_the_scope_a_refused_open_and_a_plain_call_are_refused() {
    // `cmux/demo` lacks `terminal:execute`.
    let f = fixture();
    f.install("cmux/demo");
    f.supervisor.logs(CLIENT, "cmux/demo", true);
    open(&f, "cmux/demo", json!({ "params": { "terminal": "term_1" } }));
    let refused = log(&f, "the refusal", |m| m.starts_with("stream-open false"));
    assert!(refused.contains("scope.missing"), "{refused}");
    assert!(f.router.streams.lock().unwrap().is_empty());

    let f = streamer();
    open(&f, APP, json!({ "params": { "terminal": "term_1", "refuse": true } }));
    let refused = log(&f, "the router's refusal", |m| m.starts_with("stream-open false"));
    assert!(refused.contains("selector.not_found"), "{refused}");
    let key = super::super::supervisor::HostKey { app: APP.into(), preview: false };
    assert!(f.supervisor.inner.lock().unwrap().hosts[&key].streams.is_empty());
    // A stream op as a plain call, and a plain op as a stream.
    let called = f.call("m1", "terminal.attach", json!({ "terminal": "term_1" }), false);
    assert_eq!(called["ok"], false);
    assert_eq!(called["body"]["code"], "validation.invalid", "{called}");
    f.mount(
        "m2",
        APP,
        "cmux.section/1",
        json!({ "open_stream": { "op": "workspace.list", "params": {} } }),
    );
    let refused = log(&f, "a read as a stream", |m| m.starts_with("stream-open false"));
    assert!(
        refused.contains("scope.missing") || refused.contains("validation.invalid"),
        "{refused}"
    );
}
