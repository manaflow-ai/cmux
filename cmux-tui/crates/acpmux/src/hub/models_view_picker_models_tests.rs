use super::*;

#[test]
fn profile_models_cannot_reintroduce_disabled_or_refused_options() {
    let mut models = vec![json!({"id":"cloud/one"}), json!({"id":"local/two"})];
    let disabled = ["local/two".to_owned()];
    drop_disabled(&mut models, &disabled);
    assert_eq!(models, [json!({"id":"cloud/one"})]);
    let mut refused = std::collections::HashMap::new();
    assert!(!allows_profile_models("opencode", &disabled, &refused));
    assert!(!allows_profile_models("pi", &[], &refused));
    refused.insert(("pi".into(), "local/two".into()), "unsupported".into());
    assert!(allows_profile_models("opencode", &[], &refused));
    refused.insert(("opencode".into(), "local/two".into()), "unsupported".into());
    assert!(!allows_profile_models("opencode", &[], &refused));
}

#[test]
fn harness_picker_order_survives_catalog_order_and_aliases() {
    let models = vec![
        json!({"id": "release-b", "aliases": ["b"]}),
        json!({"id": "release-a", "aliases": ["a"]}),
        json!({"id": "older"}),
    ];
    let reported = [("default", "Default"), ("a", "A"), ("b", "B"), ("a", "A")]
        .map(|(id, name)| (id.to_owned(), name.to_owned()));
    assert_eq!(picker_models(&reported, &models), vec!["release-a", "release-b"]);
}

/// Gemini CLI's ACP menu is fixed in each release (0.69.0 names no Gemini 4 model) while it
/// runs any Gemini API id: its catalog models are offered, and the ones newer than its whole
/// menu lead it (user 2026-11-19: "gemini neon didn't automatically appear in model picker").
fn gemini_catalog(runs_any_model: bool) -> Catalog {
    crate::catalog::schema::parse(
        &serde_json::to_vec(&json!({
            "schemaVersion": 1, "generatedAt": "2026-11-19T00:00:00.000Z", "source": "live",
            "harnesses": [{
                "id": "gemini", "name": "Gemini CLI", "brand": "gemini", "families": ["gemini"],
                "modelSource": "catalog", "runsAnyModel": runs_any_model,
                "models": [
                    {"id": "gemini-4-neon", "ref": "google/gemini-4-neon", "name": "Gemini 4 Neon", "shortName": "4 Neon"},
                    {"id": "gemini-3.1-pro-preview", "ref": "google/gemini-3.1-pro-preview", "name": "Gemini 3.1 Pro Preview", "shortName": "3.1 Pro Preview"},
                    {"id": "gemini-2.5-pro", "ref": "google/gemini-2.5-pro", "name": "Gemini 2.5 Pro", "shortName": "2.5 Pro"}
                ]
            }],
            "models": {
                "google/gemini-4-neon": {"name": "Gemini 4 Neon", "releaseDate": "2026-11-18"},
                "google/gemini-3.1-pro-preview": {"name": "Gemini 3.1 Pro Preview", "releaseDate": "2026-02-19"},
                "google/gemini-2.5-pro": {"name": "Gemini 2.5 Pro", "releaseDate": "2025-06-17"}
            },
            "providers": {"google": {"name": "Google"}}
        }))
        .unwrap(),
    )
    .unwrap()
}

#[test]
fn a_disabled_model_never_shows_even_when_the_harness_reports_it() {
    let mut models = vec![
        json!({"id": "gemini-4-neon", "name": "Gemini 4 Neon"}),
        json!({"id": "gemini-3.1-pro-preview", "name": "Gemini 3.1 Pro Preview"}),
    ];
    drop_disabled(&mut models, &["gemini-4-neon".to_owned()]);
    let ids: Vec<&str> = models.iter().filter_map(|m| m["id"].as_str()).collect();
    assert_eq!(ids, ["gemini-3.1-pro-preview"]);
}

