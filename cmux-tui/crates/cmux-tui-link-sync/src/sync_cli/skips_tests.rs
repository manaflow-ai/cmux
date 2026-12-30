use super::{LISTED, Skips, Why, heavy, secret};

/// Core credential and key folders are always skipped at any depth.
#[test]
fn credential_folders_cover_core_secret_directories() {
    for required in [
        ".ssh",
        ".aws",
        ".gnupg",
        ".config/gcloud",
        ".config/gh",
        ".kube",
        ".docker",
        ".secrets",
        ".azure",
        ".cargo",
        ".gem",
        ".terraform.d",
        ".password-store",
        "Library/Keychains",
    ] {
        assert!(
            super::CREDENTIAL_FOLDERS.contains(&required),
            "missing credential folder {required}"
        );
    }
}

#[test]
fn secrets_are_env_files_and_keys() {
    for name in [".env", ".env.local", "id_rsa", "id_ed25519.pub", "cert.PEM", "a.p12", "x.key"] {
        assert!(secret(name).is_some(), "{name}");
    }
    for name in ["env.txt", "README.md", "keys.rs", "pem"] {
        assert!(secret(name).is_none(), "{name}");
    }
}

#[test]
fn ambiguous_heavy_names_need_the_file_that_makes_them_one() {
    let dir = tempfile::tempdir().unwrap();
    assert!(heavy(dir.path(), "node_modules"));
    assert!(!heavy(dir.path(), "target"));
    assert!(!heavy(dir.path(), "build"));
    assert!(!heavy(dir.path(), "venv"));
    std::fs::write(dir.path().join("Cargo.toml"), "").unwrap();
    std::fs::write(dir.path().join("package.json"), "{}").unwrap();
    assert!(heavy(dir.path(), "target"));
    assert!(heavy(dir.path(), "build"));
    assert!(heavy(dir.path(), "dist"));
    assert!(!heavy(dir.path(), "src"));
}

#[test]
fn every_skip_is_counted_and_the_first_ones_are_named() {
    let mut skips = Skips::new(std::path::Path::new("/top"));
    for index in 0..LISTED + 5 {
        skips.note(&format!("f{index:04}"), Why::Special);
    }
    skips.note(".env", Why::EnvFile);
    assert_eq!(skips.total(), LISTED as u64 + 6);
    let (files, counts) = skips.json();
    assert_eq!(files.as_array().unwrap().len(), LISTED);
    assert_eq!(counts["special"], LISTED as u64 + 5);
    assert_eq!(counts["secret"], 1);
}

#[test]
fn zero_alloc_credential_secret_and_names_match_case_and_hfs_edge_cases() {
    use super::super::names::{
        carries_repository_or_hook, folded_path, folded_within, is_dotgit, is_repository_part,
    };
    use super::{Why, credential, credential_folder_of, secret, within};

    assert_eq!(credential("packages/web/src/components/editor/toolbar.tsx", false), None);
    assert_eq!(credential("home/.SSH/id_ed25519", false), Some(Why::CredentialFolder));
    assert_eq!(credential("a/b/.Config/GH/hosts.yml", false), Some(Why::CredentialFolder));
    assert_eq!(credential("users/me/Library/Keychains", true), Some(Why::CredentialFolder));
    assert_eq!(credential("app/.config/hub", false), Some(Why::CredentialFile));
    assert_eq!(credential("dir/.NETRC", false), Some(Why::CredentialFile));
    assert_eq!(credential_folder_of("/Users/me/backup/.AWS/creds"), Some(".aws"));
    assert_eq!(credential_folder_of("/Users/me/projects/app"), None);

    assert_eq!(secret(".env.local"), Some(Why::EnvFile));
    assert_eq!(secret("Server.PEM"), Some(Why::KeyFile));
    assert_eq!(secret("ID_RSA_prod"), Some(Why::KeyFile));
    assert_eq!(secret("toolbar.tsx"), None);

    assert!(within("/Users/Me/.SSH/config", "/users/me/.ssh"));
    assert!(within("/Users/Me/.SSH", "/users/me/.ssh/"));
    assert!(!within("/Users/Me/.ssh2/config", "/users/me/.ssh"));
    assert!(within("/Users/Caf\u{00e9}/sub", "/users/caf\u{00e9}"));

    assert!(is_dotgit(".GIT"));
    assert!(is_dotgit(".g\u{200c}it"));
    assert!(is_dotgit("GIT~1"));
    assert!(is_dotgit(".git.:$DATA"));
    assert!(!is_dotgit("components"));
    assert_eq!(folded_path("Packages/Web/App.TSX"), "packages/web/app.tsx");
    assert_eq!(folded_path("sub/Caf\u{00e9}/f.txt"), folded_path("sub/Cafe\u{0301}/f.txt"));
    assert_eq!(folded_path("\u{039f}\u{03a3}/file"), folded_path("\u{03bf}\u{03c2}/file"));
    assert!(folded_within("Sub/.G\u{200c}it/config", "sub/.git"));
    assert!(carries_repository_or_hook("a/b/He\u{200c}Ad", &[]));
    assert!(is_repository_part("PACKED-REFS"));
    assert!(!is_repository_part("README.md"));
}
