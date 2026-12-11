//! Supervisor tests of the store's shelves (`apps.catalog.sections`) and
//! release notes (`versions` and `whats_new` on `apps.catalog.get`,
//! `store_sections.rs`) over a first-party directory.

use super::*;

/// A store app in `root`: manifest v2 with `categories`, and its What's New
/// file when `whats_new` is not null.
fn write_store_app(root: &Path, id: &str, name: &str, categories: Value, whats_new: Value) {
    let dir = root.join(id.split('/').nth(1).unwrap());
    std::fs::create_dir_all(dir.join("catalog")).unwrap();
    let manifest = json!({
        "manifestVersion": 2, "id": id, "name": name, "version": "1.0.0", "description": "d",
        "engines": { "cmux": "^2.0" }, "repository": "https://github.com/manaflow-ai/cmux",
        "categories": categories, "files": ["catalog/"],
    });
    std::fs::write(dir.join("cmux-app.v2.json"), manifest.to_string()).unwrap();
    if !whats_new.is_null() {
        std::fs::write(dir.join("catalog/whats-new.json"), whats_new.to_string()).unwrap();
    }
}

fn store_supervisor(root: &TempDir) -> Arc<Supervisor> {
    let first_party = root.0.join("first-party");
    let news = |version: &str, date_ms: i64| {
        json!({
            "version": version,
            "items": [{ "title": "Machines start faster", "pr": 44513 }],
            "versions": [
                { "version": version, "commit": "c2", "date_ms": date_ms },
                { "version": "0.9.0", "commit": "c1", "date_ms": 1000 },
            ],
        })
    };
    write_store_app(
        &first_party,
        "cmux/notes",
        "Notes",
        json!(["productivity"]),
        news("1.0.0", 3000),
    );
    write_store_app(
        &first_party,
        "cmux/dev",
        "Dev",
        json!(["developer-tools"]),
        // Written for an older version: stale, so not this version's news.
        news("0.9.0", 9000),
    );
    write_store_app(
        &first_party,
        "cmux/cloud",
        "Cloud",
        json!(["cloud", "developer-tools"]),
        news("1.0.0", 2000),
    );
    write_store_app(&first_party, "cmux/inbox", "Inbox", json!(["productivity"]), Value::Null);
    Supervisor::new(
        Config {
            state_dir: Some(root.0.join("state")),
            host_binary: None,
            host_args: Vec::new(),
            server_dir: None,
            sources: Sources {
                first_party: Some(first_party),
                // An SDK example is not on the store shelf.
                bundled: vec![root.0.join("bundled")],
                extra: vec![],
                local: None,
                customize: None,
                setups: None,
                saved_prompts: None,
                defaults: None,
            },
            idle_stop: Duration::from_secs(60),
            provider_deadline: Duration::from_secs(30),
            provider_user_deadline: Duration::from_secs(600),
            safe_mode_file: None,
            safe_mode_env: false,
        },
        Box::new(Arc::new(FakeRouter::default())),
        Box::new(Arc::new(FakeFetcher::default())),
    )
}

fn sections(supervisor: &Supervisor, args: Value) -> Value {
    supervisor.store_call(CLIENT, "cmux.apps.catalog.sections", args, Origin::Cli).unwrap()
}

fn shelf(answer: &Value) -> Vec<(String, Value, Value)> {
    answer["sections"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| {
            (s["id"].as_str().unwrap().to_string(), s["apps"].clone(), s["next_cursor"].clone())
        })
        .collect()
}

