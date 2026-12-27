use super::*;

#[test]
fn host_place_prints_the_pick_then_each_hosts_room_or_refusal() {
    let v = json!({"pick": "big", "why": "big: 60 GB RAM free, room for 13", "hosts": [
        {"name": "laptop", "local": true, "refused": "no builds here (lanes.build is false)",
         "why": "14 GB RAM free, room for 3"},
        {"name": "big", "local": false, "refused": null, "why": "60 GB RAM free, room for 13"},
        {"name": "mini", "local": false, "refused": "not a lane host", "why": ""},
    ]});
    assert_eq!(
        lines(&v),
        [
            "pick big: 60 GB RAM free, room for 13",
            "  laptop (this)        refused  no builds here (lanes.build is false) (14 GB RAM free, room for 3)",
            "  big                  ok       60 GB RAM free, room for 13",
            "  mini                 refused  not a lane host",
        ]
    );
    assert_eq!(auto_work(Some("auto")), Some("agent"));
    assert_eq!(auto_work(Some("auto-build")), Some("build"));
    assert_eq!(auto_work(Some("huge-blue")), None);
}

/// On a machine a person works at, a command-line `new` with no `--host` is placed on a
/// fleet host; `--host local` and a named host are kept; elsewhere nothing changes.
#[test]
fn a_new_from_an_interactive_machine_is_placed_unless_a_host_is_named() {
    for agent in [true, false] {
        assert_eq!(new_target(None, true, false, agent), Target::Place("agent"));
        for folder in [true, false] {
            assert_eq!(new_target(None, false, folder, agent), Target::Here);
            for interactive in [true, false] {
                let t = |h| new_target(Some(h), interactive, folder, agent);
                assert_eq!(t("local"), Target::Here);
                assert_eq!(t("auto"), Target::Place("agent"));
                assert_eq!(t("auto-build"), Target::Place("build"));
                assert_eq!(t("box"), Target::Host("box".into()));
            }
        }
    }
    // A folder here keeps the person's own terminal launch here; an agent's is refused with the
    // next step (`acpmux new --machine auto` without --cwd).
    assert_eq!(new_target(None, true, true, false), Target::HereForFolder);
    assert_eq!(new_target(None, true, true, true), Target::FolderRefused);
    assert!(
        FOLDER_REFUSED.contains("--machine auto") && FOLDER_REFUSED.contains("--machine local")
    );
    let none = json!({"pick": null, "why": "no host has room for this"});
    // A named host still stops; Auto and a `new` that named no host start here, and not on a
    // held machine.
    let e = without_pick(&none, false, false, None).unwrap_err().to_string();
    assert_eq!(e, "no host has room for this");
    // Auto falls back here when no host has room, so admission can wait for an added machine.
    assert_eq!(without_pick(&none, false, true, None).unwrap(), None);
    assert_eq!(without_pick(&none, true, false, None).unwrap(), None);
    let e = without_pick(&none, true, false, Some("reserved for sam until x (r)".into()));
    assert!(e.unwrap_err().to_string().ends_with("this machine is reserved for sam until x (r)"));
    assert_eq!(
        no_fleet_host(&none),
        "starting on this machine: no fleet host took it (no host has room for this); \
             `acpmux machine add` connects one"
    );
}

/// An automatic start the pick's own remote chain refused goes on to the next machine, at
/// most `PLACE_TRIES` in all; a named machine is always started on, never moved off; any
/// other failure ends the start.
#[test]
fn an_automatic_start_tries_the_next_machine_after_a_chain_refusal() {
    let error = |reason: &str| {
        anyhow::Error::from(crate::client::DaemonError(
            crate::rpc::RpcError::new(-32000, "refused by vm: remote chain refused: canary")
                .with_data(json!({"reason": reason, "host": "vm"})),
        ))
    };
    let refused = error(crate::start_refusals::REASON);
    assert!(try_next(true, Some("vm"), 1, &refused));
    assert!(try_next(true, Some("vm"), PLACE_TRIES - 1, &refused));
    assert!(!try_next(true, Some("vm"), PLACE_TRIES, &refused), "bounded");
    assert!(!try_next(false, Some("vm"), 1, &refused), "a named machine is not moved off");
    assert!(!try_next(true, None, 1, &refused), "this machine runs no remote chain");
    assert!(!try_next(true, Some("vm"), 1, &error("remote.credential_expiring")));
    assert!(
        !try_next(true, Some("vm"), 1, &error(crate::start_refusals::START_REASON)),
        "the start's own inputs are refused on every machine: it ends at once"
    );
    assert!(!try_next(true, Some("vm"), 1, &anyhow::anyhow!("remote chain refused")));
    // Through `new`'s own target: `--machine auto` places, `--machine vm` names the host.
    let placed = |h: &str| matches!(new_target(Some(h), false, false, false), Target::Place(_));
    assert!(try_next(placed("auto"), Some("vm"), 1, &refused));
    assert!(!try_next(placed("vm"), Some("vm"), 1, &refused));
    assert_eq!(
        next_line("vm", &refused),
        "vm refused the start (its remote chain): trying the next machine"
    );
    assert!(worktree_left_line("vm").contains("`acpmux worktree clean` on vm"));
}

