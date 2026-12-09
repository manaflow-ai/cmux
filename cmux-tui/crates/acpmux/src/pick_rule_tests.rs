//! Every transition of the picker's rule, each asserting the whole next pick (Leo 2026-12-08:
//! "i only expect changes to be atomic.").

use super::*;

fn model(id: &str, family: &str, efforts: &[&str], default: Option<&str>) -> ModelOffer {
    ModelOffer {
        id: id.to_owned(),
        family: Some(family.to_owned()),
        efforts: efforts.iter().map(|e| (*e).to_owned()).collect(),
        default_effort: default.map(str::to_owned),
    }
}

fn opus() -> ModelOffer {
    model("opus-5", "claude", &["low", "medium", "high"], Some("high"))
}
fn sonnet() -> ModelOffer {
    model("sonnet-5", "claude", &["low", "medium", "high"], Some("medium"))
}
fn haiku() -> ModelOffer {
    model("haiku-5", "claude", &[], None)
}
fn gpt() -> ModelOffer {
    model("gpt-6", "openai", &["low", "medium", "high", "xhigh"], Some("medium"))
}
fn gpt_mini() -> ModelOffer {
    model("gpt-6-mini", "openai", &["low", "medium"], Some("low"))
}

fn route(
    harness: &str,
    account: Option<&str>,
    place: Place,
    family: &str,
    models: Option<Vec<ModelOffer>>,
    verdict: Verdict,
) -> RouteOffer {
    RouteOffer {
        harness: harness.to_owned(),
        account: account.map(str::to_owned),
        place,
        family: Some(family.to_owned()),
        models,
        verdict: Some(verdict),
    }
}

/// This Mac: Claude Code (its own login offers Opus, Sonnet, Haiku; the `work` account only Sonnet
/// and Haiku; the `team` account has not reported), a second Claude route `claude-sr2` (Opus and
/// Sonnet), Codex, Antigravity signed out, Gemini CLI missing. Cloud: Claude Code with Sonnet only.
fn offers() -> Vec<RouteOffer> {
    use Place::*;
    use Verdict::*;
    vec![
        route("claude", None, ThisMac, "claude", Some(vec![opus(), sonnet(), haiku()]), Ready),
        route("claude", Some("work"), ThisMac, "claude", Some(vec![sonnet(), haiku()]), Ready),
        route("claude", Some("team"), ThisMac, "claude", None, Ready),
        route("claude-sr2", None, ThisMac, "claude", Some(vec![opus(), sonnet()]), Ready),
        route("codex", None, ThisMac, "openai", Some(vec![gpt(), gpt_mini()]), NeedsUpdate),
        route(
            "agy",
            None,
            ThisMac,
            "gemini",
            Some(vec![model("gemini-3", "gemini", &[], None)]),
            SignedOut,
        ),
        route("gemini", None, ThisMac, "gemini", None, Missing),
        route("claude", None, Cloud, "claude", Some(vec![sonnet()]), Ready),
    ]
}

fn pick(
    harness: &str,
    account: Option<&str>,
    family: &str,
    model: &str,
    level: Option<&str>,
) -> Pick {
    Pick {
        harness: Some(harness.to_owned()),
        account: account.map(str::to_owned),
        family: Some(family.to_owned()),
        model: Some(model.to_owned()),
        reasoning: level.map(str::to_owned),
        place: Place::ThisMac,
    }
}

fn claude_opus_high() -> Pick {
    pick("claude", None, "claude", "opus-5", Some("high"))
}

fn step(memory: &mut Memory, from: &Pick, change: Change) -> Outcome {
    next(memory, from, &change, &offers())
}

fn account(id: Option<&str>) -> Change {
    Change::Account { account: id.map(str::to_owned) }
}
fn harness(id: &str) -> Change {
    Change::Harness { harness: id.to_owned() }
}

