use super::*;

fn opened(prompts: &ProviderPrompts, id: &str, prompt: Value) -> Value {
    let payload = json!({"targetId": "c1", "promptId": id,
        "origin": "https://appstoreconnect.apple.com", "prompt": prompt});
    let (name, payload) = prompts.translate("prompt.opened", &payload).expect("described");
    assert_eq!(name, "dialog.opened");
    payload
}

fn respond(prompts: &ProviderPrompts, id: &str, accept: bool) -> Result<Value, DriverError> {
    prompts.respond(
        &json!({"targetId": "c1", "dialogId": format!("{DIALOG_PREFIX}{id}"), "accept": accept}),
    )
}

/// One row per `BrowserPromptKind`: the prompt, the dialog type the agent
/// sees, what accept answers (None: only the person may accept) and what
/// dismiss answers.
fn every_kind() -> Vec<(Value, &'static str, Option<&'static str>, &'static str)> {
    vec![
        (json!({"kind": "alert", "message": "m"}), "alert", Some("accept"), "cancel"),
        (json!({"kind": "confirm", "message": "m"}), "confirm", Some("accept"), "cancel"),
        (
            json!({"kind": "textInput", "message": "m", "defaultText": "d"}),
            "prompt",
            Some("text"),
            "cancel",
        ),
        (
            json!({"kind": "beforeUnload", "isReload": false}),
            "beforeunload",
            Some("accept"),
            "cancel",
        ),
        (
            json!({"kind": "openExternalApp", "app": "Transporter", "scheme": "itms-apps"}),
            "externalApp",
            Some("allowOnce"),
            "cancel",
        ),
        (
            json!({"kind": "noAppForScheme", "scheme": "zoommtg"}),
            "noAppForScheme",
            Some("accept"),
            "accept",
        ),
        (
            json!({"kind": "permission", "permission": "automaticDownloads"}),
            "permission",
            Some("allowOnce"),
            "cancel",
        ),
        (json!({"kind": "permission", "permission": "clipboard"}), "permission", None, "cancel"),
        (
            json!({"kind": "permission", "permission": "notifications"}),
            "permission",
            Some("allowOnce"),
            "cancel",
        ),
        (json!({"kind": "permission", "permission": "camera"}), "permission", None, "cancel"),
        (json!({"kind": "permission", "permission": "microphone"}), "permission", None, "cancel"),
        (
            json!({"kind": "permission", "permission": "cameraAndMicrophone"}),
            "permission",
            None,
            "cancel",
        ),
        (json!({"kind": "permission", "permission": "screenShare"}), "permission", None, "cancel"),
        (json!({"kind": "permission", "permission": "location"}), "permission", None, "cancel"),
        (
            json!({"kind": "credentials", "host": "a.test", "realm": "r"}),
            "credentials",
            None,
            "cancel",
        ),
        (json!({"kind": "savePassword", "update": false}), "savePassword", None, "cancel"),
        (json!({"kind": "verificationOffer"}), "verification", None, "cancel"),
        (json!({"kind": "systemCaptureOff", "capture": "camera"}), "systemCapture", None, "cancel"),
        (
            json!({"kind": "screenShareSources", "helper": "cmux Remote"}),
            "screenShare",
            None,
            "deny",
        ),
        (
            json!({"kind": "helperCaptureOff", "helper": "cmux Remote"}),
            "helperCapture",
            None,
            "cancel",
        ),
        (
            json!({"kind": "helperLocationOff", "helper": "cmux Remote"}),
            "helperLocation",
            None,
            "cancel",
        ),
    ]
}

/// Lawrence, 2026-12-04: "https://appstoreconnect.apple.com wants to open"
/// waited on his screen while the agent that drove the tab saw nothing.
/// Every prompt kind now reaches the agent as a dialog it can list and
/// answer; before, only alert, confirm and prompt did (and only on WebKit).
#[test]
fn every_prompt_kind_reaches_the_agent_and_answers_as_its_policy_says() {
    for (index, (prompt, kind, accept, dismiss)) in every_kind().into_iter().enumerate() {
        let prompts = ProviderPrompts::default();
        let id = format!("p{index}");
        let dialog = opened(&prompts, &id, prompt.clone());
        assert_eq!(dialog["type"], kind, "{prompt}");
        assert_eq!(dialog["targetId"], "c1");
        assert_eq!(dialog["dialogId"], format!("{DIALOG_PREFIX}{id}"));
        assert_eq!(dialog["needsPerson"], accept.is_none(), "{prompt}");
        assert!(!dialog["message"].as_str().unwrap().is_empty(), "{prompt}");
        match accept {
            Some(answer) => {
                let call = respond(&prompts, &id, true).unwrap();
                assert_eq!(call["response"]["kind"], answer, "{prompt}");
                assert_eq!(call["promptId"], id);
                // Kept until the app took the answer (a failed call can try
                // again), then gone.
                assert!(respond(&prompts, &id, true).is_ok());
                prompts.answered(&format!("{DIALOG_PREFIX}{id}"));
                assert_eq!(respond(&prompts, &id, true).unwrap_err().code, ErrorCode::NotFound);
            }
            None => {
                let refused = respond(&prompts, &id, true).unwrap_err();
                assert_eq!(refused.code, ErrorCode::Forbidden, "{prompt}");
                assert!(refused.message.contains("hand the tab back"), "{refused}");
                // A refused accept leaves the prompt open for the dismiss.
            }
        }
        if accept.is_none() {
            let call = respond(&prompts, &id, false).unwrap();
            assert_eq!(call["response"]["kind"], dismiss, "{prompt}");
        } else {
            let prompts = ProviderPrompts::default();
            opened(&prompts, &id, prompt.clone());
            let call = respond(&prompts, &id, false).unwrap();
            assert_eq!(call["response"]["kind"], dismiss, "{prompt}");
        }
    }
}

