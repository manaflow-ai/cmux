//! `classic.vm` against the fake: classic cmux.com's `/api/vm` routes as cmux NEXT sends them for the
//! person's classic VMs (list, resume, attach, this Mac's tunnel), the Stack session's headers, the
//! rows and the attach answer it reads, and what is refused before any request.

use super::*;
use crate::classic as classic_api;

fn classic_call(api: &str, auth: Auth, args: Value) -> Result<Value, Failure> {
    go(&request(api, auth, "classic.vm", args))
}

#[test]
fn the_list_reads_api_vm_with_the_stack_session_and_answers_rows_with_stages() {
    let (origin, seen) = fake(|_| {
        ok(r#"{"vms":[
            {"id":"vm_a","provider":"x","image":"i","status":"running","displayName":"paint"},
            {"id":"vm_b","provider":"x","image":"i","status":"paused","slug":"old-box"},
            {"id":"vm_c","provider":"x","image":"i","status":"destroyed"},
            {"id":"vm_d","provider":"x","image":"i","status":"provisioning"},
            {"id":"","status":"running"},
            {"id":"vm_e","status":"failed"}
        ],"limits":{"planId":"free"}}"#)
    });
    let answer = classic_call(&origin, Auth::Stack, json!({ "verb": "list" })).unwrap();
    assert_eq!(
        answer,
        json!({ "machines": [
            { "id": "vm_a", "name": "paint", "status": "running", "stage": "ready" },
            { "id": "vm_b", "name": "old-box", "status": "paused", "stage": "paused" },
            { "id": "vm_d", "name": "vm_d", "status": "provisioning", "stage": "creating" },
            { "id": "vm_e", "name": "vm_e", "status": "failed", "stage": "failed" },
        ]})
    );
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].target(), "GET /api/vm");
    assert_eq!(seen[0].header("authorization").as_deref(), Some("Bearer access"));
    assert_eq!(seen[0].header("x-stack-refresh-token").as_deref(), Some("refresh"));
    assert_eq!(seen[0].header("x-cmux-team-id").as_deref(), Some("team-1"));
    // Never the Worker's team header: classic reads X-Cmux-Team-Id.
    assert_eq!(seen[0].header("x-cmux-team"), None);
}

#[test]
fn resume_posts_the_vms_resume_route() {
    let (origin, seen) = fake(|_| ok("{}"));
    assert_eq!(
        classic_call(&origin, Auth::Stack, json!({ "verb": "resume", "id": VM })).unwrap(),
        json!({})
    );
    assert_eq!(seen.lock().unwrap()[0].target(), format!("POST /api/vm/{VM}/resume"));
}

#[test]
fn attach_asks_for_a_cmux_remote_route_and_answers_it_without_the_token() {
    let (origin, seen) = fake(|_| {
        ok(
            r#"{"transport":"cmux-remote","route":"cmux-remote://10.0.0.2:7777","token":"secret-route-token",
            "session":"cmux","trustedCarrier":true,"expiresAtUnix":0,
            "networkAddresses":{"ipv4":"10.0.0.2"},
            "daemonBuild":{"commit":"abc","remoteProtocol":null,"version":null}}"#,
        )
    });
    let answer = classic_call(
        &origin,
        Auth::Stack,
        json!({ "verb": "attach", "id": VM, "device_fingerprint": "fp-1" }),
    )
    .unwrap();
    assert_eq!(
        answer,
        json!({ "route": "cmux-remote://10.0.0.2:7777", "session": "cmux", "trustedCarrier": true,
            "networkAddresses": { "ipv4": "10.0.0.2" },
            "daemonBuild": { "commit": "abc", "remoteProtocol": null, "version": null } })
    );
    assert!(!answer.to_string().contains("secret-route-token"));
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].target(), format!("POST /api/vm/{VM}/attach-endpoint"));
    assert_eq!(
        seen[0].json(),
        json!({ "transport": "cmux-remote", "deviceFingerprint": "fp-1",
            "clientCapabilities": ["wireguard-hub"] })
    );
}

