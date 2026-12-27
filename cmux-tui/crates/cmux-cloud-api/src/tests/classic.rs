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
            { "id": "vm_a", "name": "paint", "status": "running", "stage": "ready", "image": "i" },
            { "id": "vm_b", "name": "old-box", "status": "paused", "stage": "paused", "image": "i" },
            { "id": "vm_d", "name": "vm_d", "status": "provisioning", "stage": "creating", "image": "i" },
            { "id": "vm_e", "name": "vm_e", "status": "failed", "stage": "failed" },
        ], "limits": { "planId": "free" }})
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
fn the_list_passes_on_the_image_and_who_made_the_machine() {
    let (origin, _seen) = fake(|_| {
        ok(r#"{"vms":[{"id":"vm_a","status":"running","image":"noble",
            "createdBy":{"userId":"u","displayName":"Ada"}}]}"#)
    });
    let answer = classic_call(&origin, Auth::Stack, json!({ "verb": "list" })).unwrap();
    assert_eq!(answer["machines"][0]["image"], json!("noble"));
    assert_eq!(answer["machines"][0]["createdBy"]["displayName"], json!("Ada"));
}

#[test]
fn usage_answers_each_listed_vms_tokens_and_cost() {
    let (origin, seen) = fake(|_| {
        ok(
            r#"{"teamId":"team-1","periodDays":30,"kind":"ready","asOf":"2026-12-26T00:00:00Z","machines":[
            {"vmId":"row-1","providerVmId":"vm_a","displayName":"paint","totals":{"inputTokens":1,
             "cachedInputTokens":0,"outputTokens":2,"totalTokens":41000,"apiEquivalentUsd":1.23}},
            {"vmId":"row-2","providerVmId":null,"displayName":null,"totals":{"totalTokens":5,"apiEquivalentUsd":0}}
        ]}"#,
        )
    });
    let answer = classic_call(&origin, Auth::Stack, json!({ "verb": "usage" })).unwrap();
    assert_eq!(
        answer,
        json!({ "periodDays": 30, "machines": [
            { "id": "vm_a", "totalTokens": 41000, "apiEquivalentUsd": 1.23 },
        ]})
    );
    assert_eq!(seen.lock().unwrap()[0].target(), "GET /api/coderouter/vm-usage/team");
}

#[test]
fn usage_without_a_reading_names_no_machine() {
    let answer = json!({ "kind": "unavailable", "periodDays": 30, "machines": [
        { "providerVmId": "vm_a", "totals": { "totalTokens": 0, "apiEquivalentUsd": 0 } } ] });
    assert_eq!(classic_api::usage(&answer), json!({ "periodDays": 30, "machines": [] }));
}

#[test]
fn an_invite_and_its_link_go_to_the_named_team() {
    let (origin, seen) = fake(|request| {
        ok(if request.target().ends_with("/links") {
            r#"{"link":{"id":"l"},"url":"https://cmux.com/join/t"}"#
        } else {
            r#"{"invitations":[],"failed":[{"email":"b@x.io","error":"already_member"}]}"#
        })
    });
    let args = json!({ "verb": "invite", "team_id": "team-1", "role": "admin", "emails": ["a@x.io", "b@x.io"] });
    assert_eq!(classic_call(&origin, Auth::Stack, args).unwrap(), json!({ "failed": ["b@x.io"] }));
    let link = json!({ "verb": "invite_link", "team_id": "team-1" });
    assert_eq!(
        classic_call(&origin, Auth::Stack, link).unwrap(),
        json!({ "url": "https://cmux.com/join/t" })
    );
    let bad = json!({ "verb": "invite_link", "team_id": "../me" });
    assert!(classic_call(&origin, Auth::Stack, bad).is_err());
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 2);
    assert_eq!(seen[0].target(), "POST /api/teams/team-1/invitations");
    assert_eq!(seen[0].json(), json!({ "emails": ["a@x.io", "b@x.io"], "role": "admin" }));
    assert_eq!(seen[1].target(), "POST /api/teams/team-1/links");
    assert_eq!(seen[1].json(), json!({ "expiresInDays": 7, "maxUses": null }));
}

