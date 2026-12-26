use super::*;
fn fixture() -> (tempfile::TempDir, Authority, Authority) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("os-account/.acpmux/machine-consent");
    let a = Authority { root: root.clone(), legacy: dir.path().join("tag-a"), own: false };
    let b = Authority { root, legacy: dir.path().join("tag-b"), own: false };
    (dir, a, b)
}
#[test]
fn tags_share_enrollment_and_live_grants_and_revocation() {
    let (_dir, a, b) = fixture();
    assert_eq!(b.status()["consentRequired"], false);
    a.enroll().unwrap();
    assert_eq!(b.status()["consentRequired"], true);
    assert_eq!(b.status()["consent"]["screen"], "none");
    a.set("screen", true).unwrap();
    assert_eq!(b.status()["consent"]["screen"], "granted");
    b.set("screen", false).unwrap();
    assert_eq!(a.status()["consent"]["screen"], "none");
    assert_eq!(a.status()["consentRequired"], true);
}
/// A process the daemon spawns while a change holds the lock shares the lock's open file
/// description from its fork until its exec. The change must release the lock anyway.
#[cfg(unix)]
#[test]
fn a_change_releases_its_lock_while_a_spawned_child_holds_a_copy() {
    let (_dir, a, b) = fixture();
    a.enroll().unwrap();
    let held = a.lock().unwrap();
    let inherited = held.0.try_clone().unwrap();
    drop(held);
    b.set("screen", true).unwrap();
    assert_eq!(a.status()["consent"]["screen"], "granted");
    drop(inherited);
}
#[test]
fn own_branch_state_carries_requirement_never_grants() {
    let (_dir, a, b) = fixture();
    std::fs::create_dir_all(&a.legacy).unwrap();
    std::fs::write(
        a.legacy.join("consent.json"),
        b"{\"screen\":\"granted\",\"control\":\"granted\"}",
    )
    .unwrap();
    assert_eq!(a.status()["consentRequired"], true);
    assert_eq!(b.status()["consentRequired"], true);
    assert_eq!(b.status()["consent"]["screen"], "none");
}
#[test]
fn refusal_is_shared_but_does_not_grant_or_enroll() {
    let (_dir, a, b) = fixture();
    a.refused("screen").unwrap();
    let status = b.status();
    assert_eq!(status["consentRequired"], false);
    assert_eq!(status["lastRefusal"]["surface"], "screen");
    assert_eq!(status["consent"]["screen"], "none");
    assert!(a.refused("anything").is_err());
}
#[cfg(unix)]
#[test]
fn authority_files_are_private_and_symlink_authority_fails_closed() {
    use std::os::unix::fs::{MetadataExt, symlink};
    let (dir, a, b) = fixture();
    a.enroll().unwrap();
    a.set("control", true).unwrap();
    a.refused("control").unwrap();
    assert_eq!(std::fs::metadata(&a.root).unwrap().mode() & 0o777, 0o700);
    for name in ["enrolled.json", "consent.json", "refusal.json"] {
        assert_eq!(std::fs::metadata(a.root.join(name)).unwrap().mode() & 0o777, 0o600);
    }
    let linked = dir.path().join("link");
    symlink(&a.root, &linked).unwrap();
    let attacker = Authority { root: linked, legacy: b.legacy, own: false };
    assert_eq!(attacker.status()["consentRequired"], true);
    assert_eq!(attacker.status()["consent"]["control"], "none");
}
#[cfg(unix)]
#[test]
fn redirected_parent_is_refused_even_when_authority_does_not_exist() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let destination = dir.path().join("elsewhere");
    std::fs::create_dir(&destination).unwrap();
    let parent = dir.path().join(".acpmux");
    symlink(destination, &parent).unwrap();
    let authority = Authority {
        root: parent.join("machine-consent"),
        legacy: dir.path().join("tag"),
        own: false,
    };
    assert!(authority.enroll().is_err());
    assert!(authority.set("screen", true).is_err());
    assert_eq!(authority.status()["consentRequired"], true);
    assert_eq!(authority.status()["consent"]["screen"], "none");
}
#[test]
fn existing_marker_retries_file_and_parent_durability() {
    use std::cell::RefCell;
    let (_dir, a, _) = fixture();
    let first = a.enroll_with_sync(false, |_| anyhow::bail!("injected interrupted flush"));
    assert!(first.is_err());
    assert!(a.root.join("enrolled.json").exists());
    let seen = RefCell::new(Vec::new());
    a.enroll_with_sync(false, |path| {
        seen.borrow_mut().push(path.to_owned());
        Ok(())
    })
    .unwrap();
    let mut expected = vec![a.root.join("enrolled.json")];
    expected.extend(a.root.ancestors().take(3).map(Path::to_owned));
    assert_eq!(*seen.borrow(), expected);
}

