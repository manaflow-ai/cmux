//! Ported from the app's CloudRuntimeSelectionTests, CloudConfigurationSignedDEVTests and
//! CloudAuthNamespacedAdoptionTests (the configuration parts).

use std::collections::BTreeMap;

use super::*;

fn map(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
}

fn selection(
    name: &str,
    bundle_id: &str,
    namespace: &str,
    legacy: bool,
    storage: Option<&str>,
) -> Selection {
    Selection {
        name: name.to_owned(),
        api_origin: "https://backend.standin.invalid".to_owned(),
        auth_web_origin: "https://signin.standin.invalid".to_owned(),
        stack_origin: "https://stack.standin.invalid".to_owned(),
        stack_project_id: "staging-project".to_owned(),
        stack_client_key: "staging-key".to_owned(),
        bundle_id: bundle_id.to_owned(),
        auth_namespace: namespace.to_owned(),
        auth_storage_namespace: storage.map(str::to_owned),
        legacy_storage: legacy,
    }
}

fn configure(selection: Selection, bundled: &[(&str, &str)], debug: bool) -> Configuration {
    from_selection(&Inputs {
        bundle_id: Some(selection.bundle_id.clone()),
        selection,
        bundled: map(bundled),
        process: map(&[("CMUX_AUTH_CALLBACK_SCHEME", "from-the-shell")]),
        is_debug_build: debug,
    })
}

#[test]
fn the_selection_names_every_origin_and_scopes_auth() {
    let selected = selection("staging", NEXT_DEV_BUNDLE_ID, "staging-2", false, None);
    let config = configure(
        selected.clone(),
        &[
            ("CMUX_AUTH_CALLBACK_SCHEME", "cmux-test-callback"),
            ("CMUX_STACK_PROJECT_ID", "wrong-project"),
        ],
        true,
    );
    assert_eq!(config.backend, Backend::Development(selected.api_origin.clone()));
    assert_eq!(config.api_base_url, selected.api_origin);
    assert_eq!(config.auth_web_origin, selected.auth_web_origin);
    assert_eq!(config.stack_base_url, selected.stack_origin);
    assert_eq!(config.stack_project_id, "staging-project");
    assert_eq!(config.stack_publishable_client_key, "staging-key");
    // The bundle's value wins over the shell's.
    assert_eq!(config.callback_scheme, "cmux-test-callback");
    assert!(!config.is_production_auth);
    assert_eq!(config.storage.keychain_service, "com.cmuxterm.app.debug.next.auth.staging-2");
    assert_eq!(config.storage.credentials_subpath.last().map(String::as_str), Some("staging-2"));
    assert_eq!(config.storage.defaults_key_suffix.as_deref(), Some("staging-2"));
    assert_eq!(config.namespaced_legacy_store, None);
    // Another backend's namespace is another store.
    let other = configure(
        selection("staging", NEXT_DEV_BUNDLE_ID, "other-backend", false, None),
        &[],
        false,
    );
    assert_ne!(other.storage, config.storage);
    // A selected local backend is available: development, not local-only.
    let mut local = selection("local", NEXT_DEV_BUNDLE_ID, "staging-2", false, None);
    local.api_origin = "http://localhost:8787".to_owned();
    assert_eq!(
        configure(local, &[], false).backend,
        Backend::Development("http://localhost:8787".to_owned())
    );
}

#[test]
fn only_known_untouched_defaults_keep_their_old_locations() {
    let production = configure(
        selection("prod", "com.cmuxterm.app.nightly.cmux-next", "backend-0", true, None),
        &[],
        false,
    );
    assert_eq!(production.backend, Backend::Production);
    assert!(production.is_production_auth);
    assert_eq!(production.storage.keychain_service, "com.cmuxterm.app.nightly.cmux-next.auth");
    assert_eq!(
        production.storage.credentials_subpath,
        ["Library", "Application Support", "cmux", "com.cmuxterm.app.nightly.cmux-next"]
    );
    assert_eq!(production.storage.defaults_key_suffix, None);
    // A legacy default adopts, once, a session from the namespaced store its update used.
    let legacy = production.namespaced_legacy_store.expect("legacy store");
    assert_eq!(legacy.keychain_service, "com.cmuxterm.app.nightly.cmux-next.auth.backend-0");
    assert_eq!(legacy.credentials_subpath.last().map(String::as_str), Some("backend-0"));
    // Scoped stores are NEXT's own, under `cmux-next`; the unscoped one above is shared with
    // classic cmux of the same bundle id and stays in classic's folder.
    assert_eq!(
        legacy.credentials_subpath,
        [
            "Library",
            "Application Support",
            "cmux-next",
            "com.cmuxterm.app.nightly.cmux-next",
            "backend-0"
        ]
    );

    let signed_dev = configure(
        selection(
            "dev",
            NEXT_DEV_BUNDLE_ID,
            "backend-0",
            true,
            Some("development-project-fixture"),
        ),
        &[],
        false,
    );
    assert_eq!(
        signed_dev.storage.keychain_service,
        "com.cmuxterm.app.debug.next.auth.development-project-fixture"
    );
    assert_eq!(
        signed_dev.storage.defaults_key_suffix.as_deref(),
        Some("development-project-fixture")
    );
    assert_eq!(signed_dev.namespaced_legacy_store, None);
    assert_eq!(signed_dev.storage.credentials_subpath[2], "cmux-next");
    let switched =
        configure(selection("dev", NEXT_DEV_BUNDLE_ID, "backend-1", false, Some("x")), &[], false);
    assert_eq!(switched.storage.keychain_service, "com.cmuxterm.app.debug.next.auth.backend-1");
}

