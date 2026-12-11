//! One test per entry point: each builds what that entry point hands the app's create (the file and line
//! are in the entry's row), and all of them send the same request on the same route. Only an explicit
//! choice (a size, an environment, the person's "ask me first") changes it.

use super::*;
use crate::create_flow::{BOOT_OP, CREATE_OP, CreateInput, create_params};
use serde_json::{Value, json};

/// What an entry point hands the create: who started it, and the machine it asks for.
struct Asked {
    starter: Starter,
    create: CreateInput,
}

/// The create as it goes out: the op, its args and the route of a fresh key in a known team.
fn sent(asked: &Asked) -> (&'static str, Value, Route) {
    let send = Send {
        as_person: goes_as_person(&asked.starter),
        environment: asked.create.environment.is_some(),
        team: "team_a".into(),
        ..Send::default()
    };
    let params = create_params(&asked.create);
    (params.op, params.args, route(&send))
}

/// A caller that can take the direct route, in a run no person started and no policy asks about: a
/// plain socket run.
fn socket() -> Starter {
    Starter { direct_allowed: true, ..Starter::default() }
}

/// The app's own gesture: `started_by_person` from the action's `user` origin.
fn gesture() -> Starter {
    Starter { started_by_person: true, ..socket() }
}

/// A run over the socket (the CLI, MCP, an agent's chat) under the default settings: the person lets
/// such starts run without asking (`cloud.agentsStartWithoutAsking`), so `starts_as_person` is true.
fn delegated() -> Starter {
    Starter { started_by_person: crate::moves::wait::starts_as_person(false, true), ..socket() }
}

/// The request every entry point sends with no explicit choice: the default machine (2 vCPU, 4 GB,
/// 20 GB: the size a warm spare has, so the server's placement claims one), placed by the server,
/// direct.
fn the_one_request() -> (&'static str, Value, Route) {
    (CREATE_OP, json!({"size": {"cpu": 2, "memory_mb": 4096, "disk_mb": 20480}}), Route::Direct)
}

/// The entry point's machine: unnamed here, so the requests compare (each entry point names its own).
fn machine() -> CreateInput {
    CreateInput::default()
}

// The composer's Send with Cloud picked, and New Cloud Chat, whose tab's composer sends the same way:
// `CloudStartChat.machine(for:)`, CloudStartChat+Machine.swift.
#[test]
fn the_composers_send_and_new_cloud_chat() {
    assert_eq!(sent(&Asked { starter: gesture(), create: machine() }), the_one_request());
}

// The composer's Cloud options with nothing picked (Default size, the active team, a fresh machine):
// the same start, `AgentPaneCloudStartOptions`.
#[test]
fn cloud_options_left_at_their_defaults() {
    assert_eq!(sent(&Asked { starter: gesture(), create: machine() }), the_one_request());
}

// `cmux chat --on vm:new` (and `--on cloud`, `--on vm` with no machine, Auto's Cloud pick): chat_start.rs
// runs cloud_start_chat.rs, whose step 3 is `cloud start-session --name NEW`.
#[test]
fn cmux_chat_on_a_new_vm() {
    assert_eq!(sent(&Asked { starter: delegated(), create: machine() }), the_one_request());
}

// `cmux cloud start-chat`: the same run under its old name (cloud_start_chat.rs `run_if_requested`).
#[test]
fn cmux_cloud_start_chat() {
    assert_eq!(sent(&Asked { starter: delegated(), create: machine() }), the_one_request());
}

// `cmux cloud start-session --name NEW`: `CloudStartSession.machine`, CloudStartSession.swift.
#[test]
fn cmux_cloud_start_session() {
    assert_eq!(sent(&Asked { starter: delegated(), create: machine() }), the_one_request());
}

// `cmux cloud new-machine` and New Cloud Machine: `CloudHandlers.creationFlow`,
// CloudHandlers+Account.swift. A socket run is not the person's gesture, and no policy asks.
#[test]
fn cmux_cloud_new_machine() {
    assert_eq!(sent(&Asked { starter: socket(), create: machine() }), the_one_request());
    assert_eq!(sent(&Asked { starter: gesture(), create: machine() }), the_one_request());
}

// `cmux vm new` with the app running: vm.rs runs `cloud new-machine`.
#[test]
fn cmux_vm_new() {
    assert_eq!(sent(&Asked { starter: socket(), create: machine() }), the_one_request());
}

// The MCP tools (`cloud_start_chat`, `cloud_start_session`, `cloud_new_machine`): mcp/cloud_tools.rs runs
// the same app actions with the `mcp` origin.
#[test]
fn the_mcp_tools() {
    assert_eq!(sent(&Asked { starter: delegated(), create: machine() }), the_one_request());
}