fn gemini_menu() -> Vec<(String, String)> {
    [
        ("auto-gemini-3", "Auto (Gemini 3)"),
        ("gemini-3.1-pro-preview", "Gemini 3.1 Pro Preview"),
        ("gemini-2.5-pro", "Gemini 2.5 Pro"),
    ]
    .map(|(id, name)| (id.to_owned(), name.to_owned()))
    .to_vec()
}

#[test]
fn a_harness_that_runs_any_model_offers_catalog_models_its_menu_lacks() {
    let catalog = gemini_catalog(true);
    let curated = &catalog.harnesses[0];
    let offered = offered(&HarnessKind::Acp, Some(curated), &catalog, &gemini_menu(), false);
    let ids: Vec<&str> = offered.iter().filter_map(|m| m["id"].as_str()).collect();
    assert!(ids.contains(&"gemini-4-neon"), "{ids:?}");
    assert!(ids.contains(&"auto-gemini-3"), "the harness's own choices stay: {ids:?}");
    assert_eq!(newer_than_menu(curated, &catalog, &gemini_menu()), ["gemini-4-neon"]);
}

#[test]
fn a_harness_whose_menu_is_the_account_list_keeps_only_what_it_reports() {
    let catalog = gemini_catalog(false);
    let curated = &catalog.harnesses[0];
    let offered = offered(&HarnessKind::Acp, Some(curated), &catalog, &gemini_menu(), false);
    assert!(!offered.iter().any(|m| m["id"] == "gemini-4-neon"));
    assert!(newer_than_menu(curated, &catalog, &gemini_menu()).is_empty());
}

/// A menu with no dated model gives nothing to compare: no catalog model is promoted.
#[test]
fn an_undated_menu_promotes_nothing() {
    let catalog = gemini_catalog(true);
    let menu = vec![("auto-gemini-3".to_owned(), "Auto".to_owned())];
    assert!(newer_than_menu(&catalog.harnesses[0], &catalog, &menu).is_empty());
}

#[test]
fn a_new_harness_model_needs_no_cmux_top_list_update() {
    let models = vec![json!({"id": "new-family"}), json!({"id": "existing"})];
    let reported = [("existing", "Existing"), ("new-family", "New")]
        .map(|(id, name)| (id.to_owned(), name.to_owned()));
    assert_eq!(picker_models(&reported, &models), vec!["existing", "new-family"]);
}

