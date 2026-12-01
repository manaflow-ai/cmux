use super::*;
use std::collections::BTreeMap;

fn run(pairs: &[(&str, &str)], launcher: bool) -> Option<String> {
    let env: BTreeMap<String, String> =
        pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
    let person = env.get(PERSON_ENV).map(String::as_str) == Some("1");
    custom_headers(|k| env.get(k).cloned(), launcher, person)
}

const GATEWAY: (&str, &str) = ("ANTHROPIC_BASE_URL", "http://sr2-gateway.tail137216.ts.net:4016");

#[test]
fn a_persons_chat_on_the_gateway_asks_for_the_reserve() {
    let got = run(
        &[
            GATEWAY,
            (PERSON_ENV, "1"),
            (
                HEADERS_ENV,
                concat!(
                    "X-Cmux-Agent-Id: chat-1\n",
                    cmux_gateway_wire::wire!(PRIORITY_HEADER_LOWER),
                    ": lane"
                ),
            ),
        ],
        false,
    );
    assert_eq!(
        got.as_deref(),
        Some(concat!(
            "X-Cmux-Agent-Id: chat-1\n",
            cmux_gateway_wire::wire!(PRIORITY_HEADER),
            ": person"
        ))
    );
}

#[test]
fn the_sr2_launcher_gets_it_with_no_base_url() {
    assert_eq!(
        run(&[(PERSON_ENV, "1")], true).as_deref(),
        Some(concat!(cmux_gateway_wire::wire!(PRIORITY_HEADER), ": person"))
    );
    assert!(is_sr2_launcher("sr2"));
    assert!(is_sr2_launcher("/Users/leoli/bin/sr2"));
    assert!(!is_sr2_launcher("claude"));
    assert!(!is_sr2_launcher("/usr/local/bin/sr2-helper"));
    // The app's default chat profile: argv ~/.local/bin/claude-sr2, profile
    // claude-sr2 or claude-sr2-pipe, family derived as plain `claude`.
    assert!(is_sr2_launcher("/Users/leoli/.local/bin/claude-sr2"));
    assert!(is_sr2_launcher("claude-sr2-pipe"));
    assert!(!is_sr2_launcher("claude"));
    assert!(!is_sr2_launcher("claude-sr2x"));
}

#[test]
fn a_lane_never_carries_it() {
    assert_eq!(
        run(
            &[GATEWAY, (HEADERS_ENV, concat!(cmux_gateway_wire::wire!(SESSION_HEADER), ": k"))],
            false
        ),
        None
    );
    // One its login or profile set is dropped: only the daemon's mark asks.
    let got = run(
        &[
            GATEWAY,
            (
                HEADERS_ENV,
                concat!(
                    cmux_gateway_wire::wire!(PRIORITY_HEADER),
                    ": person\n",
                    cmux_gateway_wire::wire!(SESSION_HEADER),
                    ": k"
                ),
            ),
        ],
        false,
    );
    assert_eq!(got.as_deref(), Some(concat!(cmux_gateway_wire::wire!(SESSION_HEADER), ": k")));
    assert_eq!(run(&[(PERSON_ENV, "0")], true), None);
}

// Until 2026-11-24 this pass dropped the line gateway_priority had just
// set, so on sr2 a coordinator ran as a lane and its /compact got the
// pool's 503.
#[test]
fn acpmuxs_own_class_survives_on_the_gateway() {
    let env = |value: &'static str, headers: &'static str| {
        [GATEWAY, (crate::gateway_priority::ENV, value), (HEADERS_ENV, headers)]
    };
    let coord = concat!(
        cmux_gateway_wire::wire!(SESSION_HEADER),
        ": k\n",
        cmux_gateway_wire::wire!(PRIORITY_HEADER),
        ": coordinator"
    );
    assert_eq!(run(&env("coordinator", coord), false), None, "already right");
    assert_eq!(
        run(
            &env(
                "coordinator",
                concat!(
                    cmux_gateway_wire::wire!(PRIORITY_HEADER),
                    ": person\n",
                    cmux_gateway_wire::wire!(SESSION_HEADER),
                    ": k"
                )
            ),
            false
        )
        .as_deref(),
        Some(coord),
        "a login's line gives way to acpmux's own"
    );
    assert_eq!(
        run(&env("batch", concat!(cmux_gateway_wire::wire!(PRIORITY_HEADER), ": batch")), true),
        None,
        "a review keeps batch through the launcher"
    );
    let mut person = env("coordinator", coord).to_vec();
    person.push((PERSON_ENV, "1"));
    assert_eq!(
        run(&person, false).as_deref(),
        Some(concat!(
            cmux_gateway_wire::wire!(SESSION_HEADER),
            ": k\n",
            cmux_gateway_wire::wire!(PRIORITY_HEADER),
            ": person"
        )),
        "the person's mark wins"
    );
}

#[test]
fn other_routes_get_nothing() {
    assert_eq!(run(&[(PERSON_ENV, "1")], false), None, "Claude talks to Anthropic directly");
    let direct = [("ANTHROPIC_BASE_URL", "https://api.anthropic.com"), (PERSON_ENV, "1")];
    assert_eq!(run(&direct, false), None);
}

#[test]
fn mark_is_the_daemons_answer() {
    let mut env = BTreeMap::from([(PERSON_ENV.to_owned(), "1".to_owned())]);
    mark(&mut env, false);
    assert!(!env.contains_key(PERSON_ENV), "a profile's or request's value goes");
    mark(&mut env, true);
    assert_eq!(env.get(PERSON_ENV).map(String::as_str), Some("1"));
}
