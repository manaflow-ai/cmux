use super::*;

fn survey(signed_in: bool) -> Survey {
    Survey {
        base: "http://127.0.0.1:11434".into(),
        running: true,
        signed_in: Some(signed_in),
        ..Survey::default()
    }
}

/// The server runs what it can; the key goes to ollama.com alone, and only for a cloud model.
#[test]
fn a_model_runs_where_it_can() {
    let to = |signed_in, key, name| Route::new(&survey(signed_in), key, name);
    let local = to(false, Some("k"), "qwen3:8b");
    assert_eq!((local.base.as_str(), local.key), ("http://127.0.0.1:11434", None));
    let signed = to(true, Some("k"), "glm-5.4:cloud");
    assert_eq!((signed.base.as_str(), signed.key), ("http://127.0.0.1:11434", None));
    let keyed = to(false, Some("k"), "gpt-oss:20b-cloud");
    assert_eq!((keyed.base.as_str(), keyed.model.as_str()), (CLOUD, "gpt-oss:20b"));
    assert_eq!(keyed.key.as_deref(), Some("k"));
    // The person's own model, named like a cloud one.
    let mut own = survey(false);
    own.models.push(crate::ollama::Model {
        name: "mine:my-cloud".into(),
        context: None,
        reasoning: false,
        vision: false,
        cloud: false,
    });
    let own = Route::new(&own, Some("k"), "mine:my-cloud");
    assert_eq!((own.key, own.cloud, own.model.as_str()), (None, false, "mine:my-cloud"));
}

#[test]
fn a_models_levels_and_context_are_what_its_server_names() {
    let shown = json!({
        "thinking": {"values": [false, true, "high"], "default": true},
        "model_info": {"qwen3.context_length": 262_144},
    });
    let local = Ability::read(&shown, None, false);
    assert_eq!(local.levels, ["off", "thinking", "high"]);
    assert_eq!(local.default_level.as_deref(), Some("thinking"));
    assert_eq!((local.window, local.num_ctx), (LOCAL_CONTEXT, Some(LOCAL_CONTEXT)));
    assert_eq!(local.think(Some("off")), Some(json!(false)));
    assert_eq!(local.think(Some("high")), Some(json!("high")));
    assert_eq!(local.think(Some("max")), None);
    let cloud = Ability::read(&shown, None, true);
    assert_eq!((cloud.window, cloud.num_ctx), (262_144, None));
    let set = Ability::read(&json!({"serving_context_length": 64_000}), None, false);
    assert_eq!((set.window, set.num_ctx), (64_000, None));
}

/// A refusal says what the person can do, and never repeats the server's own words.
#[test]
fn a_refusal_is_told_in_plain_words() {
    let route = Route::new(&survey(true), None, "big:cloud");
    for (status, said, told) in [
        (Some(402), "x9", "plan or credit"),
        (Some(403), "this model requires a subscription x9", "plan or credit"),
        (Some(403), "x9", "do not allow"),
        (Some(404), "model 'x9' not found", "ollama pull"),
        (Some(429), "x9", "usage limit"),
        (Some(503), "x9", "busy"),
        (Some(500), "model requires more system memory (x9)", "smaller model"),
        (Some(400), "x9 does not support tools", "cannot use tools"),
        (None, "llama runner at /tmp/x9 ended", "could not run"),
    ] {
        let (code, message) = route.refused(status, said);
        assert_eq!(code, INTERNAL);
        assert!(message.contains(told), "{status:?}: {message}");
        assert!(!message.contains("x9"), "{message}");
    }
    let keyed = Route::new(&survey(false), Some("k9"), "big:cloud");
    let (code, message) = keyed.refused(Some(401), "x9");
    assert_eq!(code, AUTH_REQUIRED);
    assert!(message.contains("did not accept your API key"), "{message}");
    assert!(!message.contains("OLLAMA_") && !message.contains("k9"), "{message}");
    let (code, message) = route.refused(Some(401), "x9");
    assert_eq!(code, AUTH_REQUIRED);
    assert!(
        message.starts_with("Authentication required: Run `cmux acp ollama-agent login`"),
        "{message}"
    );
}

/// A busy server is asked again without the person, within the request's bound; one that refuses
/// for good is asked once.
#[tokio::test]
async fn a_busy_server_is_asked_again() {
    use std::io::{Read as _, Write as _};
    let short = Some(Duration::from_millis(400));
    for (statuses, bound, answered) in [
        (&["503 Busy", "200 OK"][..], None, true),
        (&["503 Busy"][..], short, false),
        (&["404 None"][..], None, false),
    ] {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            for status in statuses {
                let (mut stream, _) = listener.accept().unwrap();
                let _ = stream.read(&mut [0; 4096]).unwrap();
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{{}}"
                )
                .unwrap();
            }
        });
        let route = Route::new(&Survey { base, ..survey(true) }, None, "small:1b");
        let sent = route.post("/api/chat", &json!({}), bound).unwrap().send().await;
        assert_eq!(sent.is_ok(), answered);
        // Every answer was asked for; one more try would have found nobody there.
        server.join().unwrap();
        assert!(
            !sent.is_err_and(|(_, said)| said.starts_with("No Ollama")),
            "asked once too often"
        );
    }
}
