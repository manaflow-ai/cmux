use std::os::unix::fs::{PermissionsExt, symlink};

use serde_json::json;

use super::*;

const KEY: &str = "04aabbcc";
const PHONE: &str = "PHONE-1";

/// A fake home folder (its stored spelling) with a project, credential trees and protected folders.
fn home() -> (tempfile::TempDir, Scope) {
    // No dot in the folder's own name (`tempdir()` names it `.tmp…`): a hidden component would
    // close every file preview under it.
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
    (dir, Scope { home, full_disk: false })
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
    assert_eq!(entry(&listing, "Library").locked, Some("private"));
    // Hidden items only when asked, marked hidden; a credential tree stays locked.
    let all = list(&scope, "~", true).unwrap();
    assert_eq!(entry(&all, ".ssh").locked, Some("private"));
    assert!(entry(&all, ".ssh").hidden);
    assert!(entry(&all, ".netrc").hidden);
    assert_eq!(entry(&all, ".netrc").kind, "file");
    assert_eq!(entry(&all, ".netrc").size, Some(1));
}

#[test]
fn credential_trees_are_never_entered_in_any_spelling() {
    let (_dir, mut scope) = home();
    for path in
        ["~/.ssh", "~/.SSH", "~/.Ssh/id_ed25519", "~/Library", "~/library/Mobile Documents", "~/.config/gh"]
    {
        assert_eq!(code(list(&scope, path, true)), "forbidden", "{path}");
    }
    // Full Disk Access opens macOS's protected folders, never the credential trees.
    scope.full_disk = true;
    assert_eq!(code(list(&scope, "~/.ssh", true)), "forbidden");
    assert_eq!(code(list(&scope, "~/Library", true)), "forbidden");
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
    assert_eq!(scope.closed(&data(".ssh")), Some(Closed::Private));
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
    assert_eq!(code(list(&scope, "~/code/keys", true)), "forbidden");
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

#[test]
fn file_previews_under_the_grant_keep_dotfiles_and_closed_folders_on_the_mac() {
    let (_dir, scope) = home();
    let home = scope.home.display().to_string();
    assert_eq!(
        confine_file(&scope, &format!("{home}/code/app/README.md")).unwrap(),
        scope.home.join("code/app/README.md")
    );
    assert_eq!(code(confine_file(&scope, &format!("{home}/code/app/.env"))), "forbidden");
    assert_eq!(code(confine_file(&scope, &format!("{home}/.netrc"))), "forbidden");
    assert_eq!(code(confine_file(&scope, &format!("{home}/.ssh/id_ed25519"))), "forbidden");
    assert_eq!(code(confine_file(&scope, &format!("{home}/Documents/taxes/2026.pdf"))), "privacy");
    assert_eq!(code(confine_file(&scope, "~/code/app/README.md")), "bad_request");
    symlink("../../.netrc", scope.home.join("code/app/netrc")).unwrap();
    assert_eq!(code(confine_file(&scope, &format!("{home}/code/app/netrc"))), "forbidden");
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

#[test]
fn listing_needs_the_grant_this_mac_recorded_for_the_phone() {
    let (_dir, scope) = home();
    let (_state, grants) = record();
    // A phone that never asked (skipped its alert, or an old build) is refused.
    assert_eq!(
        code(ask(&grants, &scope, true, Some(KEY), json!({"op": "list", "path": "~"}))),
        "not_granted"
    );
    let status = ask(&grants, &scope, true, Some(KEY), json!({"op": "status"})).unwrap();
    assert_eq!(status["granted"], false);
    // A grant is only the person's Allow.
    assert_eq!(code(ask(&grants, &scope, true, Some(KEY), json!({"op": "grant"}))), "bad_request");
    assert_eq!(
        code(ask(&grants, &scope, true, Some(KEY), json!({"op": "grant", "trigger": "agent"}))),
        "bad_request"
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
    let listing = ask(&grants, &scope, true, Some(KEY), json!({"op": "list", "path": "~/code"})).unwrap();
    assert_eq!(listing["entries"][0]["name"], "app");
    // Its device id in any case, but only with the key it granted with: a re-keyed phone asks again.
    assert!(grants.holds("phone-1", KEY));
    assert_eq!(code(ask(&grants, &scope, true, Some("04ffff"), json!({"op": "list"}))), "not_granted");
    // Another phone of the account holds nothing.
    assert!(!grants.holds("PHONE-2", KEY));
    let record = grants.list();
    assert_eq!(record.len(), 1);
    assert_eq!(record[0].name, "Aziz's iPhone");
    assert_eq!(record[0].trigger, "allowed_on_iphone");
}

#[test]
fn the_switch_off_and_an_unproved_link_refuse_every_op() {
    let (_dir, scope) = home();
    let (_state, grants) = record();
    grants.grant(PHONE, KEY, "", ALLOWED_UP_FRONT, 1).unwrap();
    for op in ["status", "grant", "revoke", "list"] {
        assert_eq!(
            code(ask(&grants, &scope, false, Some(KEY), json!({"op": op, "trigger": ALLOWED_ON_IPHONE}))),
            "off"
        );
        assert_eq!(
            code(ask(&grants, &scope, true, None, json!({"op": op, "trigger": ALLOWED_ON_IPHONE}))),
            "unpaired"
        );
    }
    assert_eq!(code(ask(&grants, &scope, true, Some(KEY), json!({"op": "delete"}))), "bad_request");
}

#[test]
fn revoke_and_the_kill_switch_forget_grants_and_the_record_survives_a_restart() {
    let (_dir, scope) = home();
    let (state, grants) = record();
    grants.grant(PHONE, KEY, "Phone", ALLOWED_ON_IPHONE, 1).unwrap();
    grants.grant("PHONE-2", "04dd", "Other", ALLOWED_UP_FRONT, 2).unwrap();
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
fn a_corrupt_record_grants_nothing() {
    let (state, _) = record();
    let path = state.path().join("folder-grants.json");
    std::fs::write(&path, b"{not json").unwrap();
    let grants = Grants::at(path);
    assert!(!grants.holds(PHONE, KEY));
    // The next grant writes a good record.
    grants.grant(PHONE, KEY, "", ALLOWED_ON_IPHONE, 1).unwrap();
    assert!(grants.holds(PHONE, KEY));
}

#[test]
fn version_lists_folders_only_while_the_switch_is_on() {
    assert!(capabilities_for(false, false, false).is_empty());
    assert!(capabilities_for(true, true, false).is_empty(), "an unsupervised hostd pairs nobody");
    assert!(capabilities_for(false, false, true).is_empty(), "an app that never said");
    assert_eq!(capabilities_for(true, false, true), [SWITCH_CAPABILITY]);
    assert_eq!(capabilities_for(true, true, true), [CAPABILITY, SWITCH_CAPABILITY]);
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
