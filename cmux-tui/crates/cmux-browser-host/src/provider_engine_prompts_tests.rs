//! A tab's prompt (`BrowserPrompt`) reaches a provider session as a dialog,
//! on either engine, and the session's answer reaches the app
//! (crate::provider_prompts).

use super::tests::{FakeApp, tab};
use super::*;
use crate::provider::Frame;

fn listening(
    provider: &Arc<ProviderDriver>,
    kind: &str,
) -> (ProviderEngine, Arc<Mutex<Vec<DriverEvent>>>) {
    let seen: Arc<Mutex<Vec<DriverEvent>>> = Arc::default();
    let sink_seen = seen.clone();
    let lease =
        LeaseCaller { session: "s1".into(), origin: "mcp".into(), ..LeaseCaller::default() };
    let engine = ProviderEngine::new(
        provider.clone(),
        kind,
        Arc::from("/* agent */"),
        Arc::new(move |event: DriverEvent| sink_seen.lock().unwrap().push(event)),
        lease,
    )
    .unwrap();
    (engine, seen)
}

fn wait_for(seen: &Arc<Mutex<Vec<DriverEvent>>>, name: &str) -> Value {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        if let Some(event) = seen.lock().unwrap().iter().find(|e| e.name == name) {
            return event.payload.clone();
        }
        assert!(std::time::Instant::now() < deadline, "no {name}: {:?}", seen.lock().unwrap());
        std::thread::yield_now();
    }
}

fn prompt_calls(app: &FakeApp) -> Vec<Value> {
    app.frames
        .lock()
        .unwrap()
        .iter()
        .filter_map(|f| match f {
            Frame::Call { method, params, .. } if method == "prompt.respond" => {
                Some(params.clone())
            }
            _ => None,
        })
        .collect()
}

/// The 2026-12-04 screenshot on a Chromium tab: "wants to open" reaches the
/// session as `dialog.opened`, and its accept goes to the app as Open this
/// time (never through the tab's CDP relay, which knows no such dialog).
#[test]
fn an_external_app_prompt_reaches_the_session_and_its_answer_reaches_the_app() {
    for (target, engine) in [("c1", "cef"), ("W", "webkit")] {
        let (app, provider) = FakeApp::start(vec![tab("W", "webkit"), tab("c1", "cef")]);
        let (session, seen) = listening(&provider, engine);
        app.send(Frame::Event {
            name: "prompt.opened".into(),
            payload: json!({"targetId": target, "promptId": "P1", "origin": "https://appstoreconnect.apple.com",
                "prompt": {"kind": "openExternalApp", "app": "Transporter", "scheme": "itms-apps"}}),
        });
        let dialog = wait_for(&seen, "dialog.opened");
        assert_eq!(dialog["dialogId"], "prompt:P1", "{engine}");
        assert_eq!(dialog["type"], "externalApp");
        assert!(!seen.lock().unwrap().iter().any(|e| e.name.starts_with("prompt.")));
        session
            .call(
                "dialog.respond",
                &json!({"targetId": target, "dialogId": "prompt:P1", "accept": true}),
            )
            .unwrap();
        assert_eq!(
            prompt_calls(&app),
            vec![json!({"targetId": target, "promptId": "P1", "response": {"kind": "allowOnce"}})],
            "{engine}"
        );
        // Answered: a second answer finds no prompt.
        let again = session.call(
            "dialog.respond",
            &json!({"targetId": target, "dialogId": "prompt:P1", "accept": true}),
        );
        assert_eq!(again.unwrap_err().code, crate::protocol::ErrorCode::NotFound);
        if engine == "cef" {
            assert!(
                app.frames.lock().unwrap().iter().all(|f| !matches!(f, Frame::CdpAttach { .. }))
            );
        }
    }
}

/// A password prompt is listed to the agent, which may only dismiss it.
#[test]
fn a_sign_in_prompt_is_the_persons_to_accept() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit"), tab("c1", "cef")]);
    let (session, seen) = listening(&provider, "cef");
    app.send(Frame::Event {
        name: "prompt.opened".into(),
        payload: json!({"targetId": "c1", "promptId": "A", "origin": "https://a.test",
            "prompt": {"kind": "credentials", "host": "a.test"}}),
    });
    assert_eq!(wait_for(&seen, "dialog.opened")["needsPerson"], true);
    let refused = session
        .call("dialog.respond", &json!({"targetId": "c1", "dialogId": "prompt:A", "accept": true}))
        .unwrap_err();
    assert_eq!(refused.code, crate::protocol::ErrorCode::Forbidden);
    assert!(prompt_calls(&app).is_empty());
    session.call("dialog.respond", &json!({"targetId": "c1", "dialogId": "prompt:A"})).unwrap();
    assert_eq!(prompt_calls(&app)[0]["response"], json!({"kind": "cancel"}));
}
