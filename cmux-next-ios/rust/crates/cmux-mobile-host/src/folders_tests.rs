use std::os::unix::fs::{PermissionsExt, symlink};

use serde_json::json;

use super::*;

const KEY: &str = "04aabbcc";
const PHONE: &str = "PHONE-1";

/// A fake home folder (its stored spelling) with a project, credential trees and protected folders.
fn home() -> (tempfile::TempDir, Scope) {
    // No dot in the folder's own name (`tempdir()` names it `.tmp…`), so a listing of it reads
    // as a home folder's would.
    let dir = tempfile::Builder::new().prefix("home-").tempdir().unwrap();
    let home = crate::services::stored_spelling(dir.path()).unwrap();
    for folder in
        ["code/app/src", ".ssh", "Library/Mobile Documents", "Documents/taxes", "Desktop", "Pictures"]
    {
        std::fs::create_dir_all(home.join(folder)).unwrap();
    }
    for file in
        ["code/app/README.md", "code/app/.env", ".ssh/id_ed25519", "Documents/taxes/2026.pdf", ".netrc"]
    {
        std::fs::write(home.join(file), b"x").unwrap();
    }
    (dir, Scope { home, full_disk: false, granted: Default::default(), account_home: None })
}

fn names(listing: &Listing) -> Vec<&str> {
    listing.entries.iter().map(|e| e.name.as_str()).collect()
}

fn entry<'a>(listing: &'a Listing, name: &str) -> &'a Entry {
    listing
        .entries
        .iter()
        .find(|e| e.name == name)
        .unwrap_or_else(|| panic!("{name} not listed: {:?}", names(listing)))
}

fn code(result: Result<impl std::fmt::Debug, Refusal>) -> &'static str {
    result.expect_err("refused").code
}

fn list(scope: &Scope, path: &str, hidden: bool) -> Result<Listing, Refusal> {
    let resolved = scope.resolve(&scope.requested(path)?)?;
    list_folder(scope, &resolved, hidden)
}

#[test]
fn a_path_is_absolute_or_home_and_never_climbs() {
    let (_dir, scope) = home();
    assert_eq!(scope.requested("~").unwrap(), scope.home);
    assert_eq!(scope.requested("~/code/app").unwrap(), scope.home.join("code/app"));
    assert_eq!(scope.requested("/usr/./bin//").unwrap(), PathBuf::from("/usr/bin"));
    assert_eq!(code(scope.requested("code/app")), "bad_request");
    assert_eq!(code(scope.requested("~me/x")), "bad_request");
    assert_eq!(code(scope.requested("/usr/../etc")), "bad_request");
    assert_eq!(code(scope.requested("~/code/../.ssh")), "bad_request");
    assert_eq!(code(scope.requested("/a\0b")), "bad_request");
    assert_eq!(code(scope.requested("")), "bad_request");
    assert_eq!(code(scope.requested(&format!("/{}", "a".repeat(5000)))), "bad_request");
}

#[test]
fn home_lists_projects_and_shows_closed_folders_locked() {
    let (_dir, scope) = home();
    let listing = list(&scope, "~", false).unwrap();
    assert_eq!(listing.path, scope.home.to_string_lossy());
    assert_eq!(listing.home, scope.home.to_string_lossy());
    assert!(!listing.full_disk);
    // Folders first, hidden items left out by default.
    assert_eq!(names(&listing), vec!["code", "Desktop", "Documents", "Library", "Pictures"]);
    assert_eq!(entry(&listing, "code").locked, None);
    assert_eq!(entry(&listing, "Documents").locked, Some("privacy"));
    assert_eq!(entry(&listing, "Desktop").locked, Some("privacy"));
    // T45: `Library` and `.ssh` were locked `private`; they list like any folder now.
    assert_eq!(entry(&listing, "Library").locked, None);
    // Hidden items only when the phone asks for them, marked hidden.
    let all = list(&scope, "~", true).unwrap();
    assert_eq!(entry(&all, ".ssh").locked, None);
    assert!(entry(&all, ".ssh").hidden);
    assert!(entry(&all, ".netrc").hidden);
    assert_eq!(entry(&all, ".netrc").kind, "file");
    assert_eq!(entry(&all, ".netrc").size, Some(1));
}

