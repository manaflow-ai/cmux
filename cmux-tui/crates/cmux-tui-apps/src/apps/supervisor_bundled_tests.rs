use super::*;

/// Gate for the switch to the daemon supervisor: every bundled first-party
/// app (`first-party-apps/<name>/BUNDLED`) loads through the supervisor's
/// loader and the manifest v2 validator, preferring `cmux-app.v2.json`, and
/// is installed by default. No first-party app may vanish at the switch.
#[test]
fn every_bundled_first_party_app_loads_and_is_installed_by_default() {
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../first-party-apps");
    let mut bundled: Vec<(String, PathBuf)> = std::fs::read_dir(&tree)
        .expect("first-party-apps")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|dir| dir.join("BUNDLED").is_file())
        .map(|dir| {
            let file = super::super::catalog::manifest_file(&dir, true);
            let manifest: Value =
                serde_json::from_str(&std::fs::read_to_string(dir.join(file)).expect("manifest"))
                    .expect("json");
            (manifest["id"].as_str().unwrap_or_default().to_string(), dir)
        })
        .collect();
    bundled.sort();
    assert!(!bundled.is_empty(), "no bundled first-party app found in {}", tree.display());
    let root = temp_dir();
    let supervisor = Supervisor::new(
        Config {
            state_dir: Some(root.0.join("state")),
            host_binary: None,
            host_args: Vec::new(),
            server_dir: None,
            sources: Sources {
                first_party: Some(tree.clone()),
                bundled: vec![],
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
    );
    let catalog = super::super::catalog::load(&Sources {
        first_party: Some(tree),
        bundled: vec![],
        extra: vec![],
        local: None,
        customize: None,
        setups: None,
        saved_prompts: None,
        defaults: None,
    });
    let list = supervisor.list();
    for (id, dir) in bundled {
        let why = catalog.rejected.iter().find(|(d, _)| *d == dir).map(|(_, issue)| issue.clone());
        assert!(
            catalog.packages.contains_key(&id),
            "{id} ({}) does not load: {why:?}",
            dir.display()
        );
        let entry = app_entry(&list, &id);
        assert_eq!(
            (entry["installed"].clone(), entry["source"].clone()),
            (json!(true), json!("default")),
            "{id}"
        );
    }
}

#[test]
fn native_pane_apps_install_and_list_but_never_spawn_a_host() {
    // A v2-only package (no cmux-app.json) whose only implementation is a
    // native pane and that has no runtime.main, like first-party Home.
    let root = temp_dir();
    let app = root.0.join("bundled/native");
    std::fs::create_dir_all(&app).unwrap();
    let manifest = json!({
        "manifestVersion": 2, "id": "cmux/native", "name": "Native", "version": "1.0.0",
        "description": "d", "engines": { "cmux": "^2.0" },
        "repository": "https://github.com/manaflow-ai/cmux",
        "implements": { "cmux.pane/1": { "native": "home", "title": "Native" } }
    });
    std::fs::write(app.join("cmux-app.v2.json"), manifest.to_string()).unwrap();
    let f = fixture_with(&["cmux/native"], Duration::from_secs(60), root);
    let entry = app_entry(&f.supervisor.list(), "cmux/native");
    assert_eq!(
        (entry["installed"].clone(), entry["source"].clone()),
        (json!(true), json!("default"))
    );
    let refused =
        f.supervisor.mount(CLIENT, "n1", "cmux/native", "cmux.pane/1", json!({})).unwrap_err();
    assert_eq!(refused.code, "apps.interface");
    let (tx, rx) = channel();
    f.supervisor.run(
        run_request("cmux/native", "native.open", None, Origin::User, None),
        Box::new(move |r| tx.send(r).unwrap()),
    );
    assert_eq!(
        rx.recv_timeout(Duration::from_secs(10)).unwrap().unwrap_err().code,
        "apps.op.unknown"
    );
    assert!(
        f.events.try_iter().all(|e| e["event"] != "apps-host"),
        "a native-pane app never starts a host"
    );
}

/// The App Store's Auto cleanup (`first-party-apps/worktree-cleanup`, the shipped manifest): a
/// first-party entry whose enabled switch is the cmux setting `worktrees.autoCleanup`, which
/// acpmux reads before each automatic pass. It lists on by default (acpmux's default), the
/// person's switch writes the setting, an agent's is refused, and an edit of the setting made
/// elsewhere shows in the store; a switch that leaves the install record as it was still tells
/// every page to read the entry again.
#[test]
fn the_auto_cleanup_entry_switches_its_cmux_setting() {
    const ID: &str = "cmux/worktree-cleanup";
    const KEY: &str = "worktrees.autoCleanup";
    let root = temp_dir();
    let app = root.0.join("bundled/worktree-cleanup");
    std::fs::create_dir_all(&app).unwrap();
    let shipped = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../first-party-apps/worktree-cleanup/cmux-app.v2.json");
    std::fs::copy(shipped, app.join("cmux-app.v2.json")).unwrap();
    let f = fixture_with(&[ID], Duration::from_secs(60), root);
    let row = |f: &Fixture| {
        let list =
            f.supervisor.store_call(CLIENT, "apps.catalog.list", json!({}), Origin::User).unwrap();
        list["listings"].as_array().unwrap().iter().find(|l| l["app"] == ID).cloned().unwrap()
    };
    let installed = |f: &Fixture| {
        let list = f
            .supervisor
            .store_call(CLIENT, "apps.installed.list", json!({}), Origin::User)
            .unwrap();
        list["apps"].as_array().unwrap().iter().find(|a| a["app"] == ID).cloned().unwrap()
    };
    let set = |f: &Fixture, key: &str, on: bool, origin: Origin| {
        f.supervisor.store_call(
            CLIENT,
            "apps.set",
            json!({ "app": ID, "enabled": on, "idempotency_key": key }),
            origin,
        )
    };
    let first = row(&f);
    assert_eq!(first["name"], "Auto cleanup");
    assert_eq!(first["hide_only"], json!(true));
    assert_eq!(first["install"]["enabled"], json!(true), "on by default, as acpmux reads it");

    let refused = set(&f, "k0", false, Origin::Script).unwrap_err();
    assert_eq!(refused.code, "apps.origin", "an agent never turns cleanup off");
    assert!(f.router.settings.lock().unwrap().get(KEY).is_none());

    let answer = set(&f, "k1", false, Origin::User).unwrap();
    assert_eq!(answer["app"]["state"]["enabled"], json!(false));
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(false)));
    assert_eq!(row(&f)["install"]["enabled"], json!(false));
    assert_eq!(installed(&f)["state"]["enabled"], json!(false));

    // `cmux-next.json` edited by hand (or the Settings page): the store follows the setting.
    f.router.settings.lock().unwrap().insert(KEY.into(), json!(true));
    assert_eq!(row(&f)["install"]["enabled"], json!(true));
    assert_eq!(installed(&f)["state"]["enabled"], json!(true));

    // Off again: the install record already says off, so only the entry's own event refreshes
    // the page.
    while f.events.try_recv().is_ok() {}
    set(&f, "k2", false, Origin::User).unwrap();
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(false)));
    f.wait("the entry's apps-changed", |e| {
        e["event"] == "apps-changed" && e["app"] == ID && e["transaction"] == "k2"
    });

    // A delayed retry of an older switch must not undo the person's newer choice.
    set(&f, "k3", true, Origin::User).unwrap();
    set(&f, "k4", false, Origin::User).unwrap();
    let replay = set(&f, "k3", true, Origin::User).unwrap();
    assert_eq!(replay["app"]["state"]["enabled"], json!(false));
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(false)));
    assert_eq!(row(&f)["install"]["enabled"], json!(false));

    // Settings edits outside the App Store also survive retries of committed switches.
    f.router.settings.lock().unwrap().insert(KEY.into(), json!(true));
    let replay = set(&f, "k4", false, Origin::User).unwrap();
    assert_eq!(replay["app"]["state"]["enabled"], json!(true));
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(true)));

    // A settings refusal must not consume the key: after it clears the same request can act.
    *f.router.refuse_setting_write.lock().unwrap() = true;
    let refused = set(&f, "k5", false, Origin::User).unwrap_err();
    assert_eq!(refused.code, "apps.setting");
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(true)));
    *f.router.refuse_setting_write.lock().unwrap() = false;
    let retried = set(&f, "k5", false, Origin::User).unwrap();
    assert_eq!(retried["app"]["state"]["enabled"], json!(false));
    assert_eq!(f.router.settings.lock().unwrap().get(KEY), Some(&json!(false)));
}

