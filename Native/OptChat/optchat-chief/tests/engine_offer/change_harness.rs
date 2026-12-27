use super::{brain, engine};
use optchat_chief::acpmux::Family;
use optchat_chief::brain::EngineRequest;

#[test]
fn switching_from_antigravity_to_claude_drops_the_gemini_turn_model() {
    let dir = tempfile::tempdir().unwrap();
    let mut brain = brain(
        dir.path(),
        &[("claude", Family::Claude), ("antigravity", Family::Other)],
    );
    let set = |h: &str, m: Option<&str>| EngineRequest::Set {
        turn_routing: None,
        harness: Some(h.into()),
        model: m.map(str::to_owned),
        effort: None,
        speed: None,
        compactor_speed: None,
        compactor_harness: None,
        compactor_model: None,
        reactions: Default::default(),
    };
    let saved = || optchat_chief::engine::load(&dir.path().join("engine.json"));
    let first = engine(&mut brain, set("antigravity", Some("gemini-4-neon")));
    assert_eq!(saved().model.as_deref(), Some("gemini-4-neon"), "{first:#}");
    let same = engine(&mut brain, set("antigravity", None));
    assert_eq!(saved().model.as_deref(), Some("gemini-4-neon"), "{same:#}");
    let switched = engine(&mut brain, set("claude", None));
    assert_eq!(saved().harness.as_deref(), Some("claude"), "{switched:#}");
    assert_eq!(saved().model, None);
    let explicit = engine(&mut brain, set("antigravity", Some("gemini-4-neon")));
    assert_eq!(
        saved().model.as_deref(),
        Some("gemini-4-neon"),
        "{explicit:#}"
    );
}

#[test]
fn fast_without_a_model_uses_the_host_turn_model() {
    for (harness, family, model, supported) in [
        ("nameless", Family::Other, "quick", true),
        ("claude-sr", Family::Claude, "opus", false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let mut host = super::common::settings(dir.path());
        host.harness = harness.into();
        host.model = Some(model.into());
        let mut brain = super::recording_brain(
            dir.path(),
            &[(harness, family)],
            std::time::Duration::ZERO,
            Default::default(),
            host,
        );
        let shown = engine(&mut brain, EngineRequest::Show);
        assert_eq!(shown["engine"]["model"], model);
        let picked = engine(
            &mut brain,
            EngineRequest::Set {
                turn_routing: None,
                harness: None,
                model: None,
                speed: Some("fast".into()),
                effort: None,
                compactor_speed: None,
                compactor_harness: None,
                compactor_model: None,
                reactions: Default::default(),
            },
        );
        if supported {
            assert_eq!(picked["engine"]["speed"], "fast", "{picked}");
            assert!(picked["choice"]["model"].is_null());
        } else {
            assert_eq!(picked["error"]["code"], "invalid_speed", "{picked}");
        }
    }
}