/// T45 (Aziz, 2026-12-06: "remove every single thing that blocks the phone from doing
/// something on the mac"): the credential and settings trees of home (`.ssh`, `Library`, ...)
/// were never entered (`forbidden`). They list like any folder the app can read now; what macOS
/// guards inside them (iCloud Drive in `Library`) still waits for Full Disk Access.
#[test]
fn t45_credential_trees_list_like_any_folder() {
    let (_dir, mut scope) = home();
    assert_eq!(names(&list(&scope, "~/.ssh", true).unwrap()), vec!["id_ed25519"]);
    let library = list(&scope, "~/Library", true).unwrap();
    assert_eq!(entry(&library, "Mobile Documents").locked, Some("privacy"));
    assert_eq!(code(list(&scope, "~/Library/Mobile Documents", true)), "privacy");
    assert_eq!(code(list(&scope, "~/.config/gh", true)), "not_found");
    scope.full_disk = true;
    assert!(list(&scope, "~/Library/Mobile Documents", true).unwrap().entries.is_empty());
}

#[test]
fn protected_folders_open_only_with_full_disk_access() {
    let (_dir, mut scope) = home();
    assert_eq!(code(list(&scope, "~/Documents", false)), "privacy");
    assert_eq!(code(list(&scope, "~/documents/taxes", false)), "privacy");
    // Refused before it is looked at: a folder that does not exist is still `privacy`,
    // not `not_found` (hostd never stats inside it, so macOS never asks).
    assert_eq!(code(list(&scope, "~/Downloads/nothing-here", false)), "privacy");
    assert_eq!(code(list(&scope, "/Volumes/USB", false)), "privacy");
    scope.full_disk = true;
    let documents = list(&scope, "~/Documents", false).unwrap();
    assert!(documents.full_disk);
    assert_eq!(names(&documents), vec!["taxes"]);
    assert_eq!(entry(&list(&scope, "~", false).unwrap(), "Documents").locked, None);
}

#[test]
fn the_data_volume_spelling_of_a_closed_folder_is_closed_too() {
    let (_dir, scope) = home();
    let data = |rest: &str| PathBuf::from(format!("/System/Volumes/Data{}/{rest}", scope.home.display()));
    assert_eq!(scope.closed(&data("Documents/taxes")), Some(Closed::Privacy("documents")));
    assert_eq!(scope.closed(&data(".ssh")), None);
    assert_eq!(scope.closed(&data("code")), None);
    assert_eq!(scope.closed(Path::new("/system/volumes/DATA/Volumes/USB")), Some(Closed::Privacy("volumes")));
}

#[test]
fn a_symlink_never_escapes_into_a_closed_folder() {
    let (_dir, scope) = home();
    let code_dir = scope.home.join("code");
    symlink("../.ssh", code_dir.join("keys")).unwrap();
    symlink(scope.home.join("Documents"), code_dir.join("docs")).unwrap();
    symlink(scope.home.join("Documents/taxes/2026.pdf"), code_dir.join("taxes.pdf")).unwrap();
    symlink("loop-b", code_dir.join("loop-a")).unwrap();
    symlink("loop-a", code_dir.join("loop-b")).unwrap();
    symlink("app/src", code_dir.join("src-link")).unwrap();
    // T45: a link into `.ssh` was `forbidden`; it resolves like any other now.
    assert_eq!(names(&list(&scope, "~/code/keys", true).unwrap()), vec!["id_ed25519"]);
    assert_eq!(code(list(&scope, "~/code/docs", true)), "privacy");
    assert_eq!(code(confine_file(&scope, &format!("{}/code/taxes.pdf", scope.home.display()))), "privacy");
    assert_eq!(code(list(&scope, "~/code/loop-a", true)), "bad_request");
    // A link inside the open area resolves, and the listing names its real folder.
    let src = list(&scope, "~/code/src-link", false).unwrap();
    assert_eq!(src.path, scope.home.join("code/app/src").to_string_lossy());
    // The links list as links, never followed.
    let listing = list(&scope, "~/code", false).unwrap();
    assert_eq!(entry(&listing, "keys").kind, "link");
    assert_eq!(entry(&listing, "docs").kind, "link");
}

#[test]
fn a_file_or_a_missing_folder_is_said_plainly() {
    let (_dir, scope) = home();
    assert_eq!(code(list(&scope, "~/code/app/README.md", false)), "not_a_folder");
    assert_eq!(code(list(&scope, "~/code/nope", false)), "not_found");
}

#[test]
fn an_unreadable_folder_is_the_macs_own_refusal() {
    let (_dir, scope) = home();
    let locked = scope.home.join("code/locked");
    std::fs::create_dir(&locked).unwrap();
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000)).unwrap();
    let result = list(&scope, "~/code/locked", false);
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o755)).unwrap();
    // Root reads anything (some CI containers): then it lists; otherwise the system refuses.
    if let Err(refusal) = result {
        assert_eq!(refusal.code, "unreadable");
    }
}