#[test]
fn the_placeholder_never_restores_a_real_bundles_credentials() {
    let names = storage_names(Some(UNAVAILABLE_BUNDLE_ID), None);
    assert_eq!(
        names.keychain_service,
        "com.cmuxterm.app.cloud-unavailable.auth.bootstrap-unavailable"
    );
    assert_eq!(
        names.credentials_subpath[3..],
        ["com.cmuxterm.app.cloud-unavailable", "bootstrap-unavailable"]
    );
    assert_eq!(names.defaults_key_suffix.as_deref(), Some("bootstrap-unavailable"));
    assert_eq!(storage_names(None, None).keychain_service, "com.cmuxterm.app.auth");
    assert_eq!(storage_names(Some(""), None).credentials_subpath[3], "cmux");
}

#[test]
fn the_callback_scheme_follows_the_build() {
    let scheme = |bundle: &str, bundled: &[(&str, &str)], debug: bool| {
        let mut config = from_selection(&Inputs {
            bundle_id: Some(bundle.to_owned()),
            selection: selection("dev", bundle, "n", true, None),
            bundled: map(bundled),
            process: BTreeMap::new(),
            is_debug_build: debug,
        });
        std::mem::take(&mut config.callback_scheme)
    };
    assert_eq!(scheme(NEXT_DEV_BUNDLE_ID, &[], false), "cmux-next-dev");
    assert_eq!(scheme(NEXT_DEV_BUNDLE_ID, &[], true), "cmux-next-dev");
    assert_eq!(
        scheme("com.cmuxterm.app.debug.x", &[("CMUX_TAG", "My_Tag!!2")], true),
        "cmux-dev-my-tag-2"
    );
    assert_eq!(scheme("com.cmuxterm.app.debug.x", &[("CMUX_TAG", "---")], true), "cmux-dev");
    assert_eq!(scheme("com.cmuxterm.app.nightly", &[], false), "cmux-nightly");
    assert_eq!(scheme("com.cmuxterm.app.rc", &[], false), "cmux-rc");
    assert_eq!(scheme(NEXT_STABLE_BUNDLE_ID, &[], false), "cmux-next-stable");
    assert_eq!(scheme("com.cmuxterm.app", &[], false), "cmux");
    // A tagged dev build in the Release configuration registers its own scheme, so it signs in through it.
    let tagged = [("CMUX_AUTH_CALLBACK_SCHEME", "cmux-dev-x")];
    assert_eq!(scheme("com.cmuxterm.app.debug.x", &tagged, false), "cmux-dev-x");
    // It takes only its bundle's scheme, never the launching shell's.
    let inherited =
        configure(selection("dev", "com.cmuxterm.app.debug.x", "n", true, None), &[], false);
    assert_eq!(inherited.callback_scheme, "cmux");
    // A valid inherited callback scheme is still ignored by shipped channels.
    assert_eq!(
        scheme("com.cmuxterm.app.nightly", &[("CMUX_AUTH_CALLBACK_SCHEME", "cmux-dev")], false),
        "cmux-nightly"
    );
    assert_eq!(
        scheme("com.cmuxterm.app.rc", &[("CMUX_AUTH_CALLBACK_SCHEME", "cmux-dev")], false),
        "cmux-rc"
    );
    assert_eq!(
        scheme(NEXT_STABLE_BUNDLE_ID, &[("CMUX_AUTH_CALLBACK_SCHEME", "cmux-dev")], false),
        "cmux-next-stable"
    );
    assert_eq!(
        scheme("com.cmuxterm.app", &[("CMUX_AUTH_CALLBACK_SCHEME", "cmux-dev")], false),
        "cmux"
    );
    // A scheme that cannot form a URL is ignored.
    assert_eq!(
        scheme("com.cmuxterm.app", &[("CMUX_AUTH_CALLBACK_SCHEME", "1 bad")], false),
        "cmux"
    );
}