#[test]
fn an_empty_name_clears_the_machines_label() {
    let (origin, seen) = fake(|_| ok("{}"));
    let args = json!({ "verb": "rename", "id": VM, "name": " " });
    classic_call(&origin, Auth::Stack, args).unwrap();
    assert_eq!(seen.lock().unwrap()[0].json(), json!({ "displayName": null }));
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
    assert_eq!(
        answer,
        json!({ "machines": [], "memoryOptionsMb": [4096, 8192],
            "limits": { "memoryOptionsMb": [4096, 8192] } })
    );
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

#[test]
fn a_listed_vm_carries_what_its_menu_needs_and_leaves_out_nulls() {
    let vm = json!({ "id": "vm_a", "status": "running", "displayName": "a", "kind": "desktop",
        "address": { "ipv4": "10.0.0.2", "ipv6": null }, "agentUpdates": "latest",
        "capabilities": { "fork": true }, "resources": { "vcpus": 4, "memoryMb": 8192 },
        "resourceReservation": null, "image": "noble", "networkId": "private" });
    assert_eq!(
        classic_api::row(&vm).unwrap(),
        json!({ "id": "vm_a", "name": "a", "status": "running", "stage": "ready",
            "kind": "desktop", "image": "noble", "address": { "ipv4": "10.0.0.2", "ipv6": null },
            "agentUpdates": "latest", "capabilities": { "fork": true },
            "resources": { "vcpus": 4, "memoryMb": 8192 } })
    );
}

#[test]
fn a_create_sends_the_network_policy_and_the_agents_setting() {
    let (origin, seen) = fake(|_| ok(r#"{"id":"vm_n"}"#));
    let args = json!({ "verb": "create", "idempotency_key": "k", "agent_updates": "latest",
        "network_policy": { "mode": "none" } });
    classic_call(&origin, Auth::Stack, args).unwrap();
    assert_eq!(
        seen.lock().unwrap()[0].json(),
        json!({ "networkPolicy": { "mode": "none" }, "agentUpdates": "latest" })
    );
}

#[test]
fn a_fork_and_a_checkpoint_are_keyed_and_a_fork_answers_its_row() {
    let (origin, seen) = fake(|_| ok(r#"{"id":"vm_f","status":"running","snapshotId":"s1"}"#));
    let fork = json!({ "verb": "fork", "id": VM, "name": "copy", "idempotency_key": "k" });
    assert_eq!(
        classic_call(&origin, Auth::Stack, fork).unwrap(),
        json!({ "id": "vm_f", "name": "copy", "status": "running", "stage": "ready" })
    );
    let checkpoint = json!({ "verb": "snapshot", "id": VM, "idempotency_key": "k2" });
    assert_eq!(
        classic_call(&origin, Auth::Stack, checkpoint).unwrap(),
        json!({ "snapshotId": "s1" })
    );
    for verb in ["fork", "snapshot"] {
        let unkeyed = json!({ "verb": verb, "id": VM });
        assert!(classic_call(&origin, Auth::Stack, unkeyed).is_err());
    }
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 2);
    assert_eq!(seen[0].target(), format!("POST /api/vm/{VM}/fork"));
    assert_eq!(seen[0].header("idempotency-key").as_deref(), Some("k"));
    assert_eq!(seen[0].json(), json!({ "name": "copy" }));
    assert_eq!(seen[1].target(), format!("POST /api/vm/{VM}/snapshot"));
}

#[test]
fn the_machine_menus_calls_go_to_their_own_routes() {
    let (origin, seen) = fake(|_| ok("{}"));
    let policy = json!({ "mode": "allowlist", "domains": ["a.dev"] });
    for args in [
        json!({ "verb": "restart", "id": VM }),
        json!({ "verb": "stats", "id": VM }),
        json!({ "verb": "resize", "id": VM, "cpu": 8, "storage_mb": 65536 }),
        json!({ "verb": "network", "id": VM }),
        json!({ "verb": "network", "id": VM, "policy": policy }),
        json!({ "verb": "network_presets" }),
        json!({ "verb": "agent_updates", "id": VM, "setting": "latest" }),
    ] {
        classic_call(&origin, Auth::Stack, args).unwrap();
    }
    let seen = seen.lock().unwrap();
    let targets: Vec<String> = seen.iter().map(|r| r.target()).collect();
    assert_eq!(
        targets,
        [
            format!("POST /api/vm/{VM}/restart"),
            format!("GET /api/vm/{VM}/stats"),
            format!("POST /api/vm/{VM}/resize"),
            format!("GET /api/vm/{VM}/network"),
            format!("PUT /api/vm/{VM}/network"),
            "GET /api/vm/network-presets".to_string(),
            format!("PUT /api/vm/{VM}/agent-updates"),
        ]
    );
    assert_eq!(seen[2].json(), json!({ "cpu": 8, "storageMb": 65536 }));
    assert_eq!(seen[4].json(), policy);
    assert_eq!(seen[6].json(), json!({ "agentUpdates": "latest" }));
}

#[test]
fn an_opened_port_answers_its_url_without_the_token() {
    let (origin, seen) = fake(|_| {
        ok(r#"{"url":"http://10.0.0.2:3000/","openUrl":"http://10.0.0.2:3000/","token":"secret"}"#)
    });
    let args = json!({ "verb": "open_port", "id": VM, "port": 3000 });
    let answer = classic_call(&origin, Auth::Stack, args).unwrap();
    assert_eq!(
        answer,
        json!({ "url": "http://10.0.0.2:3000/", "openUrl": "http://10.0.0.2:3000/" })
    );
    for args in [
        json!({ "verb": "open_port", "id": VM, "port": 0 }),
        json!({ "verb": "open_port", "id": VM, "port": 65536 }),
        json!({ "verb": "resize", "id": VM }),
    ] {
        assert!(classic_call(&origin, Auth::Stack, args).is_err());
    }
    assert_eq!(seen.lock().unwrap().len(), 1);
}

const PRESS: &str = "7d9f0c5e-7a55-4b0e-9d2f-1c2b3a4d5e6f";

/// New Display runs classic's own helper on the VM, named by the press that asked, and answers numbers only.
#[test]
fn a_new_display_runs_classics_helper_and_answers_its_number() {
    let (origin, seen) = fake(|_| {
        ok(
            r#"{"exitCode":0,"stderr":"","stdout":"{\"version\":1,\"canCreate\":true,\"created\":\"display:2\",\"displays\":[{\"id\":\"display:1\",\"number\":1,\"port\":6901,\"state\":\"running\"},{\"id\":\"display:2\",\"number\":2,\"port\":6902,\"state\":\"running\"}]}\n"}"#,
        )
    });
    let args = json!({ "verb": "new_display", "id": VM, "request_id": PRESS });
    let answer = classic_call(&origin, Auth::Stack, args).unwrap();
    assert_eq!(answer, json!({ "created": 2, "displays": [1, 2] }));
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].target(), format!("POST /api/vm/{VM}/exec"));
    let command = seen[0].json()["command"].as_str().unwrap().to_owned();
    assert!(command.contains(&format!("create --request-id {PRESS}")), "{command}");
    assert!(!command.contains('@'), "every placeholder is filled");
    // The whole script is one single-quoted word, and classic refuses a command over 64 KiB.
    assert_eq!(command.matches('\'').count(), 2);
    assert!(command.len() < 64 * 1024, "{}", command.len());
}

#[test]
fn a_display_that_did_not_start_is_a_refusal_and_only_a_uuid_names_a_press() {
    for stdout in [r#"{\"error\":\"display_start_failed\",\"created\":\"display:2\"}"#, "", "{}"] {
        let (origin, _) =
            fake(move |_| ok(&format!(r#"{{"exitCode":0,"stderr":"","stdout":"{stdout}"}}"#)));
        let args = json!({ "verb": "new_display", "id": VM, "request_id": PRESS });
        assert!(classic_call(&origin, Auth::Stack, args).is_err(), "{stdout}");
    }
    let (origin, seen) = fake(|_| ok("{}"));
    let args = json!({ "verb": "new_display", "id": VM, "request_id": "1'; rm -rf ~; '" });
    assert!(classic_call(&origin, Auth::Stack, args).is_err());
    assert!(seen.lock().unwrap().is_empty());
}

/// The list is the helper's own: its spare desktop is running but is nobody's display yet.
#[test]
fn a_machines_displays_are_the_ones_its_helper_lists() {
    let (origin, seen) = fake(|_| {
        ok(
            r#"{"exitCode":0,"stderr":"","stdout":"{\"version\":1,\"canCreate\":true,\"displays\":[{\"id\":\"display:1\"},{\"id\":\"display:2\"}]}\n"}"#,
        )
    });
    let args = json!({ "verb": "displays", "id": VM });
    let answer = classic_call(&origin, Auth::Stack, args.clone()).unwrap();
    assert_eq!(answer, json!({ "displays": [1, 2] }));
    let command = seen.lock().unwrap()[0].json()["command"].as_str().unwrap().to_owned();
    assert!(command.trim_end_matches('\'').trim_end().ends_with("\"$path\" list"), "{command}");
    // An image without a desktop has no helper to answer.
    let (origin, _) = fake(|_| ok(r#"{"exitCode":1,"stderr":"","stdout":""}"#));
    assert!(classic_call(&origin, Auth::Stack, args).is_err());
}

#[test]
fn open_browser_only_runs_the_fixed_chrome_command_as_the_desktop_user() {
    let (origin, seen) = fake(|_| ok(r#"{"exitCode":0}"#));
    let args = json!({
        "verb": "open_browser", "id": VM, "url": "injected", "command": "injected",
        "display": "injected", "args": ["injected"]
    });
    assert_eq!(classic_call(&origin, Auth::Stack, args).unwrap(), json!({}));
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].target(), format!("POST /api/vm/{VM}/exec"));
    let body = seen[0].json();
    let command = body["command"].as_str().unwrap();
    assert!(!command.contains("injected"));
    assert_eq!(command.matches('\'').count(), 2);
    assert!(command.contains("runuser -u cmux --"));
    assert!(command.contains(r#"os.environ["DISPLAY"] = ":1""#));
    assert!(command.contains("/usr/bin/google-chrome"));
    assert!(command.contains("--new-window"));
    assert!(!command.contains("--no-sandbox"));
}

#[test]
fn open_browser_requires_a_successful_exec() {
    for reply in [r#"{"exitCode":10}"#, r#"{"exitCode":11}"#, r#"{"exitCode":12}"#, "{}"] {
        let (origin, _) = fake(move |_| ok(reply));
        let args = json!({ "verb": "open_browser", "id": VM });
        assert!(classic_call(&origin, Auth::Stack, args).is_err());
    }
}
