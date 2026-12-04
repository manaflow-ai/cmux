use super::*;

#[test]
fn a_keyed_start_that_asks_no_restart_sends_the_word_and_answers_the_holds_its_exec_gave() {
    // cmux#73990: the key line, then the person_holds nonce line, as the body; `never` as the one added header.
    let (origin, seen) = fake(|_| {
        ok(
            r#"{"ok":true,"value":{"personInstance":"run-3","holds":{"instance":"run-3","proof":"pp"}}}"#,
        )
    });
    let bytes = b"person-key-line\nnonce-line\n".to_vec();
    let asked = request(
        &origin,
        Auth::Owner,
        "owner.acpmux_keyed_start",
        json!({ "machine": VM, "key_length": bytes.len(), "restart": "never" }),
    );
    let answer = go_with(&asked, bytes.clone()).unwrap();
    assert_eq!(
        answer,
        json!({ "personInstance": "run-3", "holds": { "instance": "run-3", "proof": "pp" } })
    );
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].body, bytes);
    assert_eq!(seen[0].header(crate::owner::RESTART_HEADER).as_deref(), Some("never"));
    // Anything but `never` sends nothing.
    let (origin, seen) = fake(|_| ok("{}"));
    let other = request(
        &origin,
        Auth::Owner,
        "owner.acpmux_keyed_start",
        json!({ "machine": VM, "key_length": 3, "restart": "always" }),
    );
    assert!(matches!(go_with(&other, b"abc".to_vec()), Err(Failure::Transport(_))));
    assert!(seen.lock().unwrap().is_empty());
}

#[test]
fn a_keyed_start_refused_for_a_restart_keeps_its_code_but_no_service_text() {
    let (origin, _seen) = fake(|_| {
        Some((
            409,
            r#"{"ok":false,"error":{"code":"cloud.acpmux.needs_restart","message":"echo person-key"}}"#
                .into(),
        ))
    });
    let asked = request(
        &origin,
        Auth::Owner,
        "owner.acpmux_keyed_start",
        json!({ "machine": VM, "key_length": 3, "restart": "never" }),
    );
    assert_eq!(
        go_with(&asked, b"abc".to_vec()),
        Err(Failure::http(409, Some("cloud.acpmux.needs_restart".into()), None))
    );
    // Without the ask no header is added.
    let (plain_origin, plain_seen) = fake(|_| ok(r#"{"ok":true,"value":{"personInstance":"r"}}"#));
    let plain = request(
        &plain_origin,
        Auth::Owner,
        "owner.acpmux_keyed_start",
        json!({ "machine": VM, "key_length": 3 }),
    );
    assert_eq!(go_with(&plain, b"abc".to_vec()).unwrap(), json!({ "personInstance": "r" }));
    assert_eq!(plain_seen.lock().unwrap()[0].header(crate::owner::RESTART_HEADER), None);
}

#[test]
fn a_keyed_start_with_a_short_key_or_another_machine_id_sends_nothing() {
    let (origin, seen) = fake(|_| ok("{}"));
    let short = request(
        &origin,
        Auth::Owner,
        "owner.acpmux_keyed_start",
        json!({ "machine": VM, "key_length": 10 }),
    );
    assert!(matches!(go_with(&short, b"abc".to_vec()), Err(Failure::Transport(_))));
    for machine in ["vm_short", "../x", "vm_ABCDEFGHIJ0123456789"] {
        let other = request(
            &origin,
            Auth::Owner,
            "owner.acpmux_keyed_start",
            json!({ "machine": machine, "key_length": 3 }),
        );
        assert_eq!(
            go_with(&other, b"abc".to_vec()),
            Err(Failure::Transport("not a Cloud machine id".into()))
        );
    }
    assert!(seen.lock().unwrap().is_empty());
}