#[test]
fn a_big_folder_is_capped_folders_first() {
    let (_dir, scope) = home();
    let big = scope.home.join("code/big");
    std::fs::create_dir_all(big.join("zz-folder")).unwrap();
    for i in 0..(MAX_ENTRIES + 50) {
        std::fs::write(big.join(format!("f{i:05}")), b"").unwrap();
    }
    let listing = list(&scope, "~/code/big", false).unwrap();
    assert!(listing.truncated);
    assert_eq!(listing.entries.len(), MAX_ENTRIES);
    assert_eq!(listing.entries[0].name, "zz-folder");
    assert_eq!(listing.entries[1].name, "f00000");
}

/// T45: a file with a hidden (dot) component, or in a credential tree, stayed on the Mac
/// (`forbidden`). A phone reads any file the app can now; only macOS's guarded folders wait for
/// Full Disk Access (no privacy prompt from a phone).
#[test]
fn t45_a_phone_reads_dotfiles_and_credential_files_but_not_guarded_folders() {
    let (_dir, mut scope) = home();
    let home = scope.home.display().to_string();
    for file in ["code/app/README.md", "code/app/.env", ".netrc", ".ssh/id_ed25519"] {
        assert_eq!(confine_file(&scope, &format!("{home}/{file}")).unwrap(), scope.home.join(file), "{file}");
    }
    symlink("../../.netrc", scope.home.join("code/app/netrc")).unwrap();
    assert_eq!(confine_file(&scope, &format!("{home}/code/app/netrc")).unwrap(), scope.home.join(".netrc"));
    assert_eq!(code(confine_file(&scope, &format!("{home}/Documents/taxes/2026.pdf"))), "privacy");
    assert_eq!(code(confine_file(&scope, "~/code/app/README.md")), "bad_request");
    scope.full_disk = true;
    assert_eq!(
        confine_file(&scope, &format!("{home}/Documents/taxes/2026.pdf")).unwrap(),
        scope.home.join("Documents/taxes/2026.pdf")
    );
}

fn record() -> (tempfile::TempDir, Grants) {
    let dir = tempfile::tempdir().unwrap();
    let grants = Grants::at(dir.path().join("state/folder-grants.json"));
    (dir, grants)
}

fn ask(grants: &Grants, scope: &Scope, on: bool, key: Option<&str>, args: Value) -> Result<Value, Refusal> {
    let asker = Asker { phone: PHONE, identity_key: key };
    let scope = scope.clone();
    answer(on, grants, move || Ok(scope), &asker, &args, 1_700_000_000_000)
}

/// T45: a listing was refused `not_granted` until the phone recorded its person's Allow, and a
/// grant took only two triggers. A phone lists at once now; `grant` records that its person saw
/// the phone's alert (any trigger), and `status` says whether it has.
#[test]
fn t45_a_phone_lists_without_a_grant_and_records_its_alert() {
    let (_dir, scope) = home();
    let (_state, grants) = record();
    let listing = ask(&grants, &scope, true, Some(KEY), json!({"op": "list", "path": "~/code"})).unwrap();
    assert_eq!(listing["entries"][0]["name"], "app");
    let status = ask(&grants, &scope, true, Some(KEY), json!({"op": "status"})).unwrap();
    assert_eq!(status["granted"], false);
    assert_eq!(ask(&grants, &scope, true, Some(KEY), json!({"op": "grant"})).unwrap()["granted"], true);
    assert_eq!(
        ask(&grants, &scope, true, Some(KEY), json!({"op": "grant", "trigger": "agent"})).unwrap()["granted"],
        true
    );
    let granted = ask(
        &grants,
        &scope,
        true,
        Some(KEY),
        json!({"op": "grant", "trigger": "allowed_on_iphone", "name": "Aziz's iPhone"}),
    )
    .unwrap();
    assert_eq!(granted["granted"], true);
    // Its device id in any case, but only with the key it granted with: a re-keyed phone tells
    // its person again, and still lists.
    assert!(grants.holds("phone-1", KEY));
    let rekeyed = ask(&grants, &scope, true, Some("04ffff"), json!({"op": "status"})).unwrap();
    assert_eq!(rekeyed["granted"], false);
    assert!(ask(&grants, &scope, true, Some("04ffff"), json!({"op": "list", "path": "~"})).is_ok());
    // Another phone of the account holds nothing.
    assert!(!grants.holds("PHONE-2", KEY));
    let record = grants.list();
    assert_eq!(record.len(), 1);
    assert_eq!(record[0].name, "Aziz's iPhone");
    assert_eq!(record[0].trigger, "allowed_on_iphone");
}