#[test]
fn the_store_shelves_come_in_order_and_page() {
    let root = temp_dir();
    // A sample under another publisher (a `cmux/` bundled package is a
    // first-party STORE app since #47762, `Shelf::of`).
    write_app(&root.0.join("bundled"), "demo", "examples/demo", json!({}));
    let supervisor = store_supervisor(&root);

    let answer = sections(&supervisor, json!({}));
    assert!(answer["revision"].is_u64(), "{answer}");
    let featured = &answer["sections"][0];
    assert_eq!(
        (&featured["kind"], &featured["title_key"]),
        (&json!("featured"), &json!("apps.store.section.featured"))
    );
    let category = &answer["sections"][2];
    assert_eq!(
        (&category["kind"], &category["category"], &category["title_key"]),
        (&json!("category"), &json!("cloud"), &json!("apps.store.category.cloud"))
    );
    // Cloud first, then by name; recent by the current
    // version's date (a stale or missing file has none); one section per
    // category. The SDK example is on no shelf.
    let row = |id: &str, apps: Value| (id.to_string(), apps, Value::Null);
    assert_eq!(
        shelf(&answer),
        [
            row("featured", json!(["cmux/cloud", "cmux/dev", "cmux/inbox", "cmux/notes"])),
            row("recent", json!(["cmux/notes", "cmux/cloud"])),
            row("category:cloud", json!(["cmux/cloud"])),
            row("category:developer-tools", json!(["cmux/cloud", "cmux/dev"])),
            row("category:productivity", json!(["cmux/inbox", "cmux/notes"])),
        ]
    );

    // Paging: each section's first page names its next cursor; a section
    // and its cursor answer only that section's next page.
    let first = sections(&supervisor, json!({ "limit": 3 }));
    assert_eq!(first["sections"][0]["apps"], json!(["cmux/cloud", "cmux/dev", "cmux/inbox"]));
    assert_eq!(first["sections"][0]["next_cursor"], json!("3"));
    assert_eq!(first["sections"][1]["next_cursor"], Value::Null);
    let next = sections(&supervisor, json!({ "section": "featured", "cursor": "3", "limit": 3 }));
    assert_eq!(shelf(&next), [row("featured", json!(["cmux/notes"]))]);

    for (args, code) in [
        (json!({ "cursor": "3" }), "bad-request"),
        (json!({ "section": "featured", "cursor": "x" }), "bad-request"),
        (json!({ "section": "charts" }), "apps.section.unknown"),
        (json!({ "shelf": "store" }), "bad-request"),
    ] {
        let refused = supervisor
            .store_call(CLIENT, "apps.catalog.sections", args.clone(), Origin::Cli)
            .unwrap_err();
        assert_eq!(refused.code, code, "{args}");
    }
}

#[test]
fn a_listing_answers_its_versions_and_whats_new() {
    let root = temp_dir();
    let supervisor = store_supervisor(&root);
    let get = |app: &str| {
        supervisor
            .store_call(CLIENT, "apps.catalog.get", json!({ "app": app }), Origin::Cli)
            .unwrap()
    };

    let cloud = get("cmux/cloud");
    assert_eq!(
        cloud["whats_new"],
        json!({ "version": "1.0.0", "items": [{ "title": "Machines start faster", "pr": 44513 }] })
    );
    assert_eq!(
        cloud["versions"],
        json!([
            { "version": "1.0.0", "commit": "c2", "date_ms": 2000 },
            { "version": "0.9.0", "commit": "c1", "date_ms": 1000 },
        ])
    );

    // No file, or one written for another version: the one current version
    // and no What's New.
    for app in ["cmux/inbox", "cmux/dev"] {
        let detail = get(app);
        assert_eq!(detail["versions"], json!([{ "version": "1.0.0" }]), "{app}: {detail}");
        assert!(detail.get("whats_new").is_none(), "{app}: {detail}");
    }
}

/// The shipped first-party tree: Cloud leads the store, and
/// each listing's versions start at its manifest's version.
#[test]
fn the_shipped_store_features_cloud_first() {
    let tree = Path::new(
        std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR").leak(),
    )
    .join("../../../first-party-apps");
    let root = temp_dir();
    let supervisor = Supervisor::new(
        Config {
            state_dir: Some(root.0.join("state")),
            host_binary: None,
            host_args: Vec::new(),
            server_dir: None,
            sources: Sources { first_party: Some(tree), ..Sources::default() },
            idle_stop: Duration::from_secs(60),
            provider_deadline: Duration::from_secs(30),
            provider_user_deadline: Duration::from_secs(600),
            safe_mode_file: None,
            safe_mode_env: false,
        },
        Box::new(Arc::new(FakeRouter::default())),
        Box::new(Arc::new(FakeFetcher::default())),
    );
    let answer = sections(&supervisor, json!({}));
    let featured = answer["sections"][0]["apps"].as_array().unwrap();
    assert_eq!(featured[..1], [json!("cmux/cloud")], "{answer}");
    let app = "cmux/cloud";
    let detail = supervisor
        .store_call(CLIENT, "apps.catalog.get", json!({ "app": app }), Origin::Cli)
        .unwrap();
    assert_eq!(detail["versions"][0]["version"], detail["version"], "{app}: {detail}");
}

/// `apps.catalog.get` for `app`: what its consent card shows.
fn card(f: &Fixture, app: &str) -> Value {
    f.supervisor.store_call(CLIENT, "apps.catalog.get", json!({ "app": app }), Origin::Cli).unwrap()
}

/// The person's Install on `card`: `apps.install` with the card's `scopes_digest`, as the native
/// sheet and the App Store page send it.
fn install_from_card(f: &Fixture, app: &str, card: &Value) -> Result<Value, crate::apps::ApiError> {
    let args = json!({ "app": app, "idempotency_key": format!("card-{app}"), "scopes_digest": card["scopes_digest"] });
    f.supervisor.store_call(CLIENT, "apps.install", args, Origin::User)
}