/// The screenshot's prompt, word for word, and an agent's accept opens the
/// app this time only (never "Always allow on this site").
#[test]
fn the_external_app_prompt_names_the_site_and_the_app_and_opens_once() {
    let prompts = ProviderPrompts::default();
    let dialog = opened(
        &prompts,
        "x",
        json!({"kind": "openExternalApp", "app": "Transporter", "scheme": "itms-apps"}),
    );
    assert_eq!(
        dialog["message"],
        "https://appstoreconnect.apple.com wants to open Transporter (itms-apps: link)"
    );
    assert_eq!(dialog["blocking"], false);
    let call = respond(&prompts, "x", true).unwrap();
    assert_eq!(call, json!({"targetId": "c1", "promptId": "x", "response": {"kind": "allowOnce"}}));
}

/// A text prompt's accept types the agent's text, else the default; a JS
/// dialog blocks the page, any other prompt does not; nothing secret is in
/// what the agent sees (the app sends no username, code or source list).
#[test]
fn text_blocking_and_closed_prompts() {
    let prompts = ProviderPrompts::default();
    let dialog =
        opened(&prompts, "t", json!({"kind": "textInput", "message": "Name?", "defaultText": "d"}));
    assert_eq!(
        (dialog["blocking"].clone(), dialog["defaultValue"].clone()),
        (json!(true), json!("d"))
    );
    let typed = prompts
        .respond(
            &json!({"targetId": "c1", "dialogId": "prompt:t", "accept": true, "promptText": "x"}),
        )
        .unwrap();
    assert_eq!(typed["response"], json!({"kind": "text", "text": "x"}));
    // Closed by the person or the page: the agent hears dialog.closed and
    // its late answer is not_found.
    opened(&prompts, "c", json!({"kind": "confirm", "message": "m"}));
    let (name, payload) =
        prompts.translate("prompt.closed", &json!({"targetId": "c1", "promptId": "c"})).unwrap();
    assert_eq!((name.as_str(), payload["dialogId"].as_str()), ("dialog.closed", Some("prompt:c")));
    assert_eq!(respond(&prompts, "c", false).unwrap_err().code, ErrorCode::NotFound);
    // Another tab's id is not this tab's prompt.
    opened(&prompts, "o", json!({"kind": "confirm", "message": "m"}));
    let other = prompts.respond(&json!({"targetId": "c2", "dialogId": "prompt:o", "accept": true}));
    assert_eq!(other.unwrap_err().code, ErrorCode::NotFound);
    prompts.forget_tab("c1");
    assert_eq!(respond(&prompts, "o", true).unwrap_err().code, ErrorCode::NotFound);
    // A kind this host does not know (a newer app) still reaches the agent,
    // which may only dismiss it: the app never holds a prompt nobody sees.
    let unknown = json!({"targetId": "c1", "promptId": "u", "prompt": {"kind": "later"}});
    let (_, dialog) = prompts.translate("prompt.opened", &unknown).unwrap();
    assert_eq!(
        (dialog["type"].clone(), dialog["needsPerson"].clone()),
        (json!("unknown"), json!(true))
    );
    let refused =
        prompts.respond(&json!({"targetId": "c1", "dialogId": "prompt:u", "accept": true}));
    assert_eq!(refused.unwrap_err().code, ErrorCode::Forbidden);
    let kindless = json!({"targetId": "c1", "promptId": "k", "prompt": {}});
    assert!(prompts.translate("prompt.opened", &kindless).is_none());
}

/// A popup window's prompt (#74452 gap: a sign-in popup's alert waited on the
/// person's screen). The popup is no tab the agent drives: its opener's agent
/// is told, the dialog says it is the popup's, and it never blocks the
/// opener's calls (the opener's script is not stopped).
#[test]
fn a_popup_windows_prompt_reaches_the_opener_agent_and_never_blocks_it() {
    let prompts = ProviderPrompts::default();
    let payload = json!({"targetId": "c1", "promptId": "p", "popup": true,
        "origin": "https://accounts.example.com", "prompt": {"kind": "alert", "message": "Signed in"}});
    let (name, dialog) = prompts.translate("prompt.opened", &payload).expect("described");
    assert_eq!(name, "dialog.opened");
    assert_eq!(dialog["type"], "alert");
    assert_eq!(dialog["popup"], true);
    assert_eq!(dialog["blocking"], false);
    assert_eq!(dialog["message"], "In a popup window: Signed in");
    assert_eq!(dialog["targetId"], "c1");
    let answer = prompts
        .respond(
            &json!({"targetId": "c1", "dialogId": format!("{DIALOG_PREFIX}p"), "accept": true}),
        )
        .expect("an agent may accept a popup's alert");
    assert_eq!(answer["response"]["kind"], "accept");
    // A tab's own prompt says nothing of a popup.
    let own = opened(&prompts, "o", json!({"kind": "alert", "message": "m"}));
    assert!(own.get("popup").is_none());
    assert_eq!(own["blocking"], true);
}
