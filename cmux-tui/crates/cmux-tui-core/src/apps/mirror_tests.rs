use super::*;

fn facts(tier: Tier, source: Source) -> Facts {
    let set = |scopes: &[&str]| scopes.iter().map(|s| s.to_string()).collect();
    Facts {
        tier,
        source,
        // A weather widget: reads the workspace, fetches one host; one
        // restricted scope an unverified app can never hold.
        requested: set(&["workspace:read", "net:api.open-meteo.com", "fs:write"]),
        // An optional standard scope and an elevated one (its own sheet).
        optional: set(&["settings:read", "terminal:backend"]),
    }
}

/// The install of the card `facts` showed (its `scopes_digest`).
fn install(facts: &Facts, grant_optional: bool) -> Record {
    install_with(facts, grant_optional, Some(facts.scopes_digest())).expect("install")
}

fn install_with(
    facts: &Facts,
    grant_optional: bool,
    scopes_digest: Option<String>,
) -> Result<Record, Reject> {
    let op = Op::Set(SetOp {
        key: "install".into(),
        app: "cmux/weather".into(),
        origin: Origin::User,
        installed: Some(true),
        grant_optional,
        scopes_digest,
        ..SetOp::default()
    });
    let outcome = reduce(&Mirror::default(), &op, Some(facts))?;
    Ok(outcome.mirror.apps["cmux/weather"].clone())
}

fn names(grants: &BTreeSet<String>) -> Vec<&str> {
    grants.iter().map(String::as_str).collect()
}

/// The consent card lists `scopes` (and `optionalScopes` with
/// grant_optional); confirming it grants each one the tier may hold,
/// never an elevated one, and a granted `net:` scope is usable at once.
#[test]
fn a_confirmed_install_grants_every_scope_its_consent_card_listed() {
    let store = facts(Tier::Unverified, Source::Bundled);
    let record = install(&store, false);
    assert_eq!(names(&record.grants), ["net:api.open-meteo.com", "workspace:read"]);
    assert!(!record.sandboxed, "the card granted the network: the sandbox must not refuse it");
    assert_eq!(record.source, Source::User);

    let record = install(&store, true);
    assert_eq!(
        names(&record.grants),
        ["net:api.open-meteo.com", "settings:read", "workspace:read"],
        "optional scopes on the card are granted; the elevated one keeps its own sheet"
    );

    for tier in [Tier::Verified, Tier::FirstParty] {
        let record = install(&facts(tier, Source::Bundled), true);
        assert_eq!(
            names(&record.grants),
            ["fs:write", "net:api.open-meteo.com", "settings:read", "workspace:read"],
            "{tier:?}"
        );
        assert!(!record.sandboxed);
    }
}

/// An unverified app whose card lists nothing that reaches out stays
/// sandboxed (app-platform.md 10) with exactly its listed scopes.
#[test]
fn a_confirmed_install_without_network_scopes_stays_sandboxed() {
    let mut quiet = facts(Tier::Unverified, Source::Bundled);
    quiet.requested = ["workspace:read", "workspace:write"].map(String::from).into();
    let record = install(&quiet, false);
    assert_eq!(names(&record.grants), ["workspace:read", "workspace:write"]);
    assert!(record.sandboxed);
}

/// A local app (`cmux ext dev`, `ext add`) is installed through the same consent card as any
/// other: the person's Install grants what the card listed (base red: it granted the read
/// scopes only, so the card listed write scopes the app never held). The card never lists a
/// scope the tier may not hold or an elevated one ([`Facts::grants_on_install`]).
#[test]
fn a_confirmed_local_install_grants_what_its_card_listed() {
    let local = facts(Tier::Unverified, Source::Local);
    let record = install(&local, true);
    assert_eq!(
        names(&record.grants),
        ["net:api.open-meteo.com", "settings:read", "workspace:read"]
    );
    assert!(!record.sandboxed, "the card granted the network: the sandbox must not refuse it");
    assert_eq!(record.source, Source::Local, "a local app stays local: ext dev reloads it");
    for scope in ["workspace:read", "net:api.open-meteo.com", "settings:read"] {
        assert!(local.grants_on_install(scope), "{scope}");
    }
    assert!(!local.grants_on_install("fs:write"), "restricted: an unverified app never holds it");
    assert!(!local.grants_on_install("terminal:backend"), "elevated: its own sheet");
}