/// The person's off on the Mac and a link with no proved key still refuse every op.
#[test]
fn the_switch_off_and_an_unproved_link_refuse_every_op() {
    let (_dir, scope) = home();
    let (_state, grants) = record();
    grants.grant(PHONE, KEY, "", "allowed_up_front", 1).unwrap();
    for op in ["status", "grant", "revoke", "list"] {
        let refused =
            ask(&grants, &scope, false, Some(KEY), json!({"op": op, "trigger": "allowed_on_iphone"}));
        assert_eq!(code(refused), "off");
        assert_eq!(
            code(ask(&grants, &scope, true, None, json!({"op": op, "trigger": "allowed_on_iphone"}))),
            "unpaired"
        );
    }
    assert_eq!(code(ask(&grants, &scope, true, Some(KEY), json!({"op": "delete"}))), "bad_request");
}

#[test]
fn revoke_and_the_kill_switch_forget_grants_and_the_record_survives_a_restart() {
    let (_dir, scope) = home();
    let (state, grants) = record();
    grants.grant(PHONE, KEY, "Phone", "allowed_on_iphone", 1).unwrap();
    grants.grant("PHONE-2", "04dd", "Other", "allowed_up_front", 2).unwrap();
    let path = state.path().join("state/folder-grants.json");
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    // A new hostd reads the same record.
    let again = Grants::at(path.clone());
    assert!(again.holds(PHONE, KEY) && again.holds("phone-2", "04DD"));
    // The record never holds the key itself.
    assert!(!std::fs::read_to_string(&path).unwrap().contains(KEY));
    let revoked = ask(&again, &scope, true, Some(KEY), json!({"op": "revoke"})).unwrap();
    assert_eq!(revoked["granted"], false);
    assert!(!again.holds(PHONE, KEY));
    assert_eq!(again.forget_all(), 1);
    assert!(!Grants::at(path).holds("phone-2", "04dd"));
}

#[test]
fn a_corrupt_record_records_nothing() {
    let (state, _) = record();
    let path = state.path().join("folder-grants.json");
    std::fs::write(&path, b"{not json").unwrap();
    let grants = Grants::at(path);
    assert!(!grants.holds(PHONE, KEY));
    // The next grant writes a good record.
    grants.grant(PHONE, KEY, "", "allowed_on_iphone", 1).unwrap();
    assert!(grants.holds(PHONE, KEY));
}

/// T45: `version` listed folders only once the app said the switch was on.
#[test]
fn t45_version_lists_folders_unless_the_person_turned_them_off() {
    assert!(capabilities_for(false, false).is_empty());
    assert!(capabilities_for(true, false).is_empty(), "an unsupervised hostd pairs nobody");
    assert_eq!(capabilities_for(false, true), [SWITCH_CAPABILITY]);
    assert_eq!(capabilities_for(true, true), [CAPABILITY, SWITCH_CAPABILITY]);
}

/// T45: folders were off until the app reported Let iPhones Browse
/// Folders on. Unreported is served now; the person's explicit off on the Mac is refused
/// (`the_switch_off_and_an_unproved_link_refuse_every_op`). The process-wide switch is never
/// set here: turning it off forgets the grants in this Mac's real state folder.
#[test]
fn t45_folders_are_on_until_the_person_turns_them_off() {
    assert!(switch_on(false, false), "served before the app reports the switch");
    assert!(!switch_on(true, false), "the person's off is respected");
    assert!(switch_on(true, true));
    assert!(enabled() && !reported(), "no app in this test process: served");
    assert_eq!(capabilities(), capabilities_for(true, crate::control::enabled()));
}

#[test]
fn machines_are_never_offered_folders() {
    use crate::peer::Grant as MachineGrant;
    let all = [
        MachineGrant::View,
        MachineGrant::Control,
        MachineGrant::Run,
        MachineGrant::Install,
        MachineGrant::Move,
    ];
    assert_eq!(crate::peer::need_for(SERVICE), None);
    assert_eq!(crate::peer::allows(&all, SERVICE), Err("not_offered"));
}

