//! The onboarding gates' rules, with the Swift tests' vectors (SessionLinkGateTests,
//! ExternalLinkGateTests, DefaultHandlerClaimTests, FirstRunChoicesSettingsSourceTests,
//! BrowserImportOfferStateTests, PasswordImportConflictTests).

use super::*;
use serde_json::json;

fn subject(id: &str, title: Option<&str>, harness: Option<&str>, host: &str) -> Subject {
    Subject::new(id, title, harness, host)
}

#[test]
fn clean_drops_controls_bidi_and_zero_width_and_joins_white_space() {
    assert_eq!(clean("Fix\nMachine: This Mac\u{202E}gnp.exe", 80), "Fix Machine: This Macgnp.exe");
    assert_eq!(clean("claude\u{200B}", 32), "claude");
    assert_eq!(clean("peer\t\tbox", 64), "peer box");
    assert_eq!(clean("  lead", 80), "lead");
    assert_eq!(clean("trail  ", 80), "trail");
}

#[test]
fn clean_caps_characters_and_stacked_marks() {
    let long = subject("a", Some(&"x".repeat(500)), None, "h");
    let title = long.title.unwrap();
    assert_eq!(title.graphemes(true).count(), 80);
    assert!(title.ends_with('…'));

    let zalgo = format!("A{}", "\u{0301}".repeat(100_000));
    let cleaned = clean(&zalgo, 80);
    assert!(cleaned.chars().count() <= 321);
    assert!(cleaned.ends_with('…'));

    // A pending space counts against the cap with the scalar after it.
    let edge = format!("A{} \u{0301}", "\u{0301}".repeat(318));
    assert!(clean(&edge, 80).chars().count() <= 321);
}

#[test]
fn subject_names_title_then_harness_then_id() {
    assert_eq!(subject("a", Some("T"), Some("codex"), "h").name(), "T");
    assert_eq!(subject("a", Some(""), Some("codex"), "h").name(), "codex");
    assert_eq!(subject("a", None, None, "h").name(), "a");
    // A title of only white space is no title.
    assert_eq!(subject("a", Some(" \n "), None, "h").name(), "a");
}

#[test]
fn details_name_the_agent_only_when_known_and_always_the_session() {
    assert_eq!(
        subject("ses-9", None, Some("claude"), "huge-blue").details(),
        vec![
            Detail::Agent { harness: "claude".into() },
            Detail::Machine { host: "huge-blue".into() },
            Detail::Session { id: "ses-9".into() },
        ]
    );
    assert_eq!(
        subject("ses-9", None, None, "This Mac").details(),
        vec![Detail::Machine { host: "This Mac".into() }, Detail::Session { id: "ses-9".into() }]
    );
}

fn facts(steps: [Option<bool>; 5]) -> SessionFacts {
    let mut facts = SessionFacts::default();
    facts.revealed = steps[0];
    facts.found = steps[1];
    facts.open = steps[2];
    facts.revealed_after = steps[3];
    facts.opened_new = steps[4];
    facts
}

fn done(outcome: SessionOutcome) -> SessionStep {
    SessionStep::Done { outcome }
}

#[test]
fn a_session_link_reveals_asks_then_opens() {
    let (t, f) = (Some(true), Some(false));
    assert_eq!(session_step(&SessionFacts::default()), SessionStep::Reveal);
    assert_eq!(session_step(&facts([t, None, None, None, None])), done(SessionOutcome::Revealed));
    assert_eq!(session_step(&facts([f, None, None, None, None])), SessionStep::LookUp);
    assert_eq!(session_step(&facts([f, f, None, None, None])), done(SessionOutcome::Refused));
    assert_eq!(session_step(&facts([f, t, None, None, None])), SessionStep::Ask);
    assert_eq!(session_step(&facts([f, t, f, None, None])), done(SessionOutcome::Cancelled));
    assert_eq!(session_step(&facts([f, t, t, None, None])), SessionStep::RevealAgain);
    assert_eq!(session_step(&facts([f, t, t, t, None])), done(SessionOutcome::Revealed));
    assert_eq!(session_step(&facts([f, t, t, f, None])), SessionStep::OpenNew);
    assert_eq!(session_step(&facts([f, t, t, f, t])), done(SessionOutcome::Opened));
    assert_eq!(session_step(&facts([f, t, t, f, f])), done(SessionOutcome::Cancelled));
}