#[test]
fn a_running_name_is_found_on_each_machine_that_runs_it() {
    let list = json!({"sessions": [
        {"name": "lane"},
        {"name": "b/lane", "peer": "b"},
        {"name": "c/lane", "peer": "c"},
        {"name": "c/lane", "peer": "c"},
        {"name": "b/other", "peer": "b"},
        {"name": "lane-2"},
    ]});
    assert_eq!(running_on(&list, "lane"), [None, Some("b".into()), Some("c".into())]);
    assert_eq!(running_on(&list, "other"), [Some("b".to_owned())]);
    assert!(running_on(&list, "b").is_empty(), "a peer's name is not a session name");
    assert!(running_on(&list, "fresh").is_empty());
}

#[test]
fn default_machine_applies_when_explicit_host_is_absent_and_yields_to_flags() {
    assert_eq!(effective_host(None, None), None);
    assert_eq!(effective_host(None, Some("   ")), None);
    assert_eq!(effective_host(None, Some("home-vm")), Some("home-vm"));
    assert_eq!(effective_host(Some("local"), Some("home-vm")), Some("local"));
    assert_eq!(effective_host(Some("other"), Some("home-vm")), Some("other"));
    assert_eq!(effective_host(Some("auto"), Some("home-vm")), Some("auto"));

    // Configured peer machine targets that peer even on an interactive machine or with --cwd.
    for interactive in [true, false] {
        for folder in [true, false] {
            for agent in [true, false] {
                let h = effective_host(None, Some("home-vm"));
                assert_eq!(
                    new_target(h, interactive, folder, agent),
                    Target::Host("home-vm".into())
                );
                // Explicit `--machine local` / `--stay` overrides defaultMachine.
                let stay = effective_host(Some("local"), Some("home-vm"));
                assert_eq!(new_target(stay, interactive, folder, agent), Target::Here);
                // defaultMachine="local" keeps launches local even on an interactive host.
                let local_default = effective_host(None, Some("local"));
                assert_eq!(new_target(local_default, interactive, folder, agent), Target::Here);
                // defaultMachine="auto" / "auto-build" places automatically.
                let auto_default = effective_host(None, Some("auto"));
                assert_eq!(
                    new_target(auto_default, interactive, folder, agent),
                    Target::Place("agent")
                );
                let build_default = effective_host(None, Some("auto-build"));
                assert_eq!(
                    new_target(build_default, interactive, folder, agent),
                    Target::Place("build")
                );
            }
        }
    }
}

#[test]
fn default_peer_tag_matches_case_insensitively_and_is_auto_checks_keyword() {
    assert_eq!(default_peer_tag(Some("Home-VM"), "home-vm"), "  [default]");
    assert_eq!(default_peer_tag(Some("home-vm"), "HOME-VM"), "  [default]");
    assert_eq!(default_peer_tag(Some("home-vm"), "other"), "");
    assert_eq!(default_peer_tag(None, "home-vm"), "");
    assert!(is_auto(Some("auto")));
    assert!(is_auto(Some("AUTO")));
    assert!(!is_auto(Some("auto-build")));
    assert!(!is_auto(None));
}

#[test]
fn new_target_treats_local_case_insensitively_and_section_reads_default_machine() {
    for local in ["local", "LOCAL", "Local"] {
        assert_eq!(new_target(Some(local), true, false, false), Target::Here);
        assert_eq!(new_target(Some(local), false, true, true), Target::Here);
    }
    let dir = tempfile::tempdir().unwrap();
    let cfg = dir.path().join("config.json");
    std::fs::write(&cfg, r#"{"defaultMachine": "LOCAL"}"#).unwrap();
    let read =
        crate::config::Config::section_at::<Option<String>>(&cfg, "defaultMachine").flatten();
    assert_eq!(effective_host(None, read.as_deref()), Some("LOCAL"));
    assert_eq!(new_target(effective_host(None, read.as_deref()), true, false, false), Target::Here);
}