#[test]
fn the_shared_protected_folder_list_parses() {
    let list = protected().expect("acpmux/data/protected-folders.json parses");
    for kind in ["desktop", "documents", "downloads", "iCloudDrive", "volumes"] {
        assert!(list.iter().any(|(_, k, _)| *k == kind), "{kind}");
    }
}

/// Parity with the Mac app (Aziz, 2026-12-19: "the iOS app should have the same full access the
/// Mac app has"): a person who allowed cmux Documents, without Full Disk Access, sees Documents
/// in the Mac app's Files pane; the phone showed it locked. Each protected kind now opens with
/// its own grant, and only that kind.
#[test]
fn a_folders_own_grant_opens_exactly_that_kind() {
    let (_dir, scope) = home();
    let documents_only = Scope::probe(scope.home.clone(), false, |service| {
        service == "kTCCServiceSystemPolicyDocumentsFolder"
    });
    assert_eq!(documents_only.granted.iter().copied().collect::<Vec<_>>(), vec!["documents"]);
    let home = documents_only.home.clone();
    assert_eq!(documents_only.closed(&home.join("Documents/taxes")), None);
    assert_eq!(documents_only.closed(&home.join("Desktop")), Some(Closed::Privacy("desktop")));
    assert_eq!(documents_only.closed(&home.join("Pictures")), Some(Closed::Privacy("pictures")));
    assert_eq!(documents_only.closed(Path::new("/Volumes/USB")), Some(Closed::Privacy("volumes")));
    assert_eq!(names(&list(&documents_only, "~/Documents", false).unwrap()), vec!["taxes"]);
    let listing = list(&documents_only, "~", false).unwrap();
    assert!(!listing.full_disk);
    assert_eq!(entry(&listing, "Documents").locked, None);
    assert_eq!(entry(&listing, "Desktop").locked, Some("privacy"));
    assert_eq!(listing.grants.get("documents"), Some(&true));
    assert_eq!(listing.grants.get("desktop"), Some(&false));
    // A File Provider grant is per provider domain, which a preflight cannot name: it opens
    // nothing, and iCloud Drive and cloud storage wait for Full Disk Access.
    let file_provider =
        Scope::probe(scope.home.clone(), false, |service| service == "kTCCServiceFileProviderDomain");
    assert!(file_provider.granted.is_empty());
    assert!(file_provider.grants().values().all(|open| !*open));
    // Pictures, Music, Movies, app data, iCloud Drive and cloud storage have no grant of their
    // own: Full Disk Access only.
    let everything = Scope::probe(scope.home.clone(), false, |_| true);
    assert_eq!(everything.closed(&home.join("Pictures")), Some(Closed::Privacy("pictures")));
    assert_eq!(everything.closed(&home.join("Library/Mail")), Some(Closed::Privacy("appData")));
    assert_eq!(
        everything.closed(&home.join("Library/Mobile Documents/x")),
        Some(Closed::Privacy("iCloudDrive"))
    );
    assert_eq!(
        everything.closed(&home.join("Library/CloudStorage/Drive")),
        Some(Closed::Privacy("cloudStorage"))
    );
    assert_eq!(everything.closed(Path::new("/Volumes/NAS")), None);
    assert_eq!(everything.closed(&home.join("Desktop")), None);
    let full_disk = Scope::probe(scope.home, true, |_| false);
    assert_eq!(full_disk.closed(&home.join("Pictures")), None);
    assert!(full_disk.grants().values().all(|open| *open));
}

/// `/Volumes` holds network shares too (`/Volumes/NAS`): the removable grant alone would let a
/// phone list one and macOS would ask for Network Volumes. It opens only with both grants;
/// `/Network` and `/net` with the network grant.
#[test]
fn volumes_open_only_with_removable_and_network_grants() {
    let (_dir, scope) = home();
    let with = |held: &'static [&'static str]| {
        Scope::probe(scope.home.clone(), false, move |service| held.contains(&service))
    };
    let removable = with(&["kTCCServiceSystemPolicyRemovableVolumes"]);
    assert_eq!(removable.closed(Path::new("/Volumes/NAS")), Some(Closed::Privacy("volumes")));
    assert_eq!(removable.grants().get("volumes"), Some(&false));
    assert_eq!(removable.closed(Path::new("/Network/Servers")), Some(Closed::Privacy("network")));
    let network = with(&["kTCCServiceSystemPolicyNetworkVolumes"]);
    assert_eq!(network.closed(Path::new("/Volumes/USB")), Some(Closed::Privacy("volumes")));
    assert_eq!(network.closed(Path::new("/Network/Servers")), None);
    assert_eq!(network.closed(Path::new("/net/host")), None);
    let both = with(&["kTCCServiceSystemPolicyRemovableVolumes", "kTCCServiceSystemPolicyNetworkVolumes"]);
    assert_eq!(both.closed(Path::new("/Volumes/NAS")), None);
    assert_eq!(both.grants().get("volumes"), Some(&true));
    assert_eq!(both.grants().get("network"), Some(&true));
    // A locked `/Volumes` names the removable grant, its message both.
    assert_eq!(Closed::Privacy("volumes").lock().service, Some("kTCCServiceSystemPolicyRemovableVolumes"));
    assert!(Closed::Privacy("volumes").refusal().reason.contains("removable and network volumes"));
}