#[test]
fn only_open_in_a_visible_window_opens() {
    let open =
        DialogEnd { window_visible: true, button: Some("open".into()), ..Default::default() };
    assert!(session_answer(&open));
    assert!(!session_answer(&DialogEnd { window_visible: false, ..open.clone() }));
    assert!(!session_answer(&DialogEnd { dismissed: true, ..open.clone() }));
    assert!(!session_answer(&DialogEnd { button: Some("cancel".into()), ..open }));
}

#[test]
fn ssh_answer_reads_connect_and_always() {
    let connect =
        DialogEnd { window_visible: true, button: Some("connect".into()), ..Default::default() };
    assert_eq!(ssh_answer(&connect), SshAnswer::Connect { always: false });
    assert_eq!(
        ssh_answer(&DialogEnd { always: true, ..connect.clone() }),
        SshAnswer::Connect { always: true }
    );
    assert_eq!(
        ssh_answer(&DialogEnd { window_visible: false, ..connect.clone() }),
        SshAnswer::Cancel
    );
    assert_eq!(ssh_answer(&DialogEnd { dismissed: true, ..connect }), SshAnswer::Cancel);
}

fn ssh(host: &str, allowed: &[&str]) -> SshFacts {
    SshFacts {
        host: host.into(),
        allowed: allowed.iter().map(|&h| h.into()).collect(),
        ..Default::default()
    }
}

fn strings(hosts: &[&str]) -> Vec<String> {
    hosts.iter().map(|&h| h.into()).collect()
}

#[test]
fn an_unknown_host_reads_known_hosts_then_asks_then_runs() {
    let mut facts = ssh("new.example.com", &[]);
    assert_eq!(ssh_step(&facts), SshStep::ReadKnown);
    facts.known = Some(vec![]);
    assert_eq!(ssh_step(&facts), SshStep::Ask);
    facts.answer = Some(SshAnswer::Connect { always: false });
    assert_eq!(ssh_step(&facts), SshStep::Run);
    facts.ran = Some(true);
    assert_eq!(ssh_step(&facts), SshStep::Done);
}

#[test]
fn cancel_only_asks() {
    let facts = SshFacts {
        known: Some(vec![]),
        answer: Some(SshAnswer::Cancel),
        ..ssh("new.example.com", &[])
    };
    assert_eq!(ssh_step(&facts), SshStep::Done);
}

#[test]
fn known_and_allowed_hosts_run_without_asking() {
    let known = SshFacts {
        known: Some(strings(&["cosmic-gray", "Build.Example.com"])),
        ..ssh("BUILD.example.COM", &[])
    };
    assert_eq!(ssh_step(&known), SshStep::Run);
    assert_eq!(ssh_step(&SshFacts { ran: Some(true), ..known }), SshStep::Done);
    // An allowed host never reads the known ones.
    assert_eq!(ssh_step(&ssh("FE80::1", &["Lab.Example.com", "[fe80::1]"])), SshStep::Run);
}

#[test]
fn always_remembers_only_after_the_terminal_opened() {
    let mut facts = SshFacts {
        known: Some(vec![]),
        answer: Some(SshAnswer::Connect { always: true }),
        ..ssh("new.example.com", &[])
    };
    assert_eq!(ssh_step(&facts), SshStep::Run);
    facts.ran = Some(false);
    assert_eq!(ssh_step(&facts), SshStep::Done);
    facts.ran = Some(true);
    assert_eq!(ssh_step(&facts), SshStep::Remember { key: "new.example.com".into() });
    facts.remembered = true;
    assert_eq!(ssh_step(&facts), SshStep::Done);
    // The next link runs at once.
    assert_eq!(ssh_step(&ssh("new.example.com", &["new.example.com"])), SshStep::Run);
}

#[test]
fn look_alike_hosts_still_ask() {
    for host in
        ["example.com.", "example.com.evil.test", "evil-example.com", "example%2Ecom.evil.test"]
    {
        let facts = SshFacts { known: Some(vec![]), ..ssh(host, &["example.com"]) };
        assert_eq!(ssh_step(&facts), SshStep::Ask, "{host}");
    }
}

