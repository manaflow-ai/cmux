//! The catalog in use: the kill switch's disabled rows, and the URLs and schedule the daemon reads
//! it on.

use super::*;
use serde_json::json;

/// A live catalog's Gemini CLI entry: Gemini 3.1 Pro, with the feed rules the server still sends.
fn base() -> Catalog {
    schema::parse(
        &serde_json::to_vec(&json!({
            "schemaVersion": 1,
            "generatedAt": "2026-10-29T12:08:55.000Z",
            "source": "snapshot",
            "harnesses": [
                {
                    "id": "gemini", "name": "Gemini CLI", "brand": "gemini", "families": ["gemini"],
                    "modelSource": "catalog", "defaultModel": "gemini-3.1-pro-preview", "runsAnyModel": true,
                    "feed": {"sources": [{"provider": "google", "include": ["gemini-"]}]},
                    "models": [{"id": "gemini-3.1-pro-preview", "ref": "google/gemini-3.1-pro-preview",
                                "name": "Gemini 3.1 Pro Preview", "shortName": "3.1 Pro Preview",
                                "family": "Pro", "provider": "google"}]
                },
                {"id": "pi", "name": "Pi", "brand": "pi", "families": ["pi"], "modelSource": "probe", "models": []}
            ],
            "models": {"google/gemini-3.1-pro-preview": {"name": "Gemini 3.1 Pro Preview", "releaseDate": "2026-02-19"}},
            "providers": {"google": {"name": "Google"}}
        }))
        .unwrap(),
    )
    .unwrap()
}

fn ids(catalog: &Catalog, harness: &str) -> Vec<String> {
    let entry = catalog.harnesses.iter().find(|h| h.id == harness).unwrap();
    entry.models.iter().map(|m| m.id.clone()).collect()
}

/// The live models backend's kill switch: a row marked `disabled` leaves the catalog in use.
#[test]
fn a_disabled_model_never_shows() {
    let service = CatalogService::with_bundled(base());
    let dir = tempfile::tempdir().unwrap();
    service.attach(dir.path().to_path_buf(), None);
    let mut newer = base();
    newer.generated_at = "2026-11-19T00:00:00.000Z".into();
    let mut neon = newer.harnesses[0].models[0].clone();
    neon.id = "gemini-4-neon".into();
    neon.reference = Some("google/gemini-4-neon".into());
    neon.name = "Gemini 4 Neon".into();
    neon.short_name = "4 Neon".into();
    neon.status = Some("disabled".into());
    let mut flash = neon.clone();
    flash.id = "gemini-4-flash".into();
    flash.reference = Some("google/gemini-4-flash".into());
    flash.name = "Gemini 4 Flash".into();
    flash.short_name = "4 Flash".into();
    flash.status = None;
    newer.harnesses[0].models.insert(0, neon);
    newer.harnesses[0].models.insert(1, flash);
    newer.harnesses[0].models[2].status = Some("disabled".into());
    service.accept(&serde_json::to_vec(&newer).unwrap(), Some("\"c2\"".into())).unwrap();
    let current = service.current();
    assert_eq!(ids(&current, "gemini"), ["gemini-4-flash"], "both disabled rows are gone");
    assert_eq!(current.harnesses[0].disabled, ["gemini-4-neon", "gemini-3.1-pro-preview"]);
    assert_eq!(current.harnesses[0].default_model, None, "a disabled default is cleared");
    let wire = serde_json::to_value(&*current).unwrap();
    assert!(wire["harnesses"][0].get("disabled").is_none(), "the id list stays off the wire");
    schema::parse(&serde_json::to_vec(&wire).unwrap()).expect("the catalog in use stays valid");
}