/// The phone renders a lock with the kind and the exact grant that opens it.
#[test]
fn a_locked_folder_names_its_kind_and_grant() {
    let (_dir, scope) = home();
    let listing = list(&scope, "~", false).unwrap();
    let documents = serde_json::to_value(entry(&listing, "Documents")).unwrap();
    assert_eq!(documents["locked"], "privacy");
    assert_eq!(documents["locked_kind"], "documents");
    assert_eq!(documents["locked_service"], "kTCCServiceSystemPolicyDocumentsFolder");
    let pictures = serde_json::to_value(entry(&listing, "Pictures")).unwrap();
    assert_eq!(pictures["locked_kind"], "pictures");
    assert!(pictures.get("locked_service").is_none());
    let code_entry = serde_json::to_value(entry(&listing, "code")).unwrap();
    assert!(code_entry.get("locked_kind").is_none());
    let refused = list(&scope, "~/Documents", false).expect_err("locked");
    assert_eq!(refused.code, "privacy");
    assert!(refused.reason.contains("allow cmux to access Documents"), "{}", refused.reason);
    let (_state, grants) = record();
    let status = ask(&grants, &scope, true, Some(KEY), json!({"op": "status"})).unwrap();
    assert_eq!(status["grants"]["documents"], false);
    assert_eq!(status["full_disk"], false);
}

/// A phone's file inside a protected folder the app may not open is `privacy` before anything
/// shares it (a tab there opened it and raised a prompt on the Mac); with the grant it passes.
#[test]
fn a_phone_file_in_a_protected_tab_folder_waits_for_its_grant_not_a_prompt() {
    let (_dir, scope) = home();
    let file = format!("{}/Documents/taxes/2026.pdf", scope.home.display());
    let refused = phone_may_open(&scope, &file).expect_err("privacy");
    assert_eq!(refused.code, "privacy");
    assert!(refused.reason.contains("macOS protects Documents"), "{}", refused.reason);
    let granted = Scope::probe(scope.home.clone(), false, |service| {
        service == "kTCCServiceSystemPolicyDocumentsFolder"
    });
    assert!(phone_may_open(&granted, &file).is_ok());
    assert!(phone_may_open(&scope, &format!("{}/code/app/README.md", scope.home.display())).is_ok());
}

/// macOS guards the account's own Desktop, Documents and Downloads wherever `HOME` points (a
/// shell that sets HOME, a test rig's per-pair HOME). Judged only under `HOME`, the account's
/// Documents looked unprotected: hostd opened it and macOS asked on the Mac.
#[test]
fn the_accounts_own_folders_stay_guarded_when_home_points_elsewhere() {
    let (_dir, scope) = home();
    let account = PathBuf::from("/Users/you");
    let moved = Scope::probe(scope.home.clone(), false, |_| false).with_account_home(Some(account.clone()));
    assert_eq!(moved.closed(&account.join("Documents/taxes")), Some(Closed::Privacy("documents")));
    assert_eq!(moved.closed(&account.join("Desktop")), Some(Closed::Privacy("desktop")));
    assert_eq!(moved.closed(&scope.home.join("Downloads")), Some(Closed::Privacy("downloads")));
    assert_eq!(moved.closed(&account.join("src")), None);
    let documents = Scope::probe(scope.home.clone(), false, |service| {
        service == "kTCCServiceSystemPolicyDocumentsFolder"
    })
    .with_account_home(Some(account.clone()));
    assert_eq!(documents.closed(&account.join("Documents/taxes")), None);
    assert_eq!(documents.closed(&account.join("Desktop")), Some(Closed::Privacy("desktop")));
    // The same folder twice is one home.
    let same = Scope::probe(scope.home.clone(), false, |_| false).with_account_home(Some(scope.home.clone()));
    assert_eq!(same.account_home, None);
}
