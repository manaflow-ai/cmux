//! C11: the API origin `bind.json` names is the guest's API base, within a vetted set per
//! environment ([`Env::allows_api_origin`]); everything else is refused.

use serde_json::json;

use super::wire::{Env, parse_bind_file};

const PREVIEW: &str = "https://cmux-api-preview-12.debussy.workers.dev";

fn bind(env: &str, origin: &str) -> String {
    json!({
        "team": "team_t0000000000000000001",
        "machine": "vm_m0000000000000000001",
        "bind_token": "bt_vector_one_time_token_000000000000000000",
        "api_origin": origin,
        "env": env,
    })
    .to_string()
}

#[test]
fn each_environment_allows_its_api_and_platform_origins() {
    for env in [Env::Dev, Env::Stg, Env::Prod] {
        assert!(env.allows_api_origin(env.api_origin()), "{env:?}");
        assert!(env.allows_api_origin(env.platform_origin()), "{env:?}");
    }
}

#[test]
fn only_dev_allows_a_numbered_api_preview() {
    assert!(Env::Dev.allows_api_origin(PREVIEW));
    assert!(Env::Dev.allows_api_origin("https://cmux-api-preview-1.debussy.workers.dev"));
    assert!(!Env::Stg.allows_api_origin(PREVIEW));
    assert!(!Env::Prod.allows_api_origin(PREVIEW));
}

#[test]
fn another_environments_origin_is_refused() {
    let all = [Env::Dev, Env::Stg, Env::Prod];
    for env in all {
        for other in all.into_iter().filter(|o| *o != env) {
            assert!(!env.allows_api_origin(other.api_origin()), "{env:?} took {other:?}'s API");
            assert!(
                !env.allows_api_origin(other.platform_origin()),
                "{env:?} took {other:?}'s platform"
            );
        }
    }
}

#[test]
fn lookalike_and_non_canonical_origins_are_refused() {
    let refused = [
        "",
        "cloud-api.cmux.dev",
        "http://cloud-api.cmux.dev",
        "https://cloud-api.cmux.dev/",
        "https://cloud-api.cmux.dev/v1",
        "https://cloud-api.cmux.dev:8443",
        "https://user@cloud-api.cmux.dev",
        "https://cloud-api.cmux.dev?x=1",
        "https://CLOUD-API.cmux.dev",
        "https://cloud-api.cmux.dev.evil.example",
        "https://evil.example/https://cloud-api.cmux.dev",
        " https://cloud-api.cmux.dev",
        "https://evil.cmux.dev",
    ];
    for origin in refused {
        assert!(!Env::Prod.allows_api_origin(origin), "prod took {origin:?}");
    }
    let bad_previews = [
        "https://cmux-api-preview-0.debussy.workers.dev",
        "https://cmux-api-preview-01.debussy.workers.dev",
        "https://cmux-api-preview-.debussy.workers.dev",
        "https://cmux-api-preview-1234567890.debussy.workers.dev",
        "https://cmux-api-preview-1.evil.debussy.workers.dev",
        "https://cmux-api-preview-1x.debussy.workers.dev",
        "https://cmux-api-preview-1.debussy.workers.dev/",
        "https://cmux-api-preview-1.debussy.workers.dev.evil.example",
        "http://cmux-api-preview-1.debussy.workers.dev",
        "https://cmux-api-preview-1.debussy.workers.dev:443",
    ];
    for origin in bad_previews {
        assert!(!Env::Dev.allows_api_origin(origin), "dev took {origin:?}");
    }
}

#[test]
fn the_bind_file_keeps_the_origin_it_names() {
    let file = parse_bind_file(&bind("dev", PREVIEW)).unwrap();
    assert_eq!(file.api_origin, PREVIEW);
    let platform = Env::Prod.platform_origin();
    assert_eq!(parse_bind_file(&bind("prod", platform)).unwrap().api_origin, platform);
    assert_eq!(
        parse_bind_file(&bind("stg", Env::Stg.api_origin())).unwrap().api_origin,
        Env::Stg.api_origin()
    );
}

#[test]
fn the_bind_file_refuses_an_origin_its_environment_does_not_allow() {
    for (env, origin) in [
        ("prod", Env::Stg.api_origin()),
        ("stg", PREVIEW),
        ("prod", "https://evil.example"),
        ("dev", "http://cmux-api-development.debussy.workers.dev"),
    ] {
        let why = parse_bind_file(&bind(env, origin)).unwrap_err();
        assert!(why.contains("api_origin is not a"), "{env} {origin}: {why}");
    }
}

#[test]
fn check_event_streaming_limit_and_identify_version_truncation_match_exact_boundaries() {
    use crate::cloud::wire;
    use serde_json::json;

    // Exact 4096-byte JSON payload passes; 4097-byte JSON payload fails.
    // `{"s":"<N bytes>"}` has 8 bytes of framing.
    let exact = json!({ "s": "a".repeat(wire::VM_EVENT_DATA_MAX_BYTES - 8) });
    assert_eq!(exact.to_string().len(), wire::VM_EVENT_DATA_MAX_BYTES);
    assert!(wire::check_event("agent.started", &exact).is_ok());

    let over_by_one = json!({ "s": "a".repeat(wire::VM_EVENT_DATA_MAX_BYTES - 7) });
    assert_eq!(over_by_one.to_string().len(), wire::VM_EVENT_DATA_MAX_BYTES + 1);
    assert!(wire::check_event("agent.started", &over_by_one).is_err());

    // Multi-byte UTF-8 version + commit truncates cleanly at 64 chars.
    let id = json!({
        "version": "v".repeat(60),
        "build_commit": "0123456789abcdef",
        "capabilities": ["fs-v1", "unrelated", "loopback-forward-v1"]
    });
    let info = wire::daemon_info_from_identify(&id, true);
    assert_eq!(info.version, format!("{}+012", "v".repeat(60)));
    assert_eq!(
        info.capabilities,
        vec!["fs-v1", "loopback-forward-v1", wire::AGENT_CAPABILITY, wire::ACTIVITY_CAPABILITY]
    );
    let act = wire::activity_from_daemon(&json!({
        "attached_clients": 2,
        "live_agents": 3,
        "last_user_input_at_ms": 0,
        "last_agent_action_at_ms": 42
    }));
    assert_eq!(act.active_sessions, Some(5));
    assert_eq!(act.attached_clients, Some(2));
    assert_eq!(act.last_user_input_at, None);
    assert_eq!(act.last_agent_action_at, Some(42));
}