#[test]
fn a_sign_in_join_requires_consent_from_elsewhere_and_keeps_the_macs_own_computer_use() {
    let (_dir, a, b) = fixture();
    a.enroll_as(true).unwrap();
    // What reaches this Mac from elsewhere still needs the consent.
    assert_eq!(b.status()["consentRequired"], true);
    assert_eq!(b.status()["consent"]["control"], "none");
    // The Mac's own sessions keep computer use, on every tag.
    assert!(a.required_only_by_sign_in() && b.required_only_by_sign_in());
    // Signing in again changes nothing.
    b.enroll_as(true).unwrap();
    assert!(a.required_only_by_sign_in());
    // A consent the person set (granted or taken back) is theirs: the gate is as it always was.
    a.set("control", false).unwrap();
    assert!(!a.required_only_by_sign_in());
}
#[test]
fn any_other_join_makes_the_requirement_the_one_it_always_was() {
    let (_dir, a, b) = fixture();
    a.enroll_as(true).unwrap();
    b.enroll().unwrap();
    assert!(!a.required_only_by_sign_in());
    // A later sign-in never turns it back.
    a.enroll_as(true).unwrap();
    assert!(!b.required_only_by_sign_in());
    // Never enrolled: nothing is required, so nothing is kept by sign-in either.
    let (_dir, fresh, _) = fixture();
    assert!(!fresh.required_only_by_sign_in());
    assert_eq!(fresh.status()["consentRequired"], false);
}

#[test]
fn after_a_sign_in_join_a_local_computer_use_call_passes_and_one_from_elsewhere_does_not() {
    let (_dir, a, b) = fixture();
    a.enroll_as(true).unwrap();
    // The Mac's own Computer Use: nothing is required of it, on every tag.
    for authority in [&a, &b] {
        let local = authority.status_for(true);
        assert_eq!(local["consentRequired"], false, "{local}");
        assert_eq!(local["localComputerUse"], "keptBySignIn");
    }
    // What reaches this Mac from elsewhere (a hand, the hub) still needs the consent.
    let elsewhere = a.status_for(false);
    assert_eq!(elsewhere, a.status());
    assert_eq!(elsewhere["consentRequired"], true);
    // A consent the person set is theirs: the local use is gated by it, as it always was.
    a.set("screen", true).unwrap();
    let local = a.status_for(true);
    assert_eq!(local["consentRequired"], true);
}