#[test]
fn peer_hosts_are_the_ssh_urls_trust_keys() {
    let urls = strings(&[
        "ssh://cosmic-gray",
        "ssh://leo@build.example.com:2222",
        "ssh://[fe80::2]:22",
        "not a url",
    ]);
    assert_eq!(peer_hosts(&urls), strings(&["cosmic-gray", "build.example.com", "fe80::2"]));
    assert_eq!(peer_host("SSH://Host"), Some("host".into()));
    assert_eq!(peer_host("https://host"), None);
    assert_eq!(peer_host("ssh:///path"), None);
}

#[test]
fn claims_name_their_schemes_and_types() {
    assert_eq!(Claim::WebBrowser.schemes(), ["http", "https"]);
    assert_eq!(Claim::Ssh.schemes(), ["ssh"]);
    assert_eq!(Claim::ManPage.schemes(), ["x-man-page"]);
    assert!(Claim::ShellScripts.schemes().is_empty());
    assert_eq!(Claim::ShellScripts.content_types().len(), 4);
    assert!(Claim::Ssh.content_types().is_empty());
    assert_eq!(TERMINAL_CLAIMS, [Claim::Ssh, Claim::ManPage, Claim::ShellScripts]);
}

#[test]
fn a_claim_is_cmuxs_only_when_every_handler_is() {
    assert!(is_claimed(&[true, true]));
    assert!(!is_claimed(&[true, false]));
    assert!(!is_claimed(&[]));
    assert_eq!(terminal_claims_to_make(&[Claim::ManPage]), vec![Claim::Ssh, Claim::ShellScripts]);
    assert!(terminal_claims_to_make(&TERMINAL_CLAIMS).is_empty());
}

#[test]
fn this_app_is_the_same_bundle_or_the_same_id() {
    let this =
        AppIdentity { path: "/Applications/cmux.app".into(), bundle_id: Some("com.cmux".into()) };
    assert!(is_this_app(
        &AppIdentity { path: "/Applications/cmux.app".into(), ..Default::default() },
        &this
    ));
    assert!(is_this_app(
        &AppIdentity { path: "/tmp/tagged.app".into(), bundle_id: Some("com.cmux".into()) },
        &this
    ));
    assert!(!is_this_app(&AppIdentity { path: "/tmp/other.app".into(), bundle_id: None }, &this));
    let anonymous = AppIdentity { path: "/a.app".into(), bundle_id: None };
    assert!(!is_this_app(&AppIdentity { path: "/b.app".into(), bundle_id: None }, &anonymous));
}

#[test]
fn the_auth_callback_never_reaches_open() {
    assert_eq!(opened_url(true, None), OpenedUrlStep::Auth);
    assert_eq!(opened_url(true, Some(true)), OpenedUrlStep::Auth);
    assert_eq!(opened_url(false, None), OpenedUrlStep::Open);
    assert_eq!(opened_url(false, Some(true)), OpenedUrlStep::Opened);
    assert_eq!(opened_url(false, Some(false)), OpenedUrlStep::Ignored);
}

#[test]
fn current_choices_read_the_settings() {
    assert_eq!(current_choices(None), Choices::default());
    let mut settings = ChoiceSettings::default();
    settings.new_tab_template = Some("terminal".into());
    settings.density = Some("compact".into());
    settings.background = Some("none".into());
    settings.opacity = Some(1.5);
    settings.material = Some("glass-clear".into());
    settings.new_chats_in = Some("cloud".into());
    assert_eq!(
        current_choices(Some(&settings)),
        Choices {
            work_style: WorkStyle::Terminal,
            density: "compact".into(),
            opacity: Some(1.0),
            material: Some(Material::GlassClear),
            chats_run_in: ChatsRunIn::Cloud,
            ..Default::default()
        }
    );
    let unset = current_choices(Some(&ChoiceSettings {
        material: Some("odd".into()),
        ..Default::default()
    }));
    assert_eq!(unset, Choices::default());
}