// An agent's own start from its chat: `CloudStartSession.agentAsk` runs it as the person once they let
// agents start without asking, or once they click Start on its card.
#[test]
fn an_agents_own_start() {
    assert_eq!(sent(&Asked { starter: delegated(), create: machine() }), the_one_request());
    assert_eq!(sent(&Asked { starter: gesture(), create: machine() }), the_one_request());
}

// Settings > Models' machine for a Claude login: `createSettingsClaudeMachine`, AppServices+Cloud.swift.
#[test]
fn the_settings_sign_in_machine() {
    assert_eq!(sent(&Asked { starter: gesture(), create: machine() }), the_one_request());
}

// The differences, each from an explicit choice.

#[test]
fn a_person_who_asked_to_be_asked_first_keeps_the_relays_hold() {
    // `cloud.agentsStartWithoutAsking` off: a socket run does not start as the person, and the policy asks.
    let asks = Starter {
        started_by_person: crate::moves::wait::starts_as_person(false, false),
        policy_asks_first: true,
        ..socket()
    };
    assert!(asks_first(&asks));
    let (op, args, route) = sent(&Asked { starter: asks, create: machine() });
    assert_eq!(route, Route::Relay);
    assert_eq!((op, args), (CREATE_OP, the_one_request().1), "the same machine either way");
    // Their own gesture asks nothing, whatever the policy.
    let own = Starter { policy_asks_first: true, ..gesture() };
    assert!(!asks_first(&own));
    assert_eq!(sent(&Asked { starter: own, create: machine() }).2, Route::Direct);
}

#[test]
fn an_explicit_size_changes_only_the_size() {
    let create = CreateInput {
        cpu: Some(8),
        memory_mb: Some(16384),
        size_name: Some("lg".into()),
        ..machine()
    };
    for starter in [gesture(), delegated()] {
        let (op, args, route) = sent(&Asked { starter, create: create.clone() });
        assert_eq!((op, route), (CREATE_OP, Route::Direct));
        assert_eq!(args, json!({"size": {"cpu": 8, "memory_mb": 16384, "disk_mb": 20480}}));
    }
}

#[test]
fn an_environment_boots_over_the_relay_from_every_entry_point() {
    let create = CreateInput { environment: Some("env_1".into()), ..machine() };
    for starter in [gesture(), delegated()] {
        let (op, _, route) = sent(&Asked { starter, create: create.clone() });
        assert_eq!((op, route), (BOOT_OP, Route::Relay));
    }
}

// The key's history, which no entry point changes.

#[test]
fn a_key_keeps_its_first_route() {
    for kept in [Route::Direct, Route::Relay] {
        for as_person in [true, false] {
            let send = Send {
                route: Some(kept),
                was_sent: true,
                as_person,
                team: "team_a".into(),
                ..Send::default()
            };
            assert_eq!(route(&send), kept);
        }
    }
}

#[test]
fn a_key_sent_or_approved_before_routes_were_kept_stays_on_the_relay() {
    let sent = Send { was_sent: true, as_person: true, team: "team_a".into(), ..Send::default() };
    let approved =
        Send { approval: true, as_person: true, team: "team_a".into(), ..Send::default() };
    assert_eq!(route(&sent), Route::Relay);
    assert_eq!(route(&approved), Route::Relay);
}

#[test]
fn an_unknown_team_or_a_caller_that_cannot_go_direct_stays_on_the_relay() {
    let teamless = Send { as_person: true, ..Send::default() };
    assert_eq!(route(&teamless), Route::Relay);
    // A ledger that keeps no route, or a start whose direct call was refused before the op ran.
    let held = Starter { direct_allowed: false, ..gesture() };
    assert!(!goes_as_person(&held));
    assert_eq!(sent(&Asked { starter: held, create: machine() }).2, Route::Relay);
}

#[test]
fn the_wire_shapes_the_app_sends() {
    let starter: Starter = serde_json::from_value(
        json!({"startedByPerson": true, "policyAsksFirst": true, "directAllowed": true}),
    )
    .unwrap();
    assert!(goes_as_person(&starter));
    let send: Send = serde_json::from_value(
        json!({"route": "direct", "wasSent": true, "asPerson": false, "team": "team_a"}),
    )
    .unwrap();
    assert_eq!(serde_json::to_value(route(&send)).unwrap(), json!("direct"));
    // Nothing said: the relay, the route that asks.
    assert_eq!(route(&serde_json::from_value(json!({})).unwrap()), Route::Relay);
}