#[test]
fn a_join_the_person_made_gates_the_macs_own_computer_use_as_before() {
    let (_dir, a, _b) = fixture();
    a.enroll().unwrap();
    let local = a.status_for(true);
    assert_eq!(local["consentRequired"], true);
    assert!(local.get("localComputerUse").is_none());
    // Never joined: nothing is required either way.
    let (_dir, fresh, _) = fixture();
    assert_eq!(fresh.status_for(true), fresh.status());
}
/// "Control for my other machines signed in to this account": off after a sign-in join, granted
/// and revoked only by a set, and any answer is recorded so the machine is asked once.
#[test]
fn signed_in_machines_is_off_by_default_and_answered_once() {
    let (_dir, a, b) = fixture();
    a.enroll_as(true).unwrap();
    let status = b.status();
    assert_eq!(status["consent"]["signedInMachines"], "none", "signing in grants nothing");
    assert!(status["consent"]["signedInMachinesAnsweredAt"].is_null(), "not asked yet");
    a.refused_from(crate::machine_record::SIGNED_IN_MACHINES, Some("studio")).unwrap();
    let status = b.status();
    assert_eq!(status["lastRefusal"]["surface"], "signedInMachines");
    assert_eq!(status["lastRefusal"]["from"], "studio");
    assert_eq!(status["consent"]["signedInMachines"], "none", "a refusal grants nothing");
    // Not now: still off, and answered.
    b.set_as("signedInMachines", false, Some("user-1".into())).unwrap();
    let status = a.status();
    assert_eq!(status["consent"]["signedInMachines"], "none");
    assert!(status["consent"]["signedInMachinesAnsweredAt"].is_string());
    // Allow, then Off again: revocable on this machine.
    a.set_as("signedInMachines", true, Some("user-1".into())).unwrap();
    assert_eq!(b.status()["consent"]["signedInMachines"], "granted");
    assert_eq!(b.status()["consent"]["control"], "none", "it is not control from elsewhere");
    b.set_as("signedInMachines", false, Some("user-1".into())).unwrap();
    assert_eq!(a.status()["consent"]["signedInMachines"], "none");
}
/// A consent file an older build wrote (no signedInMachines) reads as off, and its other grants
/// keep.
#[test]
fn an_older_consent_file_reads_signed_in_machines_as_off() {
    let (_dir, a, _b) = fixture();
    a.enroll().unwrap();
    crate::config::write_atomic(
        &a.root.join("consent.json"),
        b"{\"screen\":\"granted\",\"control\":\"none\"}",
    )
    .unwrap();
    let status = a.status();
    assert_eq!(status["consent"]["screen"], "granted");
    assert_eq!(status["consent"]["signedInMachines"], "none");
}
/// The grant names the account it was given for, and no grant goes without one.
#[test]
fn a_signed_in_machines_grant_names_its_account() {
    let (_dir, a, b) = fixture();
    a.enroll_as(true).unwrap();
    assert!(a.set_as("signedInMachines", true, None).is_err(), "no account, nothing to allow");
    assert_eq!(b.status()["consent"]["signedInMachines"], "none");
    a.set_as("signedInMachines", true, Some("user-1".into())).unwrap();
    assert_eq!(b.status()["consent"]["signedInMachinesUser"], "user-1");
}
/// After a switch to another account, an earlier account's grant, answer and pending ask read as
/// never given: nothing is granted, the app shows no old ask, and the next request asks again.
#[test]
fn a_switch_to_another_account_reads_signed_in_machines_as_unasked() {
    let (_dir, a, b) = fixture();
    a.enroll_as(true).unwrap();
    a.refused_by("signedInMachines", Some("studio"), Some("user-1")).unwrap();
    a.set_as("signedInMachines", true, Some("user-1".into())).unwrap();
    let mine = for_account(b.status(), Some("user-1"));
    assert_eq!(mine["consent"]["signedInMachines"], "granted");
    assert_eq!(mine["lastRefusal"]["user"], "user-1");
    let other = for_account(b.status(), Some("user-2"));
    assert_eq!(other["consent"]["signedInMachines"], "none", "another account's grant");
    assert!(
        other["consent"]["signedInMachinesAnsweredAt"].is_null(),
        "and answer, are not this one's"
    );
    assert!(other["lastRefusal"].is_null(), "another account's ask is not shown");
    let none = for_account(b.status(), None);
    assert_eq!(none["consent"]["signedInMachines"], "none", "no account, nothing granted");
    // Screen and control, and asks for them, are not the account's.
    a.set("screen", true).unwrap();
    a.refused("control").unwrap();
    let other = for_account(b.status(), Some("user-2"));
    assert_eq!(other["consent"]["screen"], "granted");
    assert_eq!(other["lastRefusal"]["surface"], "control");
}

/// Joining is the Control consent for the person's own machines (Leo, 2026-11-22: "who's gonna
/// walk over and click allow on a headless mac mini"); their Off here still wins, and anyone
/// else still needs a grant.
mod own_machines {
    use super::*;
    use crate::machine_record::{Requester, joined_consent_allows};

    #[test]
    fn own_machine_with_no_consent_row_is_allowed() {
        let (_dir, a, _b) = fixture();
        a.enroll().unwrap();
        let status = a.status();
        assert_eq!(status["consentRequired"], true);
        assert!(joined_consent_allows(&status, "control", Requester::OwnMachine));
        assert!(joined_consent_allows(&status, "screen", Requester::OwnMachine));
    }