#[test]
fn apps_list_shows_scope_classes_and_elevated_grants_need_the_user() {
    let root = temp_dir();
    let bundled = root.0.join("bundled");
    write_app(&bundled, "term", "cmux/term", json!({ "workspace:read": "r" }));
    let path = bundled.join("term/cmux-app.json");
    let mut manifest: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    manifest["optionalScopes"] = json!({ "terminal:backend": "Run terminals for you." });
    std::fs::write(&path, manifest.to_string()).unwrap();
    let f = fixture_with(&[], Duration::from_secs(60), root);
    let entry = app_entry(&f.supervisor.list(), "cmux/term");
    assert_eq!(
        entry["scope_classes"],
        json!({ "workspace:read": "standard", "terminal:backend": "elevated" })
    );
    f.install("cmux/term");
    let installed = app_entry(&f.supervisor.list(), "cmux/term");
    assert_eq!(installed["grants"], json!(["workspace:read"]), "never granted at install");
    let refused = f
        .set("cli", "cmux/term", Origin::Cli, |o| o.grant = Some(("terminal:backend".into(), true)))
        .unwrap_err();
    assert_eq!(refused.code, "apps.scope_elevated");
    f.set("user", "cmux/term", Origin::User, |o| o.grant = Some(("terminal:backend".into(), true)))
        .unwrap();
    let granted = app_entry(&f.supervisor.list(), "cmux/term");
    assert_eq!(granted["grants"], json!(["terminal:backend", "workspace:read"]));
}
