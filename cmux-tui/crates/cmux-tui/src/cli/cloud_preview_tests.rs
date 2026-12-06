use super::*;

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn preview_commands_keep_guest_identity_implicit_and_mac_target_explicit() {
    let guest = parse(&words("url --port 3000")).unwrap();
    assert!(guest.target.is_none());
    assert_eq!(guest.ask.port, Some(3000));
    let mac =
        parse(&words("share --port=8080 --user user_abc --target machine:vm_abc")).unwrap();
    assert_eq!(mac.target.as_deref(), Some("machine:vm_abc"));
    assert_eq!(
        action_params(&mac)["args"],
        json!({
            "operation":"share", "port":8080, "audience":"user", "user_id":"user_abc"
        })
    );
    assert!(parse(&words("ls")).is_ok());
    assert!(parse(&words("share --port 65535 --team")).is_ok());
    assert!(parse(&words("share --link --port 1")).is_ok());
    let (global, words) =
        super::super::parse_globals(&words("cloud preview share --port 3000 --team --json"))
            .unwrap();
    assert_eq!(global.output, OutputMode::Json);
    assert!(parse(&words[2..]).is_ok());
}

#[test]
fn preview_boolean_switches_do_not_consume_global_output_flags() {
    for command in [
        "share --port 3000 --link",
        "share --port 3000 --team",
        "url --port 3000 --bootstrap",
        "url --port 3000 --open",
    ] {
        for (flag, output) in [
            ("--json", OutputMode::Json),
            ("--jsonl", OutputMode::JsonLines),
            ("--quiet", OutputMode::Quiet),
        ] {
            let args = words(&format!("cloud preview {command} {flag}"));
            let (global, rest) = super::super::parse_globals(&args).unwrap();
            assert_eq!(global.output, output, "{command} {flag}");
            assert!(parse(&rest[2..]).is_ok(), "{command} {flag}");
        }
    }
}

#[test]
fn preview_rejects_ambiguous_sharing_bad_ports_and_unknown_flags() {
    for invalid in [
        "url",
        "url --port 0",
        "url --port 65536",
        "url --port -1",
        "url --port 80 --link",
        "ls --port 80",
        "ls --bootstrap",
        "share --port 80 --link --bootstrap",
        "url --port 80 --bootstrap=true",
        "url --port 80 --bootstrap --open",
        "share --port 80",
        "share --port 80 --link --team",
        "share --port 80 --user x --link",
        "share --port 80 --link=true",
        "share --port 80 --user ../x",
        "url --port 80 --port 81",
        "url --port 80 --target vm_abc",
        "url --port 80 --target machine:../x",
        "url --port 80 --cloud-api https://other.test",
    ] {
        assert!(parse(&words(invalid)).is_err(), "{invalid}");
    }
}

#[test]
fn preview_url_output_is_a_single_line_and_json_retains_metadata() {
    let value = json!({"url":"https://example.preview.cmux.dev/", "expires_at":"later"});
    assert_eq!(
        output_text(&PreviewOperation::Url, &value, OutputMode::Human).unwrap(),
        "https://example.preview.cmux.dev/\n"
    );
    let structured: Value = serde_json::from_str(
        &output_text(&PreviewOperation::Share, &value, OutputMode::Json).unwrap(),
    )
    .unwrap();
    assert_eq!(structured, value);
    assert_eq!(output_text(&PreviewOperation::Url, &value, OutputMode::Quiet).unwrap(), "");
    for invalid in [
        json!({}),
        json!({"url":"http://example.test"}),
        json!({"url":"https://user:pass@example.test"}),
        json!({"url":"https://example.test/\nsecond-line"}),
    ] {
        assert!(output_text(&PreviewOperation::Url, &invalid, OutputMode::Human).is_err());
    }
}

#[test]
fn preview_mac_url_selects_only_the_fresh_port_on_the_target_machine() {
    let command = parse(&words("url --port 3000 --target machine:vm_selected")).unwrap();
    let fresh = json!({"port":3000,"url":"https://fresh.preview.cmux.dev", "origin":"https://fresh.preview.cmux.dev"});
    let inventory = json!({"machine":"vm_selected", "previews":[
        {"port":8080,"url":"https://other.preview.cmux.dev/"}, fresh.clone()
    ]});
    assert_eq!(preview_result(&command, inventory).unwrap(), fresh);
    let wrong = json!({"machine":"vm_other", "previews":[fresh]});
    assert!(
        preview_result(&command, wrong)
            .unwrap_err()
            .contains(messages().cloud_preview_wrong_machine)
    );
    let stopped = json!({"machine":"vm_selected", "previews":[]});
    assert!(
        preview_result(&command, stopped)
            .unwrap_err()
            .contains(messages().cloud_preview_start_server)
    );
    let malformed = json!({"machine":"vm_selected", "previews":null});
    assert!(
        preview_result(&command, malformed)
            .unwrap_err()
            .contains(messages().cloud_preview_bad_inventory)
    );
}
#[test]
fn preview_defaults_never_print_owner_tokens_in_human_or_json_output() {
    let fresh = json!({"port":3000, "origin":"https://fresh.preview.cmux.dev",
        "url":"https://fresh.preview.cmux.dev/__cmux_preview_auth?token=OWNER_SECRET"});
    let inventory = json!({"machine":"vm_selected", "previews":[fresh]});
    for args in
        ["url --port 3000 --target machine:vm_selected", "ls --target machine:vm_selected"]
    {
        let command = parse(&words(args)).unwrap();
        let plain = preview_result(&command, inventory.clone()).unwrap();
        for mode in [OutputMode::Human, OutputMode::Json, OutputMode::JsonLines] {
            let text = output_text(&command.ask.operation, &plain, mode).unwrap();
            assert!(!text.contains("OWNER_SECRET"));
            assert!(!text.contains("token="));
            assert!(text.contains("https://fresh.preview.cmux.dev"));
        }
    }
    for flag in ["--bootstrap", "--open"] {
        let command =
            parse(&words(&format!("url --port 3000 --target machine:vm_selected {flag}")))
                .unwrap();
        assert!(command.ask.bootstrap);
        let value = preview_result(&command, inventory.clone()).unwrap();
        for mode in [OutputMode::Human, OutputMode::Json] {
            assert!(
                output_text(&command.ask.operation, &value, mode)
                    .unwrap()
                    .contains("token=OWNER_SECRET")
            );
        }
    }
}