/// Any app installed with no card digest (an older client, `cmux apps set`, a script) keeps the
/// tier defaults, read scopes and sandboxed: no card showed its scopes, so the person confirmed
/// none of them. A store app is no exception (base red: a store app with no digest got every
/// scope it asks for, `net:` included, unsandboxed).
#[test]
fn an_app_installed_without_a_card_keeps_the_tier_defaults() {
    let record = install_with(&facts(Tier::Unverified, Source::Local), true, None).unwrap();
    assert_eq!(names(&record.grants), ["workspace:read"]);
    assert!(record.sandboxed);
    assert_eq!(record.source, Source::Local);
    let store = install_with(&facts(Tier::Unverified, Source::Bundled), false, None).unwrap();
    assert_eq!(names(&store.grants), ["workspace:read"], "no card: read scopes only");
    assert!(store.sandboxed);
    let card = facts(Tier::Unverified, Source::Bundled);
    let shown = install_with(&card, false, Some(card.scopes_digest())).unwrap();
    assert_eq!(names(&shown.grants), ["net:api.open-meteo.com", "workspace:read"]);
    assert!(!shown.sandboxed, "the card granted the network");
}

/// The card's digest names the tier and both scope lists: a scope added (or a tier changed)
/// after the card was shown refuses the install, for any source.
#[test]
fn an_install_from_a_card_the_app_changed_since_is_refused() {
    let shown = facts(Tier::Unverified, Source::Local);
    let mut changed = shown.clone();
    changed.requested.insert("effect:write".into());
    assert_ne!(shown.scopes_digest(), changed.scopes_digest());
    assert_eq!(
        install_with(&changed, false, Some(shown.scopes_digest())).unwrap_err(),
        Reject::ScopesChanged
    );
    let mut moved = shown.clone();
    moved.optional.remove("settings:read");
    moved.requested.insert("settings:read".into());
    assert_ne!(
        shown.scopes_digest(),
        moved.scopes_digest(),
        "an optional scope made required is a change"
    );
    let verified = Facts { tier: Tier::Verified, ..shown.clone() };
    assert_ne!(shown.scopes_digest(), verified.scopes_digest());
    let mut store = facts(Tier::Unverified, Source::Bundled);
    let card = store.scopes_digest();
    store.requested.insert("workspace:write".into());
    assert_eq!(install_with(&store, false, Some(card)).unwrap_err(), Reject::ScopesChanged);
}

/// One click installs an app only when the install grants read scopes alone and nothing past the
/// tier defaults (read scopes, the tier's sandbox), for every tier: then no scope goes undisclosed.
/// Anything more (a write scope, a `net:` host, a read scope that turns the sandbox off) needs the
/// native consent sheet, which lists it (base red: no rule; every App Store click installed with
/// the card's full scopes).
#[test]
fn an_app_installs_in_one_click_only_when_its_card_grants_no_more_than_the_defaults() {
    let with = |tier: Tier, scopes: &[&str], optional: &[&str]| Facts {
        tier,
        source: Source::Bundled,
        requested: scopes.iter().map(|s| s.to_string()).collect(),
        optional: optional.iter().map(|s| s.to_string()).collect(),
    };
    assert!(with(Tier::Unverified, &["workspace:read"], &[]).installs_in_one_click());
    assert!(
        !with(Tier::Unverified, &["workspace:read", "net:api.open-meteo.com"], &[])
            .installs_in_one_click()
    );
    assert!(
        !with(Tier::Unverified, &["effect:write"], &[]).installs_in_one_click(),
        "a write scope"
    );
    assert!(
        !with(Tier::Unverified, &["integration:github:read"], &[]).installs_in_one_click(),
        "a read scope that reaches out turns the sandbox off: the sheet says so"
    );
    let optional = with(Tier::Unverified, &["workspace:read"], &["effect:write", "net:x"]);
    assert!(optional.installs_in_one_click(), "one click never grants the optional scopes");
    assert_eq!(optional.confirmed_install(false).0, ["workspace:read".to_string()].into());
    assert!(with(Tier::Verified, &["workspace:read"], &[]).installs_in_one_click());
    assert!(
        !with(Tier::Verified, &["workspace:read", "net:api.open-meteo.com"], &[])
            .installs_in_one_click(),
        "a verified app that asks for more than read scopes gets the sheet too"
    );
    assert!(!with(Tier::Verified, &["effect:write"], &[]).installs_in_one_click());
}