#[test]
fn an_account_switch_changes_only_the_account() {
    let mut memory = Memory::default();
    // `personal` lists no models of its own: it inherits the harness's, so only the account moves.
    let out = step(&mut memory, &claude_opus_high(), account(Some("personal")));
    assert_eq!(out.pick, pick("claude", Some("personal"), "claude", "opus-5", Some("high")));
    assert_eq!(out.reason, None);
    // An account that has not reported yet changes nothing else either.
    let out = step(&mut memory, &claude_opus_high(), account(Some("team")));
    assert_eq!(out.pick, pick("claude", Some("team"), "claude", "opus-5", Some("high")));
    assert_eq!(out.code, None);
}

#[test]
fn an_account_without_the_model_takes_the_nearest_and_says_why() {
    let mut memory = Memory::default();
    let out = step(&mut memory, &claude_opus_high(), account(Some("work")));
    // Same family first, and the level stays because Sonnet offers High.
    assert_eq!(out.pick, pick("claude", Some("work"), "claude", "sonnet-5", Some("high")));
    assert_eq!(out.code.as_deref(), Some("modelNotOffered"));
    assert!(out.reason.unwrap().contains("opus-5"));
    // Back to the harness's own login: Sonnet is offered there, so it stays.
    let back = step(&mut memory, &out.pick, account(None));
    assert_eq!(back.pick, pick("claude", None, "claude", "sonnet-5", Some("high")));
    assert_eq!(back.reason, None);
}

#[test]
fn every_account_switch_keeps_a_model_that_account_offers() {
    let all = offers();
    let starts = [
        claude_opus_high(),
        pick("claude", None, "claude", "haiku-5", None),
        pick("claude", Some("work"), "claude", "sonnet-5", Some("low")),
    ];
    for start in &starts {
        for to in [None, Some("work"), Some("team"), Some("personal")] {
            let mut memory = Memory::default();
            let out = next(&mut memory, start, &account(to), &all);
            assert_eq!(out.pick.harness, start.harness, "{start:?} -> {to:?}");
            assert_eq!(out.pick.account.as_deref(), to, "{start:?} -> {to:?}");
            let offered = models_of(&all, "claude", to, Place::ThisMac).unwrap();
            let chosen = offered.iter().find(|m| Some(&m.id) == out.pick.model.as_ref());
            let chosen = chosen.unwrap_or_else(|| panic!("{start:?} -> {to:?}: {out:?}"));
            // The model stays whenever the account offers it.
            if offered.iter().any(|m| Some(&m.id) == start.model.as_ref()) {
                assert_eq!(out.pick.model, start.model, "{start:?} -> {to:?}");
                assert_eq!(out.pick.reasoning, start.reasoning, "{start:?} -> {to:?}");
                assert_eq!(out.reason, None);
            }
            // The level is always one the model offers.
            match &out.pick.reasoning {
                Some(level) => assert!(chosen.efforts.contains(level)),
                None => assert!(chosen.efforts.is_empty()),
            }
        }
    }
}

#[test]
fn a_harness_switch_takes_that_harness_last_used_account() {
    let mut memory = Memory::default();
    let on_work = step(&mut memory, &claude_opus_high(), account(Some("work"))).pick;
    let codex = step(&mut memory, &on_work, harness("codex"));
    // First time on Codex: its first model; the level carries over because it offers High.
    assert_eq!(codex.pick, pick("codex", None, "openai", "gpt-6", Some("high")));
    assert_eq!(codex.reason, None);
    let back = step(&mut memory, &codex.pick, harness("claude"));
    // Back on Claude Code: its account, model and level as last used, together.
    assert_eq!(back.pick, pick("claude", Some("work"), "claude", "sonnet-5", Some("high")));
    assert_eq!(back.reason, None);
    // And Codex as last used on it.
    let again = step(&mut memory, &back.pick, harness("codex"));
    assert_eq!(again.pick, codex.pick);
}

#[test]
fn a_harness_switch_to_another_route_of_the_tab_keeps_the_model() {
    let mut memory = Memory::default();
    let out = step(&mut memory, &claude_opus_high(), harness("claude-sr2"));
    assert_eq!(out.pick, pick("claude-sr2", None, "claude", "opus-5", Some("high")));
    assert_eq!(out.reason, None);
    // A model the route does not offer: the nearest of the family, with a reason.
    let haiku = pick("claude", None, "claude", "haiku-5", None);
    let out = step(&mut memory, &haiku, harness("claude-sr2"));
    assert_eq!(out.pick.model.as_deref(), Some("opus-5"));
    assert_eq!(out.code.as_deref(), Some("modelNotOffered"));
}

