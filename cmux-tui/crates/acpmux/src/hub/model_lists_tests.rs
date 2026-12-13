use super::*;

fn pairs(ids: &[&str]) -> Vec<(String, String)> {
    ids.iter().map(|id| (id.to_string(), id.to_uppercase())).collect()
}

#[test]
fn an_invalidated_list_is_served_stale_until_a_probe_writes_it_again() {
    let lists = ModelLists::default();
    assert_eq!(lists.acp_freshness("acme"), Freshness::Missing);
    assert!(lists.put_acp("acme", pairs(&["a"]), lists.stamp()));
    assert_eq!(lists.acp_freshness("acme"), Freshness::Fresh);
    lists.invalidate(ListTag::Every);
    assert_eq!(lists.acp_freshness("acme"), Freshness::Stale);
    assert_eq!(lists.acp("acme"), Some(pairs(&["a"])), "a stale list is still served");
    assert!(!lists.put_acp("acme", pairs(&["a"]), lists.stamp()), "the same list again");
    assert_eq!(lists.acp_freshness("acme"), Freshness::Fresh);
    // Another harness's profile changing leaves this one fresh.
    lists.invalidate(ListTag::Profile("other".into()));
    assert_eq!(lists.acp_freshness("acme"), Freshness::Fresh);
}

#[test]
fn a_probe_that_read_across_an_invalidation_writes_a_stale_list() {
    let lists = ModelLists::default();
    let before = lists.stamp();
    lists.invalidate(ListTag::Profile("acme".into()));
    lists.put_acp("acme", pairs(&["a"]), before);
    assert_eq!(lists.acp_freshness("acme"), Freshness::Stale);
}

#[test]
fn a_disk_list_is_stale_and_never_replaces_a_reported_one() {
    let lists = ModelLists::default();
    lists.put_acp("reported", pairs(&["new"]), lists.stamp());
    let served = lists.serve_acp_from_disk([
        ("reported".to_owned(), pairs(&["old"])),
        ("cold".to_owned(), pairs(&["disk"])),
    ]);
    assert_eq!(served, vec!["cold".to_owned()]);
    assert_eq!(lists.acp("reported"), Some(pairs(&["new"])));
    assert_eq!(lists.acp_freshness("reported"), Freshness::Fresh);
    assert_eq!(lists.acp_freshness("cold"), Freshness::Stale);
}

#[test]
fn a_profile_change_resets_the_fallback_warning() {
    let lists = ModelLists::default();
    let refuse_fallback = |harness| {
        lists.put_acp_with(
            harness,
            AcpModelList {
                models: pairs(&["configured"]),
                from_model_option: true,
                ..Default::default()
            },
            None,
            1,
            true,
            lists.stamp(),
        );
        assert!(!lists.put_acp(harness, pairs(&["fallback"]), lists.stamp()));
    };
    refuse_fallback("acme");
    refuse_fallback("other");
    lists.profile_changed("acme");
    let logged = lists.logged_fallbacks.lock().unwrap();
    assert!(!logged.contains("acme"));
    assert!(logged.contains("other"));
}

#[test]
fn a_changed_binary_turns_only_its_live_list_stale() {
    let lists = ModelLists::default();
    let key = |len| CacheKey { program: "/bin/claude".into(), len, modified_ns: 1 };
    let model = LiveModel {
        id: "m".into(),
        name: "M".into(),
        efforts: vec![],
        default_effort: None,
        fast: None,
        service_tiers: vec![],
        is_default: false,
        upgrade: None,
    };
    lists.put_live("claude", vec![model.clone()], Some(key(1)), lists.stamp());
    lists.put_live("codex", vec![model], None, lists.stamp());
    lists.invalidate(ListTag::Binary(key(1)));
    assert_eq!(lists.live_freshness("claude"), Freshness::Stale);
    assert_eq!(lists.live_freshness("codex"), Freshness::Fresh);
    assert_eq!(lists.live_binary("claude"), Some(Some(key(1))));
}

#[test]
fn each_update_of_a_cli_is_claimed_once() {
    let lists = ModelLists::default();
    let key = |len| CacheKey { program: "/bin/codex".into(), len, modified_ns: 1 };
    assert!(!lists.claim_binary_change("codex", &key(1), Some(key(1))), "unchanged");
    assert!(lists.claim_binary_change("codex", &key(1), Some(key(2))));
    // Its probe failed, so the list still names the old program: no second probe.
    assert!(!lists.claim_binary_change("codex", &key(1), Some(key(2))));
    assert!(lists.claim_binary_change("codex", &key(1), Some(key(3))), "another update");
    assert!(lists.claim_binary_change("codex", &key(1), None), "the program is gone");
}