#[test]
fn the_catalog_is_read_from_the_live_models_backend_then_cmux_com() {
    use crate::catalog::fetch::{CATALOG_URL, FALLBACK_CATALOG_URL, catalog_urls};
    assert_eq!(CATALOG_URL, "https://cloud-api.cmux.dev/v1/models/catalog");
    assert_eq!(catalog_urls(false, None), [CATALOG_URL, FALLBACK_CATALOG_URL]);
    assert_eq!(
        catalog_urls(false, Some("https://example.test/c")),
        [CATALOG_URL, FALLBACK_CATALOG_URL],
        "a release build ignores the override"
    );
    assert_eq!(catalog_urls(true, Some("https://example.test/c")), ["https://example.test/c"]);
    assert_eq!(
        catalog_urls(true, Some("http://example.test/c")),
        [CATALOG_URL, FALLBACK_CATALOG_URL]
    );
}

#[test]
fn the_daemon_checks_every_hour() {
    assert_eq!(REFRESH_EVERY, std::time::Duration::from_secs(60 * 60));
}

#[test]
fn specialized_subline_variants_are_dropped_from_catalog_harnesses_but_keep_metadata() {
    let catalog = schema::parse(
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
                    {"id": "model-1-a-specialized", "ref": "provider/model-1-a-specialized", "name": "Model 1 A Specialized", "shortName": "Model 1 A Specialized", "family": "A"},
                    {"id": "model-2-a-specialized", "ref": "provider/model-2-a-specialized", "name": "Model 2 A Specialized", "shortName": "Model 2 A Specialized", "family": "A"},
                    {"id": "model-2-a", "ref": "provider/model-2-a", "name": "Model 2 A", "shortName": "Model 2 A", "family": "A"},
                    {"id": "model-1-a", "ref": "provider/model-1-a", "name": "Model 1 A", "shortName": "Model 1 A", "family": "A"},
                    {"id": "model-2-b-specialized", "ref": "provider/model-2-b-specialized", "name": "Model 2 B Specialized", "shortName": "Model 2 B Specialized", "family": "B"},
                    {"id": "model-2-b", "ref": "provider/model-2-b", "name": "Model 2 B", "shortName": "Model 2 B", "family": "B"},
                    {"id": "model-a-5-2", "ref": "provider/model-a-5-2", "name": "Model A 5.2", "shortName": "Model A 5.2", "family": "A"},
                    {"id": "model-a-5", "ref": "provider/model-a-5", "name": "Model A 5", "shortName": "Model A 5", "family": "A"}
                ]
            }],
            "models": {
                "provider/model-1-a-specialized": {"name": "Model 1 A Specialized", "family": "model-a", "releaseDate": "2026-11-24"},
                "provider/model-2-a-specialized": {"name": "Model 2 A Specialized", "family": "model-a", "releaseDate": "2026-11-24"},
                "provider/model-2-a": {"name": "Model 2 A", "family": "model-a", "releaseDate": "2026-11-17"},
                "provider/model-1-a": {"name": "Model 1 A", "family": "model-a", "releaseDate": "2026-09-29"},
                "provider/model-2-b-specialized": {"name": "Model 2 B Specialized", "family": "model-b", "releaseDate": "2026-11-24"},
                "provider/model-2-b": {"name": "Model 2 B", "family": "model-b", "releaseDate": "2026-11-17"},
                "provider/model-a-5-2": {"name": "Model A 5.2", "family": "model-a", "releaseDate": "2026-11-09"},
                "provider/model-a-5": {"name": "Model A 5", "family": "model-a", "releaseDate": "2026-06-07"}
            },
            "providers": {"provider": {"name": "Provider"}}
        }))
        .unwrap(),
    )
    .unwrap();
    let svc = CatalogService::with_bundled(catalog);
    let current = svc.current();
    let codex = current.harnesses.iter().find(|h| h.id == "codex").unwrap();
    let ids: Vec<&str> = codex.models.iter().map(|m| m.id.as_str()).collect();
    assert_eq!(ids, ["model-2-a", "model-1-a", "model-2-b", "model-a-5-2", "model-a-5"]);
    assert!(codex.disabled.is_empty(), "variants are omitted from fallback, not disabled");
    assert!(current.models.contains_key("provider/model-2-a-specialized"));
}