/// No build takes a running NIGHTLY's session: signed NEXT DEV (`com.cmuxterm.app.debug.next`) is a DEV build
/// with a build space of its own and signs in on its own (its file store, seeded by
/// `scripts/cmux-next/dev-signin-token.py`), on staging and on production alike.
#[test]
fn no_build_adopts_nightlys_session() {
    for (name, bundle_id, debug) in [
        ("prod", NEXT_DEV_BUNDLE_ID, false),
        ("dev", NEXT_DEV_BUNDLE_ID, false),
        ("prod", NEXT_DEV_BUNDLE_ID, true),
        ("prod", NIGHTLY_BUNDLE_ID, false),
    ] {
        let made = serde_json::to_value(configure(
            selection(name, bundle_id, "n", true, None),
            &[],
            debug,
        ))
        .expect("a configuration serializes");
        assert_ne!(
            made.get("adoptsNightlySession"),
            Some(&serde_json::Value::Bool(true)),
            "{bundle_id} on {name} (debug {debug}) adopts NIGHTLY's session"
        );
    }
}

#[test]
fn team_signed_production_channels_share_one_session_item() {
    for bundle_id in [RELEASE_BUNDLE_ID, NIGHTLY_BUNDLE_ID, RC_BUNDLE_ID] {
        let shared = configure(selection("prod", bundle_id, "n", true, None), &[], false)
            .shared_session
            .unwrap_or_else(|| panic!("{bundle_id} shares"));
        // One item for every channel: named by the Stack project, never by the bundle.
        assert_eq!(shared.keychain_service, "com.cmuxterm.app.shared.auth.staging-project");
        assert_eq!(shared.access_group, "7WLXT3NR37.com.cmuxterm.app.shared");
    }
}

fn configure_with_process(selection: Selection, process: &[(&str, &str)]) -> Configuration {
    from_selection(&Inputs {
        bundle_id: Some(selection.bundle_id.clone()),
        selection,
        bundled: map(&[]),
        process: map(process),
        is_debug_build: false,
    })
}

#[test]
fn a_launch_with_its_own_state_root_shares_no_session() {
    // #50830: the root gives the launch its own state and sign-in, so it never imports (or writes)
    // the item another build signed in to (#46910).
    for bundle_id in [RELEASE_BUNDLE_ID, NIGHTLY_BUNDLE_ID, RC_BUNDLE_ID] {
        let rooted = configure_with_process(
            selection("prod", bundle_id, "n", true, None),
            &[("CMUX_NEXT_STATE_ROOT", "/tmp/cmux-probe/run-1/")],
        );
        assert_eq!(rooted.shared_session, None, "{bundle_id} with a state root");
    }
    // No root, or a value that is no absolute path (state_root ignores it): sharing is unchanged.
    for process in
        [&[][..], &[("CMUX_NEXT_STATE_ROOT", "  ")][..], &[("CMUX_NEXT_STATE_ROOT", "rel/dir")][..]]
    {
        let shared =
            configure_with_process(selection("prod", NIGHTLY_BUNDLE_ID, "n", true, None), process)
                .shared_session;
        assert!(shared.is_some(), "{process:?}");
    }
}

#[test]
fn the_state_root_test_matches_the_environment_crate() {
    assert_eq!(STATE_ROOT_ENV, cmux_cloud_environment::STATE_ROOT_ENV);
    for value in ["/tmp/run", " /tmp/run/ ", "/", "", "   ", "rel/dir", "~/x", "./x"] {
        assert_eq!(
            has_state_root(&map(&[(STATE_ROOT_ENV, value)])),
            cmux_cloud_environment::state_root(Some(value)).is_some(),
            "{value:?}"
        );
    }
    assert!(!has_state_root(&map(&[])));
}