#[test]
fn a_harness_switch_to_the_same_harness_changes_nothing() {
    let mut memory = Memory::default();
    let out = step(&mut memory, &claude_opus_high(), harness("claude"));
    assert_eq!(out.pick, claude_opus_high());
}

#[test]
fn a_family_tab_opens_on_the_route_last_used_under_it() {
    let mut memory = Memory::default();
    let sr2 = step(&mut memory, &claude_opus_high(), harness("claude-sr2")).pick;
    let codex = step(&mut memory, &sr2, Change::Family { family: "openai".into() }).pick;
    assert_eq!(codex, pick("codex", None, "openai", "gpt-6", Some("high")));
    let claude = step(&mut memory, &codex, Change::Family { family: "claude".into() });
    assert_eq!(claude.pick, pick("claude-sr2", None, "claude", "opus-5", Some("high")));
    // A tab whose routes cannot run picks its first that can be set up, and says why.
    let gemini = step(&mut memory, &claude.pick, Change::Family { family: "gemini".into() });
    assert_eq!(gemini.pick.harness.as_deref(), Some("agy"));
    assert_eq!(gemini.code.as_deref(), Some("signedOut"));
}

#[test]
fn a_model_pick_keeps_the_level_when_offered_and_says_why_when_not() {
    let mut memory = Memory::default();
    let sonnet = step(&mut memory, &claude_opus_high(), Change::Model { model: "sonnet-5".into() });
    assert_eq!(sonnet.pick, pick("claude", None, "claude", "sonnet-5", Some("high")));
    assert_eq!(sonnet.reason, None);
    let haiku = step(&mut memory, &sonnet.pick, Change::Model { model: "haiku-5".into() });
    assert_eq!(haiku.pick, pick("claude", None, "claude", "haiku-5", None));
    assert_eq!(haiku.code.as_deref(), Some("reasoningNotOffered"));
    // A model the account does not offer is refused: the pick stays whole.
    let refused = step(&mut memory, &claude_opus_high(), Change::Model { model: "gpt-6".into() });
    assert_eq!(refused.pick, claude_opus_high());
    assert_eq!(refused.code.as_deref(), Some("modelNotOffered"));
    let on_work = pick("claude", Some("work"), "claude", "sonnet-5", Some("high"));
    let refused = step(&mut memory, &on_work, Change::Model { model: "opus-5".into() });
    assert_eq!(refused.pick, on_work);
}

#[test]
fn a_reasoning_pick_takes_only_a_level_the_model_offers() {
    let mut memory = Memory::default();
    let low = step(&mut memory, &claude_opus_high(), Change::Reasoning { reasoning: "low".into() });
    assert_eq!(low.pick, pick("claude", None, "claude", "opus-5", Some("low")));
    let refused = step(&mut memory, &low.pick, Change::Reasoning { reasoning: "xhigh".into() });
    assert_eq!(refused.pick, low.pick);
    assert_eq!(refused.code.as_deref(), Some("reasoningNotOffered"));
}

#[test]
fn this_mac_and_cloud_each_keep_their_own_pick() {
    let mut memory = Memory::default();
    let cloud = step(&mut memory, &claude_opus_high(), Change::Place { place: Place::Cloud });
    // Cloud offers only Sonnet: the nearest, said, and the level stays (Sonnet offers High).
    let mut expected = pick("claude", None, "claude", "sonnet-5", Some("high"));
    expected.place = Place::Cloud;
    assert_eq!(cloud.pick, expected);
    assert_eq!(cloud.code.as_deref(), Some("modelNotOffered"));
    let low = step(&mut memory, &cloud.pick, Change::Reasoning { reasoning: "low".into() }).pick;
    let mac = step(&mut memory, &low, Change::Place { place: Place::ThisMac });
    assert_eq!(mac.pick, claude_opus_high());
    assert_eq!(mac.reason, None);
    let codex = step(&mut memory, &mac.pick, harness("codex")).pick;
    let cloud_again = step(&mut memory, &codex, Change::Place { place: Place::Cloud });
    assert_eq!(cloud_again.pick, low);
    let mac_again = step(&mut memory, &cloud_again.pick, Change::Place { place: Place::ThisMac });
    assert_eq!(mac_again.pick, codex);
}

