use super::*;

const B: &str = "com.cmux.app";

fn item(service: Option<&str>, account: Option<&str>) -> KeychainLeftover {
    KeychainLeftover { service: service.map(str::to_owned), account: account.map(str::to_owned) }
}

fn delete(service: &str, account: Option<&str>) -> KeychainDelete {
    KeychainDelete { service: service.to_owned(), account: account.map(str::to_owned) }
}

/// Every item the classic App Store build writes, as `ios/` names them.
fn classic_keychain() -> Vec<KeychainLeftover> {
    vec![
        item(Some("com.cmuxterm.app.auth.com.cmux.app"), Some("cmux-auth-access-token")),
        item(Some("com.cmuxterm.app.auth.com.cmux.app"), Some("cmux-auth-refresh-token")),
        item(Some("ai.manaflow.cmux.phone-push.com.cmux.app"), Some("v1")),
        item(Some("ai.manaflow.cmux.phone-push.shared-state"), Some("cmux.activeAccountID.com.cmux.app")),
        item(Some("ai.manaflow.cmux.phone-push.shared-state"), Some("cmux.phone-push.peer.v2.registry")),
        item(Some("com.cmux.app.cmux-iroh-v2.installation"), Some("device-id")),
        item(Some("com.cmux.app.cmux-iroh-v2.endpoint-keys"), Some("0f".repeat(32).as_str())),
        item(Some("com.cmuxterm.deviceRegistry.iosDeviceID.v1.com.cmux.app"), Some("default")),
        item(Some("com.cmuxterm.deviceRegistry.iosDeviceID.v1"), Some("default")),
        item(Some("com.cmuxterm.iroh.endpoint-identity.v1"), Some("identity")),
        item(Some("com.cmuxterm.cloud.wireguard.v1.com.cmux.app"), Some("cloud-device-identity")),
        item(Some("com.cmuxterm.cloud.system-vpn.v1.com.cmux.app"), Some("cloud-system-vpn-6F1C")),
        item(Some("com.cmuxterm.irx.cache.v1"), Some("teams|user-1|api.cmux.dev")),
        item(Some("com.cmuxterm.iroh.relay-credentials.v1"), Some("relay")),
        item(Some("dev.cmux.ssh.keys"), Some("8C1F")),
        item(None, Some("stack-auth-access-9790718f")),
        item(Some(""), Some("stack-auth-refresh-9790718f")),
    ]
}

/// What NEXT itself writes under the same bundle id.
fn next_keychain() -> Vec<KeychainLeftover> {
    vec![
        item(Some("com.cmux.app.auth"), Some("cmux-auth-access-token")),
        item(Some("com.cmux.app.auth"), Some("cmux-auth-refresh-token")),
        item(Some("com.cmux.app.phone-keys"), Some("keys")),
        item(Some("dev.cmux.mobile.device"), Some("link.user-1")),
        item(Some("dev.cmux.mobile.push"), Some("preference.mutedChats")),
        item(Some("dev.cmux.mobile.push.handover"), Some("reply")),
        item(Some("dev.cmux.mobile.openai-api-key"), Some("key")),
        item(Some("dev.cmux.cnx.device"), Some("presence.user-1")),
    ]
}

fn classic_defaults() -> Vec<String> {
    [
        "auth_stack_project_id",
        "auth_has_tokens",
        "auth_cached_user",
        "AuthEnvironment",
        "cmux.iroh.v2.config.CMUX_IROH_V2_ENVIRONMENT",
        "cmux.iroh.pathPreference",
        "cmux.deviceRegistry.iosDeviceID",
        "cmux.notifications.deviceTokenHex",
        "cmux.mobile.flags.remote.chat",
        "presenceServiceURL",
        "sendAnonymousTelemetry",
    ]
    .map(str::to_owned)
    .to_vec()
}