    #[test]
    fn own_machine_with_an_explicit_revoke_is_refused() {
        let (_dir, a, b) = fixture();
        a.enroll().unwrap();
        a.set("control", false).unwrap();
        // Shared across tags: the Off made through one is read by every other.
        let status = b.status();
        assert_eq!(status["consent"]["controlLocal"], false);
        assert!(!joined_consent_allows(&status, "control", Requester::OwnMachine));
        // Only Control was turned off.
        assert!(joined_consent_allows(&status, "screen", Requester::OwnMachine));
        // Turned on again, it is a grant.
        a.set("control", true).unwrap();
        assert!(joined_consent_allows(&b.status(), "control", Requester::OwnMachine));
    }

    #[test]
    fn another_account_is_refused_without_a_grant() {
        let (_dir, a, _b) = fixture();
        a.enroll().unwrap();
        assert!(!joined_consent_allows(&a.status(), "control", Requester::Other));
        // A grant for another surface is no Control grant.
        a.set("screen", true).unwrap();
        assert!(!joined_consent_allows(&a.status(), "control", Requester::Other));
        a.set("control", true).unwrap();
        assert!(joined_consent_allows(&a.status(), "control", Requester::Other));
    }

    #[test]
    fn a_file_an_older_build_wrote_reads_as_never_set() {
        let (_dir, a, _b) = fixture();
        a.enroll().unwrap();
        a.prepare().unwrap();
        std::fs::write(
            a.root.join("consent.json"),
            b"{\"screen\":\"granted\",\"control\":\"none\"}",
        )
        .unwrap();
        let status = a.status();
        assert!(joined_consent_allows(&status, "control", Requester::OwnMachine));
        assert!(!joined_consent_allows(&status, "control", Requester::Other));
    }

    #[test]
    fn a_machine_never_joined_requires_nothing() {
        let (_dir, a, _b) = fixture();
        assert!(joined_consent_allows(&a.status(), "control", Requester::Other));
    }
}

#[cfg(unix)]
#[test]
fn a_symlinked_supervised_home_is_accepted_at_its_real_path() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let account = dir.path().join("account");
    let real = account.join(".acpmux-supervised/hb");
    std::fs::create_dir_all(&real).unwrap();
    symlink(&real, account.join(".acpmux")).unwrap();
    let resolved = crate::config::resolve_supervised_home(&account);
    assert_eq!(resolved, std::fs::canonicalize(&real).unwrap());
    let authority = Authority {
        root: resolved.join("machine-consent"),
        legacy: dir.path().join("tag"),
        own: false,
    };
    authority.enroll().unwrap();
    // The consent lives where ~/.acpmux/machine-consent reaches.
    assert!(account.join(".acpmux/machine-consent/enrolled.json").exists());
}

#[cfg(unix)]
#[test]
fn a_symlinked_home_outside_the_supervised_home_stays_refused() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let account = dir.path().join("account");
    let foreign = dir.path().join("elsewhere");
    std::fs::create_dir_all(&account).unwrap();
    std::fs::create_dir_all(&foreign).unwrap();
    symlink(&foreign, account.join(".acpmux")).unwrap();
    // Not under .acpmux-supervised: left unresolved, and the consent check refuses it.
    let resolved = crate::config::resolve_supervised_home(&account);
    assert_eq!(resolved, account.join(".acpmux"));
    let authority = Authority {
        root: resolved.join("machine-consent"),
        legacy: dir.path().join("tag"),
        own: false,
    };
    assert!(authority.enroll().is_err());
    // A link to a sibling of the supervised folder, or a nested one, is foreign too.
    std::fs::create_dir_all(account.join(".acpmux-supervised/hb/inner")).unwrap();
    std::fs::remove_file(account.join(".acpmux")).unwrap();
    symlink(account.join(".acpmux-supervised/hb/inner"), account.join(".acpmux")).unwrap();
    assert_eq!(crate::config::resolve_supervised_home(&account), account.join(".acpmux"));
}

/// A development build beside the person's own app: every home on one account.
fn homes(account: &std::path::Path, key: &str) -> [PathBuf; 3] {
    [
        account.join(".acpmux/builds").join(key),
        account.join(".cmux/chief").join(key).join("acpmux"),
        account.join(".cmux/chief").join(format!("{key}@work")).join("acpmux"),
    ]
}