fn levels(pairs: &[(&str, &[&str])]) -> std::collections::HashMap<String, Vec<String>> {
    pairs
        .iter()
        .map(|(m, l)| ((*m).to_owned(), l.iter().map(|s| (*s).to_owned()).collect()))
        .collect()
}

#[test]
fn a_report_from_the_same_binary_keeps_its_levels_and_adds_missing_ones() {
    let kept = levels(&[("neon", &["low", "high"]), ("flash", &[])]);
    let reported =
        levels(&[("neon", &["low", "medium", "high", "xhigh"]), ("flash", &["low", "high"])]);
    let merged = merge_efforts(&kept, reported, true);
    assert_eq!(merged["neon"], ["low", "high"], "the kept levels do not flip");
    assert_eq!(merged["flash"], ["low", "high"], "a model with no levels gets the reported ones");
}

#[test]
fn a_report_from_an_updated_binary_shows_its_own_levels() {
    let kept = levels(&[("neon", &["low", "high"]), ("carbon", &["low"])]);
    let reported = levels(&[("neon", &["low", "medium", "high", "xhigh"])]);
    let merged = merge_efforts(&kept, reported, false);
    assert_eq!(merged["neon"], ["low", "medium", "high", "xhigh"]);
    assert_eq!(merged["carbon"], ["low"], "a model the report named no levels for keeps its own");
}

#[test]
fn an_updated_binary_s_resumed_report_replaces_the_kept_levels() {
    let lists = ModelLists::default();
    let key = |len| CacheKey { program: "/bin/agy".into(), len, ..Default::default() };
    let put = |efforts, binary, replace| {
        lists.put_acp_with(
            "antigravity",
            AcpModelList {
                models: pairs(&["neon"]),
                efforts,
                from_model_option: true,
                ..Default::default()
            },
            Some((Some(binary), None)),
            1,
            replace,
            lists.stamp(),
        )
    };
    put(levels(&[("neon", &[])]), key(1), true);
    // The same binary's resumed report (no availableModels) keeps what it had.
    put(levels(&[("neon", &["low", "high"])]), key(1), false);
    assert_eq!(
        lists.acp_list("antigravity").unwrap().efforts["neon"],
        ["low", "high"],
        "none kept: filled in"
    );
    put(levels(&[("neon", &["low"])]), key(1), false);
    assert_eq!(lists.acp_list("antigravity").unwrap().efforts["neon"], ["low", "high"]);
    // After the update its own levels show at once, no restart.
    let update =
        put(levels(&[("neon", &["low", "medium", "high", "xhigh"])]), key(2), false).unwrap();
    assert!(update.changed);
    assert_eq!(
        lists.acp_list("antigravity").unwrap().efforts["neon"],
        ["low", "medium", "high", "xhigh"]
    );
    assert_eq!(lists.acp_fingerprint("antigravity"), Some((Some(key(2)), None)));
}

#[test]
fn a_same_binary_full_report_preserves_learned_option_efforts_for_still_listed_models() {
    let lists = ModelLists::default();
    let bin = CacheKey { program: "/bin/agy".into(), len: 100, ..Default::default() };
    lists.put_acp_with(
        "antigravity",
        AcpModelList {
            models: pairs(&["gemini-4-neon", "gemini-3.8-flash"]),
            efforts: levels(&[
                ("gemini-4-neon", &["low", "medium", "high", "xhigh"]),
                ("gemini-3.8-flash", &["low", "medium", "high"]),
            ]),
            from_model_option: true,
            ..Default::default()
        },
        Some((Some(bin.clone()), None)),
        2,
        true,
        lists.stamp(),
    );
    // A probe or session opening on gemini-3.8-flash reports availableModels without level
    // suffixes for gemini-4-neon: keep gemini-4-neon's previously learned levels on the same binary.
    lists.put_acp_with(
        "antigravity",
        AcpModelList {
            models: pairs(&["gemini-4-neon", "gemini-3.8-flash"]),
            efforts: levels(&[("gemini-3.8-flash", &["low", "medium", "high"])]),
            from_model_option: true,
            ..Default::default()
        },
        Some((Some(bin), None)),
        2,
        true,
        lists.stamp(),
    );
    let kept = lists.acp_list("antigravity").unwrap();
    assert_eq!(kept.efforts["gemini-4-neon"], ["low", "medium", "high", "xhigh"]);
    assert_eq!(kept.efforts["gemini-3.8-flash"], ["low", "medium", "high"]);
}