/// Codex's `model/list` is what the account runs, so the picker keeps to it, but an older Codex
/// lists no release newer than itself: GPT-6.2 Sol stayed hidden until the person updated Codex
/// (Leo, 2026-11-20: "enable seeing new models even when ppl dont upgradetheir stuff"). A newer
/// release of a family the CLI lists is offered and leads the menu; a family it lists none of
/// (an API-only release), a deprecated one and a later-dated variant of a listed release stay
/// out: models.dev files GPT-6.1 Sol Healthcare under gpt-sol, dated 2026-11-24, and it led an
/// older Codex's menu as the newest Sol, so picking "GPT-6.1 Sol" ran the Healthcare model.
fn codex_catalog() -> Catalog {
    crate::catalog::schema::parse(
        &serde_json::to_vec(&json!({
            "schemaVersion": 1, "generatedAt": "2026-11-26T00:00:00.000Z", "source": "live",
            "harnesses": [{
                "id": "codex", "name": "Codex", "brand": "openai", "families": ["codex"],
                "modelSource": "catalog",
                "models": [
                    {"id": "gpt-6.2-sol", "ref": "openai/gpt-6.2-sol", "name": "GPT-6.2 Sol", "shortName": "GPT-6.2 Sol"},
                    {"id": "gpt-6.2-astra", "ref": "openai/gpt-6.2-astra", "name": "GPT-6.2 Astra", "shortName": "GPT-6.2 Astra"},
                    {"id": "gpt-6.1-sol", "ref": "openai/gpt-6.1-sol", "name": "GPT-6.1 Sol", "shortName": "GPT-6.1 Sol"},
                    {"id": "gpt-6-sol", "ref": "openai/gpt-6-sol", "name": "GPT-6 Sol", "shortName": "GPT-6 Sol"},
                    {"id": "gpt-6.1-luna", "ref": "openai/gpt-6.1-luna", "name": "GPT-6.1 Luna", "shortName": "GPT-6.1 Luna", "status": "deprecated"},
                    {"id": "gpt-6-luna", "ref": "openai/gpt-6-luna", "name": "GPT-6 Luna", "shortName": "GPT-6 Luna"},
                    {"id": "gpt-6.2-sol-healthcare", "ref": "openai/gpt-6.2-sol-healthcare", "name": "GPT-6.2 Sol Healthcare", "shortName": "GPT-6.2 Sol Healthcare"},
                    {"id": "gpt-6.1-sol-healthcare", "ref": "openai/gpt-6.1-sol-healthcare", "name": "GPT-6.1 Sol Healthcare", "shortName": "GPT-6.1 Sol Healthcare"}
                ]
            }],
            "models": {
                "openai/gpt-6.2-sol": {"name": "GPT-6.2 Sol", "family": "gpt-sol", "releaseDate": "2026-11-17"},
                "openai/gpt-6.2-astra": {"name": "GPT-6.2 Astra", "family": "gpt-astra", "releaseDate": "2026-11-17"},
                "openai/gpt-6.1-sol": {"name": "GPT-6.1 Sol", "family": "gpt-sol", "releaseDate": "2026-09-29"},
                "openai/gpt-6-sol": {"name": "GPT-6 Sol", "family": "gpt-sol", "releaseDate": "2026-09-22"},
                "openai/gpt-6.1-luna": {"name": "GPT-6.1 Luna", "family": "gpt-luna", "releaseDate": "2026-09-29"},
                "openai/gpt-6-luna": {"name": "GPT-6 Luna", "family": "gpt-luna", "releaseDate": "2026-09-22"},
                "openai/gpt-6.2-sol-healthcare": {"name": "GPT-6.2 Sol Healthcare", "family": "gpt-sol", "releaseDate": "2026-11-24"},
                "openai/gpt-6.1-sol-healthcare": {"name": "GPT-6.1 Sol Healthcare", "family": "gpt-sol", "releaseDate": "2026-11-24"}
            },
            "providers": {"openai": {"name": "OpenAI"}}
        }))
        .unwrap(),
    )
    .unwrap()
}

fn old_codex_menu() -> Vec<(String, String)> {
    [("gpt-6.1-sol", "GPT-6.1 Sol"), ("gpt-6-sol", "GPT-6 Sol"), ("gpt-6-luna", "GPT-6 Luna")]
        .map(|(id, name)| (id.to_owned(), name.to_owned()))
        .to_vec()
}