#[test]
fn a_development_builds_change_leaves_the_accounts_files_untouched() {
    let dir = tempfile::tempdir().unwrap();
    let account = dir.path();
    let normal = Authority::of(account, account.join(".acpmux"));
    normal.enroll().unwrap();
    normal.set("screen", true).unwrap();
    let folder = account.join(".acpmux/machine-consent");
    let read = || -> std::collections::BTreeMap<String, Vec<u8>> {
        std::fs::read_dir(&folder)
            .unwrap()
            .map(|entry| entry.unwrap())
            .map(|e| (e.file_name().into_string().unwrap(), std::fs::read(e.path()).unwrap()))
            .collect()
    };
    let before = read();
    for home in homes(account, "com.cmuxterm.app.debug.openmac") {
        let dev = Authority::of(account, home.clone());
        assert_eq!(dev.status()["consent"]["screen"], "none", "{home:?} reads the account's grant");
        dev.enroll().unwrap();
        dev.set("control", true).unwrap();
        dev.set("screen", false).unwrap();
        dev.refused("control").unwrap();
        assert_eq!(read(), before, "{home:?} changed the account's consent");
    }
    assert!(account.join(".acpmux/builds/com.cmuxterm.app.debug.openmac/machine-consent").is_dir());
    assert_eq!(normal.status()["consent"]["screen"], "granted");
    assert_eq!(normal.status()["consent"]["control"], "none");
    normal.set("control", false).unwrap();
    let dev = Authority::of(account, account.join(".acpmux/builds/com.cmuxterm.app.debug.openmac"));
    assert_eq!(dev.status()["consent"]["control"], "granted", "two builds share one consent");
}

#[test]
fn a_development_builds_consent_starts_as_off() {
    use crate::machine_record::{Requester, joined_consent_allows};
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join(".acpmux/builds/com.cmuxterm.app.debug.openmac");
    let dev = Authority::of(dir.path(), home);
    for enrolled in [false, true] {
        if enrolled {
            dev.enroll_as(true).unwrap();
        }
        let status = dev.status();
        for surface in ["control", "screen"] {
            for who in [Requester::OwnMachine, Requester::Other] {
                assert!(
                    !joined_consent_allows(&status, surface, who),
                    "{surface} {who:?} {enrolled}"
                );
            }
        }
        // This Mac's own sessions keep their computer use, as on a Mac that joined nothing.
        assert_eq!(dev.status_for(true)["consentRequired"], false);
    }
    dev.set("control", true).unwrap();
    assert!(joined_consent_allows(&dev.status(), "control", Requester::OwnMachine));
    assert!(!joined_consent_allows(&dev.status(), "screen", Requester::OwnMachine));
}

#[test]
fn every_shipped_build_keeps_the_accounts_consent() {
    let dir = tempfile::tempdir().unwrap();
    let account = dir.path();
    let shared = account.join(".acpmux/machine-consent");
    let mut kept = vec![account.join(".acpmux"), account.join("anywhere"), PathBuf::new()];
    for key in [
        "com.cmuxterm.app",
        "com.cmuxterm.app.rc",
        "com.cmuxterm.app.nightly",
        "com.cmuxterm.app.nightly.cmux-next",
        "com.cmuxterm.app.staging",
        "com.example.other",
        "unbundled",
        "default",
    ] {
        kept.extend(homes(account, key));
    }
    // Inside a development build's home, or beside it, is not that home.
    kept.push(account.join(".acpmux/builds/com.cmuxterm.app.debug.a/agent"));
    kept.push(account.join(".acpmux/builds"));
    kept.push(account.join(".acpmux/builds/com.cmuxterm.app.debug.a/../../builds"));
    kept.push(account.join("elsewhere/.acpmux/builds/com.cmuxterm.app.debug.a"));
    for home in kept {
        let authority = Authority::of(account, home.clone());
        assert_eq!(authority.root(), shared, "{home:?}");
        assert!(!authority.is_own());
        assert_eq!(authority.status()["consentRequired"], false, "{home:?}");
        assert!(authority.status()["consent"]["controlLocal"].is_null(), "{home:?}");
    }
    for key in [
        "com.cmuxterm.app.debug",
        "com.cmuxterm.app.debug.a",
        "com.cmuxterm.app.debug--a",
        "com.cmuxterm.app.staging.a",
        "com.cmuxterm.app.nightly.side-openmac-0a1b2c",
        "com.cmuxterm.app.nightly.side-openmac-0a1b2c--cmux-next",
    ] {
        for home in homes(account, key) {
            let root = account.join(".acpmux/builds").join(key).join("machine-consent");
            assert_eq!(Authority::of(account, home).root(), root);
        }
    }
}