#[test]
fn an_update_from_classic_deletes_every_classic_item_and_keeps_next() {
    let mut keychain = classic_keychain();
    keychain.extend(next_keychain());
    let mut defaults = classic_defaults();
    defaults.extend(
        ["cmuxMobile.setupComplete", "cnx.lastTeamID", "AppleLanguages", "WebKitShowsURLsInToolTips"]
            .map(str::to_owned),
    );

    let plan = classic_cleanup_plan(B.to_owned(), Some(keychain), defaults);

    let deleted: Vec<&str> = plan.keychain_deletes.iter().map(|d| d.service.as_str()).collect();
    assert_eq!(plan.keychain_deletes.len(), classic_keychain().len());
    for next in next_keychain() {
        assert!(!deleted.contains(&next.service.as_deref().unwrap_or_default()), "deleted NEXT's {next:?}");
    }
    assert!(
        plan.keychain_deletes
            .contains(&delete("com.cmuxterm.app.auth.com.cmux.app", Some("cmux-auth-access-token")))
    );
    assert!(plan.keychain_deletes.contains(&delete("", Some("stack-auth-access-9790718f"))));
    let mut want = classic_defaults();
    want.sort();
    assert_eq!(plan.defaults_deletes, want);
    // NEXT's 8 items, NEXT's 2 keys and 2 system keys.
    assert_eq!(plan.kept, 12);
    assert!(plan.mark_done);
}

#[test]
fn malformed_and_unknown_items_are_left_alone() {
    let keychain = vec![
        item(None, None),
        item(Some(""), None),
        item(Some(""), Some("")),
        item(None, Some("someone-elses-account")),
        item(Some("com.example.sdk"), Some("token")),
        item(Some("com.cmux.app"), Some("x")),
    ];
    let plan = classic_cleanup_plan(B.to_owned(), Some(keychain), vec![String::new(), "unknown".to_owned()]);
    assert!(plan.keychain_deletes.is_empty());
    assert!(plan.defaults_deletes.is_empty());
    assert_eq!(plan.kept, 8);
    assert!(plan.mark_done);
}

#[test]
fn a_classic_item_without_an_account_deletes_its_whole_service_once() {
    let keychain = vec![
        item(Some("dev.cmux.ssh.keys"), None),
        item(Some("dev.cmux.ssh.keys"), Some("8C1F")),
        item(Some("dev.cmux.ssh.keys"), Some("")),
    ];
    let plan = classic_cleanup_plan(B.to_owned(), Some(keychain), Vec::new());
    assert_eq!(plan.keychain_deletes, vec![delete("dev.cmux.ssh.keys", None)]);
}

#[test]
fn an_unreadable_keychain_plans_nothing_and_runs_again() {
    let plan = classic_cleanup_plan(B.to_owned(), None, classic_defaults());
    assert!(plan.keychain_deletes.is_empty());
    assert!(plan.defaults_deletes.is_empty());
    assert!(!plan.mark_done);
}

#[test]
fn a_second_launch_finds_nothing_to_delete() {
    let plan = classic_cleanup_plan(
        B.to_owned(),
        Some(next_keychain()),
        vec!["cmuxMobile.setupComplete".to_owned()],
    );
    assert!(plan.keychain_deletes.is_empty());
    assert!(plan.defaults_deletes.is_empty());
}

#[test]
fn the_rules_follow_the_bundle_id() {
    // A classic INTERNAL install updated to NEXT INTERNAL: the same rules,
    // NEXT's own services named by its bundle id.
    let internal = "dev.cmux.app.internal";
    let keychain = vec![
        item(Some("com.cmuxterm.app.auth.dev.cmux.app.internal"), Some("cmux-auth-access-token")),
        item(Some("dev.cmux.app.internal.cmux-iroh-v2.installation"), Some("device-id")),
        item(Some("dev.cmux.app.internal.auth"), Some("cmux-auth-access-token")),
        item(Some("dev.cmux.app.internal.phone-keys"), Some("keys")),
        // Another bundle's iroh items are not this app's classic ones.
        item(Some("com.cmux.app.cmux-iroh-v2.installation"), Some("device-id")),
    ];
    let plan = classic_cleanup_plan(internal.to_owned(), Some(keychain), Vec::new());
    assert_eq!(
        plan.keychain_deletes,
        vec![
            delete("com.cmuxterm.app.auth.dev.cmux.app.internal", Some("cmux-auth-access-token")),
            delete("dev.cmux.app.internal.cmux-iroh-v2.installation", Some("device-id")),
        ]
    );
    assert_eq!(plan.kept, 3);
}