#[test]
fn an_older_codex_still_offers_the_newer_release_of_a_family_it_runs() {
    let catalog = codex_catalog();
    let curated = &catalog.harnesses[0];
    let offered = offered(&HarnessKind::Acp, Some(curated), &catalog, &old_codex_menu(), true);
    let ids: Vec<&str> = offered.iter().filter_map(|m| m["id"].as_str()).collect();
    assert_eq!(ids, ["gpt-6.2-sol", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-luna"]);
    assert_eq!(newer_than_menu(curated, &catalog, &old_codex_menu()), ["gpt-6.2-sol"]);
}

#[test]
fn a_current_codex_menu_promotes_nothing() {
    let catalog = codex_catalog();
    let mut menu = old_codex_menu();
    menu.insert(0, ("gpt-6.2-sol".to_owned(), "GPT-6.2 Sol".to_owned()));
    assert!(newer_than_menu(&catalog.harnesses[0], &catalog, &menu).is_empty());
}

#[test]
fn a_later_dated_variant_is_not_a_newer_release() {
    assert_eq!(release_line("gpt-6.1-sol"), "gpt-sol");
    assert_eq!(release_line("openai/gpt-6.2-sol"), "gpt-sol");
    assert_eq!(release_line("gpt-6.1-sol-healthcare"), "gpt-sol-healthcare");
    assert_eq!(release_line("gpt-5.6"), "gpt");
}

/// #74405: Gemini CLI 0.72's menu labels `gemini-3.1-pro-preview-customtools` with the raw id
/// "gemini-3.1-pro-preview", and the picker showed that raw id beside display names. A row
/// labelled with a catalog model's id is that model: its catalog name and metadata, under the
/// CLI's own id (what picking it runs), the catalog id an alias; no second row for it.
#[test]
fn a_menu_row_labelled_with_a_catalog_id_takes_that_models_name() {
    let catalog = gemini_catalog(true);
    let curated = &catalog.harnesses[0];
    let menu: Vec<(String, String)> = [
        ("auto", "Auto"),
        ("gemini-3.1-pro-preview-customtools", "gemini-3.1-pro-preview"),
        ("gemini-2.5-pro", "gemini-2.5-pro"),
    ]
    .map(|(id, name)| (id.to_owned(), name.to_owned()))
    .to_vec();
    let models = offered(&HarnessKind::Acp, Some(curated), &catalog, &menu, false);
    let row = models
        .iter()
        .find(|m| m["id"] == "gemini-3.1-pro-preview-customtools")
        .unwrap_or_else(|| panic!("{models:?}"));
    assert_eq!(row["name"], "Gemini 3.1 Pro Preview", "{row}");
    assert_eq!(row["curated"], true, "{row}");
    assert_eq!(row["aliases"], json!(["gemini-3.1-pro-preview"]), "{row}");
    assert!(!models.iter().any(|m| m["id"] == "gemini-3.1-pro-preview"), "{models:?}");
    assert_eq!(models.iter().filter(|m| m["name"] == "Gemini 3.1 Pro Preview").count(), 1);
    // A row listed by its own id keeps its catalog name too.
    assert!(models.iter().any(|m| m["id"] == "gemini-2.5-pro" && m["name"] == "Gemini 2.5 Pro"));
    assert_eq!(
        picker_models(&menu, &models),
        ["auto", "gemini-3.1-pro-preview-customtools", "gemini-2.5-pro"].map(str::to_owned)
    );
    // The menu names 3.1 Pro: only Neon is newer than it.
    assert_eq!(newer_than_menu(curated, &catalog, &menu), ["gemini-4-neon"]);
}

/// #74405: deprecated Gemini 4 Argon led Gemini CLI's menu as "newer than its menu": a harness
/// that runs any model id never has a deprecated catalog model promoted ahead of its own choices.
#[test]
fn a_deprecated_model_never_leads_a_menu_that_runs_any_model() {
    let catalog = crate::catalog::schema::parse(
        &serde_json::to_vec(&json!({
            "schemaVersion": 1, "generatedAt": "2026-12-04T00:00:00.000Z", "source": "live",
            "harnesses": [{
                "id": "gemini", "name": "Gemini CLI", "brand": "gemini", "families": ["gemini"],
                "modelSource": "catalog", "runsAnyModel": true,
                "models": [
                    {"id": "gemini-4-neon", "ref": "google/gemini-4-neon", "name": "Gemini 4 Neon", "shortName": "4 Neon"},
                    {"id": "gemini-4-argon", "ref": "google/gemini-4-argon", "name": "Gemini 4 Argon", "shortName": "4 Argon", "status": "deprecated"},
                    {"id": "gemini-3.1-pro-preview", "ref": "google/gemini-3.1-pro-preview", "name": "Gemini 3.1 Pro Preview", "shortName": "3.1 Pro Preview"}
                ]
            }],
            "models": {
                "google/gemini-4-neon": {"name": "Gemini 4 Neon", "releaseDate": "2026-11-18"},
                "google/gemini-4-argon": {"name": "Gemini 4 Argon", "releaseDate": "2026-10-13"},
                "google/gemini-3.1-pro-preview": {"name": "Gemini 3.1 Pro Preview", "releaseDate": "2026-02-19"}
            },
            "providers": {"google": {"name": "Google"}}
        }))
        .unwrap(),
    )
    .unwrap();
    let curated = &catalog.harnesses[0];
    let menu = vec![("gemini-3.1-pro-preview".to_owned(), "gemini-3.1-pro-preview".to_owned())];
    assert_eq!(newer_than_menu(curated, &catalog, &menu), ["gemini-4-neon"]);
    // Still offered, for the full list's Legacy section.
    let models = offered(&HarnessKind::Acp, Some(curated), &catalog, &menu, false);
    assert!(models.iter().any(|m| m["id"] == "gemini-4-argon"), "{models:?}");
}

/// Cursor's ACP list names each model by its bare slug, its id carrying the variant it runs
/// (cursor-agent 2026.12.10, signed in, 2026-12-14: `claude-opus-5-5[context=300k,effort=medium,
/// fast=false]` named "claude-opus-5-5"), so the picker showed "claude-opus-5-5". A slug the
/// catalog knows (under any provider) reads by the catalog's name; the id the agent takes stays.
#[test]
fn a_reported_slug_name_reads_by_the_catalogs_name_and_keeps_its_id() {
    let catalog = crate::catalog::schema::parse(
        &serde_json::to_vec(&json!({
            "schemaVersion": 1, "generatedAt": "2026-12-14T00:00:00.000Z", "source": "live",
            "harnesses": [{
                "id": "cursor", "name": "Cursor", "brand": "cursor", "families": ["cursor"],
                "modelSource": "probe", "models": []
            }],
            "models": {
                "anthropic/claude-opus-5-5": {"name": "Claude Opus 5.5"},
                "opencode/claude-opus-5-5": {"name": "Claude Opus 5.5"},
                "xai/grok-4.7": {"name": "Grok 4.7"}
            },
            "providers": {}
        }))
        .unwrap(),
    )
    .unwrap();
    let reported = [
        ("default[]", "Auto"),
        ("claude-opus-5-5[context=300k,effort=medium,fast=false]", "claude-opus-5-5"),
        ("grok-4.7[context=256k,reasoning_effort=high,fast=true]", "grok-4.7"),
        ("composer-2.5[fast=true]", "composer-2.5"),
        ("claude-opus-5-5-thinking", "Opus 5.5 Thinking"),
    ]
    .map(|(id, name)| (id.to_owned(), name.to_owned()));
    let rows = offered(&HarnessKind::Acp, None, &catalog, &reported, false);
    let shown: Vec<(&str, &str)> =
        rows.iter().map(|r| (r["id"].as_str().unwrap(), r["name"].as_str().unwrap())).collect();
    assert_eq!(
        shown,
        vec![
            ("default[]", "Auto"),
            ("claude-opus-5-5[context=300k,effort=medium,fast=false]", "Claude Opus 5.5"),
            ("grok-4.7[context=256k,reasoning_effort=high,fast=true]", "Grok 4.7"),
            // No catalog entry: the agent's own name stays.
            ("composer-2.5[fast=true]", "composer-2.5"),
            // A name the agent wrote itself is never replaced.
            ("claude-opus-5-5-thinking", "Opus 5.5 Thinking"),
        ]
    );
}

/// Claude Code's live list names only its current releases (Opus 5.5, Fable 5.2, Sonnet 5.5,
/// Haiku 5.5), while `--model` and `/model` take any release id. Every catalog Claude release is
/// offered; the live ones lead `topModels`, so pickers list the rest as older models (Aziz,
/// 2026-12-19: "is it possible to also show older models").
#[test]
fn claude_code_offers_older_catalog_releases_beside_its_live_list() {
    let catalog =
        crate::catalog::schema::parse(crate::catalog::BUNDLED.inflate().as_bytes()).unwrap();
    let curated = catalog.harnesses.iter().find(|h| h.id == "claude").unwrap();
    let live: Vec<(String, String)> = [
        ("default", "Default"),
        ("claude-opus-5-5", "Opus 5.5"),
        ("claude-fable-5-2", "Fable 5.2"),
        ("claude-sonnet-5-5", "Sonnet 5.5"),
        ("claude-haiku-5-5", "Haiku 5.5"),
    ]
    .map(|(id, name)| (id.to_owned(), name.to_owned()))
    .to_vec();
    let offered = offered(&HarnessKind::ClaudeStdio, Some(curated), &catalog, &live, true);
    let ids: Vec<&str> = offered.iter().filter_map(|m| m["id"].as_str()).collect();
    for model in &curated.models {
        assert!(ids.contains(&model.id.as_str()), "{} is offered: {ids:?}", model.id);
    }
    assert!(ids.contains(&"claude-opus-4-8"), "an older release: {ids:?}");
    let top = picker_models(&live, &offered);
    assert_eq!(
        top,
        ["claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "claude-haiku-5-5"]
    );
    assert!(!top.iter().any(|id| id == "claude-opus-4-8"), "older releases are not current");
}

#[test]
fn unprobed_catalog_fallback_omits_specialized_subline_variants_and_keeps_reported_ones() {
    let catalog = crate::catalog::schema::parse(
        &serde_json::to_vec(&json!({
            "schemaVersion": 1,
            "generatedAt": "2026-12-07T00:00:00.000Z",
            "source": "live",
            "harnesses": [{
                "id": "codex",
                "name": "Codex",
                "brand": "openai",
                "families": ["codex"],
                "modelSource": "catalog",
                "defaultModel": "model-2-a",
                "models": [
                    {"id": "model-1-a-specialized", "ref": "provider/model-1-a-specialized", "name": "Model 1 A Specialized", "shortName": "Model 1 A Specialized"},
                    {"id": "model-2-a-specialized", "ref": "provider/model-2-a-specialized", "name": "Model 2 A Specialized", "shortName": "Model 2 A Specialized"},
                    {"id": "model-2-a", "ref": "provider/model-2-a", "name": "Model 2 A", "shortName": "Model 2 A"},
                    {"id": "model-1-a", "ref": "provider/model-1-a", "name": "Model 1 A", "shortName": "Model 1 A"}
                ]
            }],
            "models": {
                "provider/model-1-a-specialized": {"name": "Model 1 A Specialized", "family": "model-a", "releaseDate": "2026-11-24"},
                "provider/model-2-a-specialized": {"name": "Model 2 A Specialized", "family": "model-a", "releaseDate": "2026-11-24"},
                "provider/model-2-a": {"name": "Model 2 A", "family": "model-a", "releaseDate": "2026-11-17"},
                "provider/model-1-a": {"name": "Model 1 A", "family": "model-a", "releaseDate": "2026-09-29"}
            },
            "providers": {"provider": {"name": "Provider"}}
        }))
        .unwrap(),
    )
    .unwrap();
    let curated = &catalog.harnesses[0];
    let unprobed = offered(&HarnessKind::Acp, Some(curated), &catalog, &[], false);
    let unprobed_ids: Vec<&str> = unprobed.iter().filter_map(|m| m["id"].as_str()).collect();
    assert_eq!(unprobed_ids, ["model-2-a", "model-1-a"]);

    // If the harness itself reports a specialized variant, it is still offered.
    let reported = vec![
        ("model-2-a".to_owned(), "Model 2 A".to_owned()),
        ("model-2-a-specialized".to_owned(), "Model 2 A Specialized".to_owned()),
    ];
    let probed = offered(&HarnessKind::Acp, Some(curated), &catalog, &reported, true);
    let probed_ids: Vec<&str> = probed.iter().filter_map(|m| m["id"].as_str()).collect();
    assert!(probed_ids.contains(&"model-2-a-specialized"), "{probed_ids:?}");
}
