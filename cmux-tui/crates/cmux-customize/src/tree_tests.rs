use super::*;

#[test]
fn a_path_outside_every_part_is_never_located() {
    let roots = Roots::under(Path::new("/r"));
    for path in [
        "",
        "../x",
        "customize/../../x",
        "/etc/passwd",
        "cloud-secrets.json",
        "automations/a/state.json",
        "automations/a/b/automation.json",
        "themes",
        "customize",
        "agent-pane/registry.js",
        "customize\\x",
    ] {
        assert_eq!(locate(&roots, path), None, "{path}");
    }
    assert_eq!(locate(&roots, SETTINGS), Some(PathBuf::from("/r/config/cmux-next.json")));
    assert_eq!(
        locate(&roots, "automations/auto_1/automation.json"),
        Some(PathBuf::from("/r/config/automations/auto_1/automation.json"))
    );
}

#[test]
fn every_located_path_names_its_part() {
    assert_eq!(Part::of(SETTINGS), Part::Settings);
    assert_eq!(Part::of("themes/night.json"), Part::Themes);
    assert_eq!(Part::of("customize/main.js"), Part::Views);
    assert_eq!(Part::of("agent-pane/theme.css"), Part::Styles);
    assert_eq!(Part::of("automations/auto_1/automation.json"), Part::Automations);
}

#[test]
fn sha256_matches_known_vectors() {
    assert_eq!(sha256(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    assert_eq!(sha256(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    assert_eq!(
        sha256(&[0x00, 0x09, 0x0a, 0x0f, 0x10, 0x9a, 0xaf, 0xff]),
        "f6b1e35b17139edcc7035d78eb3108ac2efdb6ab9bf6289cc16496dfe0699bab"
    );
}

#[test]
fn scan_filters_hidden_non_matching_and_follows_file_symlinks_only() {
    let dir = tempfile::tempdir().unwrap();
    let roots = Roots::under(dir.path());
    fs::create_dir_all(roots.config_dir.join("themes/nested")).unwrap();
    fs::create_dir_all(&roots.customize_dir).unwrap();
    fs::create_dir_all(roots.automations_dir.join("nightly")).unwrap();

    fs::write(roots.config_dir.join("themes/ok.json"), b"{}").unwrap();
    fs::write(roots.config_dir.join("themes/nested/sub.json"), br#"{"a":1}"#).unwrap();
    fs::write(roots.config_dir.join("themes/readme.txt"), b"ignored").unwrap();
    fs::write(roots.config_dir.join("themes/.hidden.json"), b"{}").unwrap();
    fs::write(roots.config_dir.join("themes/backup.json~"), b"{}").unwrap();
    fs::write(roots.automations_dir.join("stray-file.json"), b"{}").unwrap();
    fs::write(roots.automations_dir.join("nightly/automation.json"), br#"{"ok":true}"#).unwrap();

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        let ext_file = dir.path().join("external.json");
        let ext_dir = dir.path().join("external_dir");
        fs::write(&ext_file, br#"{"linked":true}"#).unwrap();
        fs::create_dir_all(&ext_dir).unwrap();
        fs::write(ext_dir.join("inside.json"), b"{}").unwrap();
        symlink(&ext_file, roots.config_dir.join("themes/linked.json")).unwrap();
        symlink(&ext_file, roots.config_dir.join("themes/linked.txt")).unwrap();
        symlink(&ext_dir, roots.config_dir.join("themes/linked_dir")).unwrap();
    }

    let scanned = scan(&roots).unwrap();
    assert!(scanned.tree.contains_key("themes/ok.json"));
    assert!(scanned.tree.contains_key("themes/nested/sub.json"));
    assert!(!scanned.tree.contains_key("themes/readme.txt"));
    assert!(!scanned.tree.contains_key("themes/.hidden.json"));
    assert!(!scanned.tree.contains_key("themes/backup.json~"));
    assert!(scanned.tree.contains_key("automations/nightly/automation.json"));
    #[cfg(unix)]
    {
        assert!(scanned.tree.contains_key("themes/linked.json"));
        assert!(!scanned.tree.contains_key("themes/linked.txt"));
        assert!(!scanned.tree.contains_key("themes/linked_dir/inside.json"));
    }
}

#[test]
fn sha256_matches_nist_vectors() {
    assert_eq!(sha256(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    assert_eq!(sha256(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
}