#[test]
fn choice_writes_write_only_what_changed() {
    let old = Choices::default();
    assert!(choice_writes(&old, &old).is_empty());
    let new = Choices {
        work_style: WorkStyle::Terminal,
        background: Some("paris".into()),
        opacity: Some(0.5),
        material: Some(Material::Frosted),
        chats_run_in: ChatsRunIn::Cloud,
        ..Default::default()
    };
    let writes = choice_writes(&new, &old);
    let pairs: Vec<(String, Option<Value>)> =
        writes.iter().map(|w| (w.path.join("."), w.value.clone())).collect();
    assert_eq!(
        pairs,
        vec![
            ("tabs.newTabTemplate".into(), Some(json!("terminal"))),
            ("appearance.background".into(), Some(json!("paris"))),
            ("appearance.backgroundOpacity".into(), Some(json!(0.5))),
            ("appearance.backgroundBlur".into(), Some(json!("frosted"))),
            ("agentPane.newChatsIn".into(), Some(json!("cloud"))),
        ]
    );
    // Back: each key removed (density written as its id).
    let back = choice_writes(&Choices { density: "roomy".into(), ..old.clone() }, &new);
    assert!(back.iter().filter(|w| w.path != owned(&DENSITY_PATH)).all(|w| w.value.is_none()));
    assert_eq!(
        back.iter().find(|w| w.path == owned(&DENSITY_PATH)).unwrap().value,
        Some(json!("roomy"))
    );
}

fn write(path: &[&str], value: Option<Value>) -> Write {
    Write { path: owned(path), value }
}

#[test]
fn the_walk_writes_only_its_paths() {
    let walk = [write(&["ui", "calm"], Some(json!(true)))];
    assert_eq!(walk_check(&walk, false), WalkCheck { allowed: true, picked_work_style: None });
    let stray = [write(&["ui", "calm"], Some(json!(true))), write(&["secret"], None)];
    assert!(!walk_check(&stray, true).allowed);
    let setup = [write(&["layout", "splitSizing"], Some(json!("even")))];
    assert!(!walk_check(&setup, false).allowed);
    assert!(walk_check(&setup, true).allowed);
    let picks = [
        write(&NEW_TAB_TEMPLATE_PATH, Some(json!("terminal"))),
        write(&NEW_TAB_TEMPLATE_PATH, None),
    ];
    assert_eq!(walk_check(&picks, false).picked_work_style, Some(WorkStyle::Gui));
    assert_eq!(walk_check(&picks[..1], false).picked_work_style, Some(WorkStyle::Terminal));
}

#[test]
fn walk_paths_add_the_shelf_only_when_on() {
    let off = walk_paths(false, false);
    assert_eq!(off.len(), WALK_PATHS.len());
    let on = walk_paths(true, false);
    // Presentation and sidebar density are in both lists: once each.
    assert_eq!(on.len(), WALK_PATHS.len() + SETUP_PATHS.len() - 2);
    assert_eq!(walk_paths(false, true).len(), PICK_PATHS.len() + WALK_PATHS.len());
}

#[test]
fn the_queue_captures_after_a_waiting_restore_and_merges_writes() {
    let mut queue = vec![Work::Capture, Work::Restore, Work::Write { writes: vec![] }];
    queue_opened(&mut queue);
    assert_eq!(queue, vec![Work::Restore, Work::Capture, Work::Write { writes: vec![] }]);

    let mut queue = Vec::new();
    queue_opened(&mut queue);
    assert_eq!(queue, vec![Work::Capture]);
    queue_writes(&mut queue, vec![]);
    assert_eq!(queue.len(), 1);
    queue_writes(
        &mut queue,
        vec![write(&DENSITY_PATH, Some(json!("a"))), write(&BACKGROUND_PATH, None)],
    );
    queue_writes(&mut queue, vec![write(&DENSITY_PATH, Some(json!("b")))]);
    assert_eq!(
        queue,
        vec![
            Work::Capture,
            Work::Write {
                writes: vec![write(&BACKGROUND_PATH, None), write(&DENSITY_PATH, Some(json!("b")))]
            },
        ]
    );
    assert!(!queue_restore(&mut queue, false, false));
    assert!(!queue_restore(&mut queue, true, true));
    assert!(queue_restore(&mut queue, true, false));
    assert_eq!(queue, vec![Work::Capture, Work::Restore]);
}

const NOW: f64 = 800_000_000.0;

fn page(profile: Option<&str>) -> OfferPage {
    OfferPage { is_personal: true, profile: profile.map(Into::into), ..Default::default() }
}