/// The `cmux.` settings NEXT writes today: its own (ChatPolishActions,
/// ChiefChatColors, ChiefTextZoom, ScreenSharingPreferences) and those of the
/// shared packages it links (CmuxConversation, CmuxMobileSupport).
const NEXT_CMUX_DEFAULTS: [&str; 9] = [
    "cmux.chat.display.v1",
    "cmux.chief.chatColors.v1",
    "cmux.chief.textZoom.v1",
    "cmux.screenSharing.defaults",
    "cmux.screenSharing.scope",
    "cmux.conversation.autoTranslate.c39c6f72",
    "cmux.conversation.draft.chief.c39c6f72",
    "cmux.conversation.textFontSize",
    "cmux.mobile.debug.forceRebuildKeyboardDock.v1",
];

#[test]
fn next_settings_under_cmux_survive_the_cleanup() {
    let mut defaults: Vec<String> = NEXT_CMUX_DEFAULTS.map(str::to_owned).to_vec();
    // A `cmux.` key neither app is known to write is left alone too.
    defaults.push("cmux.someFutureSetting".to_owned());
    defaults.extend(classic_defaults());

    let plan = classic_cleanup_plan(B.to_owned(), Some(Vec::new()), defaults);

    for key in NEXT_CMUX_DEFAULTS {
        assert!(!plan.defaults_deletes.iter().any(|d| d == key), "deleted NEXT's {key}");
        assert!(!is_classic_defaults_key(key), "{key} matches a classic rule");
    }
    assert!(!plan.defaults_deletes.iter().any(|d| d == "cmux.someFutureSetting"));
    let mut want = classic_defaults();
    want.sort();
    assert_eq!(plan.defaults_deletes, want);
    assert_eq!(plan.kept, 10);
}

#[test]
fn classic_rules_are_named_keys_and_namespaces_never_all_of_cmux() {
    for namespace in CLASSIC_DEFAULTS_NAMESPACES {
        assert!(namespace.starts_with("cmux.") && namespace.len() > "cmux.".len() + 1, "{namespace}");
        assert!(namespace.ends_with('.'), "{namespace} must be a namespace");
        assert!(!is_next_defaults_key(namespace), "{namespace} overlaps NEXT");
    }
    for key in ["cmux.", "cmux.x", "auth_token", "auth_somethingNew"] {
        assert!(!is_classic_defaults_key(key), "{key}");
    }
}

#[test]
fn next_keys_are_never_classic_even_with_a_classic_looking_tail() {
    assert!(!is_classic_defaults_key("cmuxMobile.auth_has_tokens"));
    assert!(!is_classic_defaults_key("cnx.cmux.iroh"));
    assert!(is_classic_defaults_key("cmux.notifications.pushEnabled"));
    assert!(!is_classic_defaults_key("cmux.chief.mobile.x"));
}

#[test]
fn the_marker_runs_once_per_version() {
    assert!(classic_cleanup_due(None));
    assert!(classic_cleanup_due(Some(0)));
    assert!(!classic_cleanup_due(Some(CLASSIC_CLEANUP_VERSION)));
    assert!(!classic_cleanup_due(Some(CLASSIC_CLEANUP_VERSION + 1)));
    assert!(is_next_defaults_key(&classic_cleanup_marker_key()));
}