#[test]
fn first_run_with_nothing_installed_picks_without_a_model_and_says_not_installed() {
    let mut memory = Memory::default();
    let none = vec![
        route("claude", None, Place::ThisMac, "claude", None, Verdict::Missing),
        route("codex", None, Place::ThisMac, "openai", None, Verdict::Missing),
    ];
    let out = next(&mut memory, &Pick::default(), &harness("claude"), &none);
    assert_eq!(
        out.pick,
        Pick { harness: Some("claude".into()), family: Some("claude".into()), ..Pick::default() }
    );
    assert_eq!(out.code.as_deref(), Some("notInstalled"));
    let tab = next(&mut memory, &out.pick, &Change::Family { family: "openai".into() }, &none);
    assert_eq!(tab.pick.harness.as_deref(), Some("codex"));
    assert_eq!(tab.pick.model, None);
    assert_eq!(tab.code.as_deref(), Some("notInstalled"));
    // Nothing picked yet and nothing changed: the empty pick stays empty.
    let empty = next(&mut Memory::default(), &Pick::default(), &account(Some("work")), &none);
    assert_eq!(empty.pick.harness, None);
    assert_eq!(empty.pick.model, None);
}

#[test]
fn an_installed_but_signed_out_harness_is_picked_whole_and_says_signed_out() {
    let mut memory = Memory::default();
    let out = step(&mut memory, &claude_opus_high(), harness("agy"));
    // Its model is already the one that will run once signed in.
    assert_eq!(out.pick, pick("agy", None, "gemini", "gemini-3", None));
    assert_eq!(out.code.as_deref(), Some("signedOut"));
}

#[test]
fn the_wire_shapes_are_what_the_pane_sends() {
    let request: Request = serde_json::from_value(serde_json::json!({
        "current": {"harness": "claude", "model": "opus-5", "reasoning": "high", "place": "this-mac"},
        "change": {"kind": "account", "account": "work"},
        "offers": [{"harness": "claude", "account": "work", "family": "claude",
                    "models": [{"id": "sonnet-5", "family": "claude", "efforts": ["high"]}],
                    "verdict": "ready"}],
    }))
    .unwrap();
    let out = next(&mut Memory::default(), &request.current, &request.change, &request.offers);
    let wire = serde_json::to_value(&out).unwrap();
    assert_eq!(wire["pick"]["model"], "sonnet-5");
    assert_eq!(wire["pick"]["account"], "work");
    assert_eq!(wire["pick"]["place"], "this-mac");
    assert_eq!(wire["code"], "modelNotOffered");
    let cloud: Change =
        serde_json::from_value(serde_json::json!({"kind": "place", "place": "cloud"})).unwrap();
    assert_eq!(cloud, Change::Place { place: Place::Cloud });
}

#[test]
fn the_memory_survives_a_daemon_restart() {
    let mut memory = Memory::default();
    let on_work = step(&mut memory, &claude_opus_high(), account(Some("work"))).pick;
    let codex = step(&mut memory, &on_work, harness("codex")).pick;
    let cloud = step(&mut memory, &codex, Change::Place { place: Place::Cloud }).pick;
    let mac = step(&mut memory, &cloud, Change::Place { place: Place::ThisMac }).pick;
    // What the hub writes to pick-memory.json, read back by the next daemon.
    let json = serde_json::to_string(&memory.to_saved()).unwrap();
    let mut restarted = Memory::from_saved(serde_json::from_str(&json).unwrap());
    let back = step(&mut restarted, &mac, harness("claude"));
    assert_eq!(back.pick, pick("claude", Some("work"), "claude", "sonnet-5", Some("high")));
    let cloud_again = step(&mut restarted, &back.pick, Change::Place { place: Place::Cloud });
    assert_eq!(cloud_again.pick, cloud);
}