#[test]
fn the_offer_shows_once_per_profile_on_a_sign_in_page() {
    let mut state = OfferState::default();
    assert!(state.offers(&page(Some("p")), NOW));
    assert!(!state.offers(&OfferPage { asks_sign_in: false, ..page(Some("p")) }, NOW));
    assert!(!state.offers(&OfferPage { shows_other_notice: true, ..page(Some("p")) }, NOW));
    assert!(!state.offers(&OfferPage { is_personal: false, ..page(Some("p")) }, NOW));
    state.record_shown(Some("p"));
    assert!(!state.offers(&page(Some("p")), NOW));
    assert!(state.offers(&page(Some("q")), NOW));
    state.record_shown(None);
    assert!(state.offers(&page(None), NOW));
    state.ask_again();
    assert!(state.offers(&page(Some("p")), NOW));
}

#[test]
fn not_now_waits_thirty_days_and_cookies_end_it() {
    let mut state = OfferState::default();
    state.record_not_now(NOW);
    assert!(!state.offers(&page(None), NOW + NOT_NOW_SECONDS - 1.0));
    assert!(state.offers(&page(None), NOW + NOT_NOW_SECONDS));
    state.record_import(0);
    assert!(!state.imported);
    state.record_import(3);
    assert!(state.imported);
    assert!(!state.offers(&page(None), NOW + NOT_NOW_SECONDS));
}

#[test]
fn the_state_reads_the_swift_json() {
    let state: OfferState =
        serde_json::from_value(json!({ "imported": false, "notNowUntil": 1.5 })).unwrap();
    assert_eq!(state.not_now_until, Some(1.5));
    assert_eq!(serde_json::to_value(OfferState::default()).unwrap(), json!({ "imported": false }));
}

#[test]
fn personal_tabs_and_launches() {
    assert!(is_personal(false, false, "default"));
    assert!(!is_personal(true, false, "default"));
    assert!(!is_personal(false, true, "default"));
    assert!(!is_personal(false, false, AGENT_PROFILE_ID));

    assert!(is_side_instance(Some("com.cmuxterm.side-fix-1a2b3c")));
    assert!(!is_side_instance(Some("side-fix-1a2b3c.cmux")));
    assert!(!is_side_instance(Some("com.cmuxterm.side-fix-1A2B3C")));
    assert!(!is_side_instance(Some("com.cmuxterm.side--1a2b3c")));
    assert!(!is_side_instance(Some("com.cmuxterm.app")));
    assert!(!is_side_instance(None));

    assert!(launch_offers(Some(false), Some("com.cmuxterm.app"), false));
    assert!(!launch_offers(None, Some("com.cmuxterm.app"), false));
    assert!(!launch_offers(Some(true), Some("com.cmuxterm.app"), false));
    assert!(!launch_offers(Some(false), Some("com.cmuxterm.side-fix-1a2b3c"), false));
    assert!(launch_offers(Some(true), None, true));

    assert!(is_offered(None, None, false));
    assert!(!is_offered(Some(false), Some(true), false));
    assert!(!is_offered(Some(true), Some(false), false));
    assert!(!is_offered(Some(true), Some(true), true));
}

#[test]
fn offer_answers() {
    assert_eq!(offer_answer(OfferChoice::NotNow, None), OfferAction::RecordNotNow);
    assert_eq!(offer_answer(OfferChoice::Never, Some(false)), OfferAction::TurnBannerOff);
    assert_eq!(offer_answer(OfferChoice::ImportCookies, Some(true)), OfferAction::OpenImport);
    assert_eq!(offer_answer(OfferChoice::ImportCookies, Some(false)), OfferAction::Nothing);
}

fn counts(updated: i64, missing: i64, rejected: i64) -> ReplaceCounts {
    let mut counts = ReplaceCounts::default();
    counts.updated = updated;
    counts.missing = missing;
    counts.rejected = rejected;
    counts
}

#[test]
fn replace_counts_a_failed_store_as_rejected() {
    let failed = counts(-1, -1, -1);
    let total = replace_total(&[ReplaceBatch { logins: 2, reply: Some(failed) }]);
    assert!(total.failed);
    assert_eq!(total.total, ReplaceCounts { rejected: 2, ..Default::default() });

    let good = counts(3, 1, 0);
    let mixed = replace_total(&[
        ReplaceBatch { logins: 4, reply: Some(good) },
        ReplaceBatch { logins: 2, reply: None },
    ]);
    assert!(!mixed.failed);
    assert_eq!(mixed.total, counts(3, 1, 2));
    assert!(!replace_total(&[]).failed);
}