#[test]
fn no_other_build_shares_the_session_item() {
    // A development backend: its accounts are not production's.
    assert_eq!(
        configure(selection("dev", NIGHTLY_BUNDLE_ID, "n", true, None), &[], false).shared_session,
        None
    );
    // A Debug build, signed ad hoc.
    assert_eq!(
        configure(selection("prod", RELEASE_BUNDLE_ID, "n", true, None), &[], true).shared_session,
        None
    );
    // Signed NEXT DEV, NEXT Stable and tagged builds embed no profile: no access group.
    for bundle_id in [
        NEXT_DEV_BUNDLE_ID,
        "com.cmuxterm.app.nightly.cmux-next-stable",
        "com.cmuxterm.app.debug.feature",
        UNAVAILABLE_BUNDLE_ID,
    ] {
        assert_eq!(
            configure(selection("prod", bundle_id, "n", true, None), &[], false).shared_session,
            None,
            "{bundle_id}"
        );
    }
    // No Stack project: no item to name.
    assert_eq!(shared_session(NIGHTLY_BUNDLE_ID, false, true, ""), None);
}

#[test]
fn the_sign_in_url_nests_the_callback_with_its_state() {
    assert_eq!(
        sign_in_url("http://localhost:4577", "cmux-dev-safauth", Some("state-secret")),
        "http://localhost:4577/handler/native-sign-in?after_auth_return_to=http%3A%2F%2Flocalhost%3A4577%2Fhandler%2Fafter-sign-in%3Fnative_app_return_to%3Dcmux-dev-safauth%253A%252F%252Fauth-callback%253Fcmux_auth_state%253Dstate-secret"
    );
    assert_eq!(
        sign_in_url("https://cmux.com/", "cmux", None),
        "https://cmux.com/handler/native-sign-in?after_auth_return_to=https%3A%2F%2Fcmux.com%2Fhandler%2Fafter-sign-in%3Fnative_app_return_to%3Dcmux%253A%252F%252Fauth-callback"
    );
}

#[test]
fn the_vm_api_follows_the_backend() {
    assert_eq!(vm_api_base_url(&Backend::Production), PRODUCTION_VM_API);
    assert_eq!(vm_api_base_url(&Backend::Development("https://x".to_owned())), STAGING_VM_API);
}

#[test]
fn the_sign_in_screen_names_the_backend() {
    let label = |backend: Backend| {
        let label = backend_label(&backend);
        (label.kind, label.title, label.detail)
    };
    let owned = |kind: &str, title: &str, detail: Option<&str>| {
        (kind.to_owned(), title.to_owned(), detail.map(str::to_owned))
    };
    assert_eq!(label(Backend::Production), owned("production", "cmux.com", None));
    assert_eq!(
        label(Backend::Development("https://dev-abc.cmux.dev".to_owned())),
        owned("development", "Development backend", Some("dev-abc.cmux.dev"))
    );
    assert_eq!(
        label(Backend::Development("https://Backend.Example.dev:3850/api".to_owned())),
        owned("development", "Development backend", Some("backend.example.dev"))
    );
    // A selected local backend is `Development` at a loopback origin: local on the screen.
    assert_eq!(
        label(Backend::Development("http://localhost:3777".to_owned())),
        owned("local", "Local backend", Some("localhost:3777"))
    );
    assert_eq!(
        label(Backend::LocalOnly("http://127.0.0.1".to_owned())),
        owned("local", "Local backend", Some("127.0.0.1"))
    );
    assert_eq!(
        label(Backend::LocalOnly("http://[::1]:9000".to_owned())),
        owned("local", "Local backend", Some("[::1]:9000"))
    );
    // The placeholder's `/dev/null` file URL has no host to name.
    assert_eq!(
        label(Backend::LocalOnly("file:///dev/null".to_owned())),
        owned("local", "Local backend", None)
    );
}

#[test]
fn a_configuration_names_its_backend() {
    let production = configure(selection("prod", NIGHTLY_BUNDLE_ID, "p", true, None), &[], false);
    assert_eq!(backend_label(&production.backend).title, PRODUCTION_BACKEND_TITLE);
    let staging = configure(selection("staging", NEXT_DEV_BUNDLE_ID, "s", false, None), &[], false);
    let label = backend_label(&staging.backend);
    assert_eq!(
        (label.kind.as_str(), label.detail.as_deref()),
        ("development", Some("backend.standin.invalid"))
    );
}

/// The app pinned before cmux#43648 decodes `adoptsNightlySession` as a required `Bool`, so the key stays (false)
/// until no pinned app reads it (docs/ci/app-ffi-release.md, step A).
#[test]
fn the_configuration_still_carries_adopts_nightly_session_for_the_pinned_app() {
    let made = serde_json::to_value(configure(
        selection("prod", NEXT_DEV_BUNDLE_ID, "n", true, None),
        &[],
        false,
    ))
    .expect("a configuration serializes");
    assert_eq!(made.get("adoptsNightlySession"), Some(&serde_json::Value::Bool(false)));
}