/// The consent card lists a scope only when the install grants it: each `apps.catalog.get` scope
/// row says so (`granted_on_install`, the mirror's own rule), and a confirmed install of a local
/// app (`cmux ext dev`) grants exactly those (base red: it granted the read scopes only, so the
/// card named `effect:write` and the app never held it).
#[test]
fn a_local_apps_card_rows_say_what_its_install_grants_and_the_install_grants_them() {
    let f = fixture();
    let scopes = json!({ "workspace:read": "r", "effect:write": "e", "fs:write": "f" });
    write_app(&f.state.join("apps/local"), "maker", "local/maker", scopes);
    f.supervisor.reload_local_apps(&Default::default());
    let detail = card(&f, "local/maker");
    let rows: std::collections::BTreeMap<String, Value> = detail["scopes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| (row["scope"].as_str().unwrap().to_owned(), row["granted_on_install"].clone()))
        .collect();
    assert_eq!(
        json!(rows),
        json!({ "effect:write": true, "fs:write": false, "workspace:read": true }),
        "fs:write is restricted: an unverified app never holds it, so the card must not list it"
    );
    install_from_card(&f, "local/maker", &detail).unwrap();
    let maker = app_entry(&f.supervisor.list(), "local/maker");
    assert_eq!(maker["grants"], json!(["effect:write", "workspace:read"]), "{maker}");
    assert_eq!(maker["source"], "local");
}

/// A local app's manifest is the maker's file: it may change between the card and the click.
/// The install grants only what the card showed, so a card read before the change installs
/// nothing; the person reads the new card (base red: the install granted the current manifest,
/// with `effect:write` the person never saw).
#[test]
fn an_install_refuses_a_card_the_apps_scopes_changed_since() {
    let f = fixture();
    let local = f.state.join("apps/local");
    write_app(&local, "maker", "local/maker", json!({ "workspace:read": "r" }));
    f.supervisor.reload_local_apps(&Default::default());
    let shown = card(&f, "local/maker");
    assert!(shown["scopes_digest"].as_str().is_some_and(|d| !d.is_empty()), "{shown}");

    write_app(
        &local,
        "maker",
        "local/maker",
        json!({ "workspace:read": "r", "effect:write": "e" }),
    );
    f.supervisor.reload_local_apps(&Default::default());
    let error = install_from_card(&f, "local/maker", &shown).unwrap_err();
    assert_eq!(error.code, "apps.scopes_changed", "{error:?}");
    assert_ne!(
        app_entry(&f.supervisor.list(), "local/maker")["installed"],
        true,
        "nothing installed"
    );

    let fresh = card(&f, "local/maker");
    assert_ne!(fresh["scopes_digest"], shown["scopes_digest"]);
    install_from_card(&f, "local/maker", &fresh).unwrap();
    let maker = app_entry(&f.supervisor.list(), "local/maker");
    assert_eq!(maker["grants"], json!(["effect:write", "workspace:read"]), "{maker}");
}

/// A local app installed with no card behind the call (no `scopes_digest`: an older client, a
/// script) gets the tier defaults, never the manifest's write scopes.
#[test]
fn a_local_install_without_its_card_gets_the_tier_defaults() {
    let f = fixture();
    let scopes = json!({ "workspace:read": "r", "effect:write": "e" });
    write_app(&f.state.join("apps/local"), "maker", "local/maker", scopes);
    f.supervisor.reload_local_apps(&Default::default());
    f.install("local/maker");
    let maker = app_entry(&f.supervisor.list(), "local/maker");
    assert_eq!(maker["grants"], json!(["workspace:read"]), "{maker}");
    assert_eq!(maker["sandboxed"], true);
}

/// An App Store package (`CMUX_APPS_DIRS`, tier unverified) installed with
/// one click from its list card: the card sends the `scopes_digest` of the
/// scopes it shows (`apps.catalog.list` rows carry it), so the confirmed
/// install grants its `net:` scope and the app reaches that host at once.
/// An install with no digest gets the tier defaults: read scopes, sandboxed
/// (base red: list rows carried no digest, and a digestless store install
/// got every scope).
#[test]
fn a_store_list_card_install_grants_the_scopes_its_card_listed() {
    let f = fixture();
    let extra = f.state.parent().unwrap().join("extra");
    write_app(
        &extra,
        "weather",
        "acme/weather",
        json!({ "workspace:read": "r", "net:api.example.com": "forecasts" }),
    );
    let path = extra.join("weather/cmux-app.json");
    let mut manifest: Value =
        serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    manifest["repository"] = json!("https://github.com/acme/weather");
    std::fs::write(&path, manifest.to_string()).unwrap();
    f.supervisor.reload_local_apps(&Default::default());
    assert_eq!(app_entry(&f.supervisor.list(), "acme/weather")["tier"], "unverified");
    let list =
        f.supervisor.store_call(CLIENT, "apps.catalog.list", json!({}), Origin::Cli).unwrap();
    let row = list["listings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["app"] == "acme/weather")
        .cloned()
        .unwrap();
    let get = json!({ "app": "acme/weather" });
    let detail = f.supervisor.store_call(CLIENT, "apps.catalog.get", get, Origin::Cli).unwrap();
    assert!(row["scopes_digest"].is_string(), "the list card names the scopes it shows: {row}");
    assert_eq!(
        row["scopes_digest"], detail["scopes_digest"],
        "the list card shows the card's scopes"
    );
    let args = json!({
        "app": "acme/weather", "idempotency_key": "one-click", "scopes_digest": row["scopes_digest"],
    });
    f.supervisor.store_call(CLIENT, "apps.install", args, Origin::User).unwrap();
    let weather = app_entry(&f.supervisor.list(), "acme/weather");
    assert_eq!(weather["grants"], json!(["net:api.example.com", "workspace:read"]), "{weather}");
    assert_eq!(weather["sandboxed"], false, "{weather}");
    f.mount("m1", "acme/weather", "cmux.section/1", json!({}));
    let fetched = f.call("m1", "net.fetch", json!({ "url": "https://api.example.com/x" }), false);
    assert_eq!(fetched["body"]["value"]["body"], "hi", "{fetched}");
}

/// A store app installed with no card digest (an older client, a script) gets the tier
/// defaults: read scopes, sandboxed. No card showed its scopes, so none is granted (base red: a
/// non-local app got every scope it asks for without a card).
#[test]
fn a_store_install_without_a_card_digest_gets_read_scopes_only() {
    let f = fixture();
    let extra = f.state.parent().unwrap().join("extra");
    let scopes = json!({ "workspace:read": "r", "net:api.example.com": "forecasts" });
    write_app(&extra, "weather", "acme/weather", scopes);
    let path = extra.join("weather/cmux-app.json");
    let mut manifest: Value =
        serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    manifest["repository"] = json!("https://github.com/acme/weather");
    std::fs::write(&path, manifest.to_string()).unwrap();
    f.supervisor.reload_local_apps(&Default::default());
    assert_eq!(app_entry(&f.supervisor.list(), "acme/weather")["tier"], "unverified");
    let args = json!({ "app": "acme/weather", "idempotency_key": "no-card" });
    f.supervisor.store_call(CLIENT, "apps.install", args, Origin::User).unwrap();
    let weather = app_entry(&f.supervisor.list(), "acme/weather");
    assert_eq!(weather["source"], "user", "{weather}");
    assert_eq!(weather["grants"], json!(["workspace:read"]), "{weather}");
    assert_eq!(weather["sandboxed"], true, "{weather}");
}

/// Each listing says whether one click installs the app (`one_click`): only when its card grants
/// nothing past the tier defaults. The App Store page shows the native consent sheet otherwise,
/// so a scope past the read scopes is granted only on a sheet that lists it (base red: listings
/// carried no such mark, and the list card's click granted every scope with no sheet).
#[test]
fn a_listing_says_whether_one_click_installs_it() {
    let f = fixture();
    let extra = f.state.parent().unwrap().join("extra");
    write_app(
        &extra,
        "weather",
        "acme/weather",
        json!({ "workspace:read": "r", "net:api.example.com": "n" }),
    );
    write_app(&extra, "reader", "acme/reader", json!({ "workspace:read": "r" }));
    for dir in ["weather", "reader"] {
        let path = extra.join(dir).join("cmux-app.json");
        let mut manifest: Value =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        manifest["repository"] = json!(format!("https://github.com/acme/{dir}"));
        std::fs::write(&path, manifest.to_string()).unwrap();
    }
    f.supervisor.reload_local_apps(&Default::default());
    let list =
        f.supervisor.store_call(CLIENT, "apps.catalog.list", json!({}), Origin::Cli).unwrap();
    let row = |app: &str| {
        list["listings"].as_array().unwrap().iter().find(|row| row["app"] == app).cloned().unwrap()
    };
    assert_eq!(row("acme/weather")["one_click"], false, "{}", row("acme/weather"));
    assert_eq!(row("acme/reader")["one_click"], true, "{}", row("acme/reader"));
    assert_eq!(card(&f, "acme/weather")["one_click"], false, "the detail card says it too");
}