#[test]
fn an_attach_this_build_cannot_dial_is_the_older_cmux_refusal() {
    let route = |extra: &str| {
        format!(r#"{{"transport":"cmux-remote","route":"r","token":"","session":"s"{extra}}}"#)
    };
    for body in [
        // Older than the trusted listener: it wants a device enrollment.
        route(""),
        route(r#","trustedCarrier":false"#),
        // A daemon speaking a remote protocol outside this build's range.
        route(r#","trustedCarrier":true,"daemonBuild":{"remoteProtocol":1}"#),
        route(r#","trustedCarrier":true,"daemonBuild":{"remoteProtocol":250}"#),
    ] {
        let answer: Value = serde_json::from_str(&body).unwrap();
        match classic_api::attachable(&answer) {
            Err(Failure::Http {
                status: 409, code: Some(code), message: Some(message), ..
            }) => {
                assert_eq!(code, classic_api::DAEMON_INCOMPATIBLE);
                assert!(message.contains("older cmux"), "{message}");
            }
            other => panic!("{body}: {other:?}"),
        }
    }
    let current = json!({ "transport": "cmux-remote", "route": "r", "trustedCarrier": true,
        "daemonBuild": { "remoteProtocol": cmux_remote_protocol::REMOTE_PROTOCOL_VERSION } });
    assert!(classic_api::attachable(&current).is_ok());
    assert!(matches!(
        classic_api::attachable(
            &json!({ "transport": "ssh", "route": "r", "trustedCarrier": true })
        ),
        Err(Failure::Decoding(_))
    ));
}

#[test]
fn enroll_sends_the_public_key_and_device_and_answers_the_config() {
    let (origin, seen) = fake(|_| {
        ok(
            r#"{"clientConfig":"[Interface]\nPrivateKey = \nAddress = 10.1.0.2/32\n","tunnelId":"t1",
            "deviceFingerprint":"fp-1","clientPublicKey":"pub","serverPublicKey":"srv"}"#,
        )
    });
    let answer = classic_call(
        &origin,
        Auth::Stack,
        json!({ "verb": "enroll", "client_public_key": "pub", "device_id": "mac-1",
            "device_fingerprint": "fp-1", "tunnel_purpose": "terminal", "device_name": "Mac" }),
    )
    .unwrap();
    assert_eq!(answer["tunnelId"], "t1");
    assert!(answer["clientConfig"].as_str().unwrap().starts_with("[Interface]"));
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].target(), "POST /api/vm/tunnel");
    assert_eq!(
        seen[0].json(),
        json!({ "clientPublicKey": "pub", "deviceId": "mac-1", "deviceFingerprint": "fp-1",
            "tunnelPurpose": "terminal", "deviceName": "Mac" })
    );
}

#[test]
fn a_classic_refusal_reads_in_classics_own_words() {
    let (origin, _) =
        fake(|_| Some((404, r#"{"error":"vm not found","code":"vm_not_found"}"#.into())));
    match classic_call(&origin, Auth::Stack, json!({ "verb": "resume", "id": VM })) {
        Err(Failure::Http { status: 404, .. }) => {}
        other => panic!("{other:?}"),
    }
}

#[test]
fn another_auth_a_bad_id_or_an_unknown_verb_is_refused_before_any_request() {
    let (origin, seen) = fake(|_| ok("{}"));
    for auth in [Auth::Owner, Auth::Worker] {
        assert!(matches!(
            classic_call(&origin, auth, json!({ "verb": "list" })),
            Err(Failure::Transport(_))
        ));
    }
    for id in ["", "vm/../../x", "vm x", "a?b"] {
        assert!(matches!(
            classic_call(&origin, Auth::Stack, json!({ "verb": "resume", "id": id })),
            Err(Failure::Transport(_))
        ));
    }
    assert!(matches!(
        classic_call(&origin, Auth::Stack, json!({ "verb": "destroy", "id": VM })),
        Err(Failure::Transport(_))
    ));
    assert!(matches!(
        classic_call(&origin, Auth::Stack, json!({ "verb": "enroll", "client_public_key": "k" })),
        Err(Failure::Transport(_))
    ));
    assert!(seen.lock().unwrap().is_empty());
}

#[test]
fn the_list_passes_on_the_sizes_the_plan_may_create() {
    let (origin, _) = fake(|_| ok(r#"{"vms":[],"limits":{"memoryOptionsMb":[4096,8192]}}"#));
    let answer = classic_call(&origin, Auth::Stack, json!({ "verb": "list" })).unwrap();
    assert_eq!(answer, json!({ "machines": [], "memoryOptionsMb": [4096, 8192] }));
}

#[test]
fn create_posts_the_name_and_size_once_under_its_key() {
    let (origin, seen) = fake(|_| ok(r#"{"id":"vm_n","displayName":"paint","provider":"x"}"#));
    let args =
        json!({ "verb": "create", "name": " paint ", "memory_mb": 8192, "idempotency_key": "k-1" });
    let answer = classic_call(&origin, Auth::Stack, args).unwrap();
    assert_eq!(
        answer,
        json!({ "id": "vm_n", "name": "paint", "status": "running", "stage": "ready" })
    );
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    assert_eq!(seen[0].target(), "POST /api/vm");
    assert_eq!(seen[0].header("idempotency-key").as_deref(), Some("k-1"));
    assert_eq!(seen[0].json(), json!({ "displayName": "paint", "memoryMb": 8192 }));
}

#[test]
fn a_create_without_a_key_is_refused_before_any_request() {
    let (origin, seen) = fake(|_| ok("{}"));
    assert!(classic_call(&origin, Auth::Stack, json!({ "verb": "create" })).is_err());
    assert!(seen.lock().unwrap().is_empty());
}

#[test]
fn pause_rename_and_delete_go_to_the_vms_own_routes() {
    let (origin, seen) = fake(|_| ok("{}"));
    for args in [
        json!({ "verb": "pause", "id": VM }),
        json!({ "verb": "rename", "id": VM, "name": "studio" }),
        json!({ "verb": "delete", "id": VM }),
    ] {
        assert_eq!(classic_call(&origin, Auth::Stack, args).unwrap(), json!({}));
    }
    let seen = seen.lock().unwrap();
    let targets: Vec<String> = seen.iter().map(|r| r.target()).collect();
    assert_eq!(
        targets,
        [
            format!("POST /api/vm/{VM}/pause"),
            format!("PATCH /api/vm/{VM}"),
            format!("DELETE /api/vm/{VM}"),
        ]
    );
    assert_eq!(seen[1].json(), json!({ "displayName": "studio" }));
}
