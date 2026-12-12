use super::*;

/// A fake token: never a real secret.
const FAKE: &str = "xapp-1-FAKE0000-0000000000000-fakefakefakefake";

fn home(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-save-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn save_to_stays_a_plain_file_inside_home() {
    let h = home("check");
    assert_eq!(
        check_save_to("~/.secrets/slack.env", Some(&h)).unwrap(),
        h.join(".secrets/slack.env")
    );
    let abs = h.join("a.env");
    assert_eq!(check_save_to(&abs.to_string_lossy(), Some(&h)).unwrap(), abs);
    for bad in [
        "relative.env".to_owned(),
        "/etc/passwd".to_owned(),
        "~/../escape.env".to_owned(),
        "~/./x.env".to_owned(),
        h.to_string_lossy().into_owned(),
        "~/a\nb.env".to_owned(),
    ] {
        assert!(check_save_to(&bad, Some(&h)).is_err(), "{bad:?} was taken");
    }
    assert!(check_save_to("~/x.env", None).is_err());
    std::fs::create_dir_all(h.join("dir")).unwrap();
    assert!(check_save_to("~/dir", Some(&h)).is_err());
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink("/etc/hosts", h.join("link.env")).unwrap();
        assert!(check_save_to("~/link.env", Some(&h)).is_err());
        // A symlinked folder on the way out of home is refused too.
        let outside = home("outside");
        std::os::unix::fs::symlink(&outside, h.join("linkdir")).unwrap();
        assert!(check_save_to("~/linkdir/x.env", Some(&h)).is_err());
        assert!(check_save_to("~/linkdir/new/x.env", Some(&h)).is_err());
    }
}

#[test]
fn url_is_an_https_page_without_a_user() {
    assert!(check_url("https://api.slack.com/apps/A123/general").is_ok());
    for bad in
        ["http://x.test", "javascript:alert(1)", "https://user@x.test/", "https:// x", "https://"]
    {
        assert!(check_url(bad).is_err(), "{bad:?} was taken");
    }
}

#[test]
fn save_replaces_its_line_keeps_the_rest_and_is_private() {
    let h = home("save");
    let path = h.join(".secrets/slack.env");
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, "# slack\nOTHER=1\nexport SLACK_APP_TOKEN=old\n").unwrap();
    save(&path, &h, "SLACK_APP_TOKEN", FAKE).unwrap();
    let text = std::fs::read_to_string(&path).unwrap();
    assert_eq!(text, format!("# slack\nOTHER=1\nSLACK_APP_TOKEN={FAKE}\n"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
    // A value a shell would split is quoted; a second save replaces, never appends.
    save(&path, &h, "SLACK_APP_TOKEN", "it's a b").unwrap();
    let text = std::fs::read_to_string(&path).unwrap();
    assert!(text.ends_with("SLACK_APP_TOKEN=\"it's a b\"\n"), "{text}");
    save(&path, &h, "SLACK_APP_TOKEN", "it's $x").unwrap();
    let text = std::fs::read_to_string(&path).unwrap();
    assert!(text.ends_with("SLACK_APP_TOKEN='it'\\''s $x'\n"), "{text}");
    assert_eq!(text.matches("SLACK_APP_TOKEN=").count(), 1);
    // No temp file is left beside it.
    let names: Vec<_> = std::fs::read_dir(path.parent().unwrap())
        .unwrap()
        .flatten()
        .map(|e| e.file_name())
        .collect();
    assert_eq!(names.len(), 1, "{names:?}");
    assert!(save(&path, &h, "X", "two\nlines").is_err());
}

#[test]
fn a_new_folder_is_private_and_the_fingerprint_is_short() {
    let h = home("dir");
    let path = h.join("new/deeper/k.env");
    save(&path, &h, "K", FAKE).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let mode = std::fs::metadata(h.join("new/deeper")).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o700);
    }
    let print = fingerprint(FAKE);
    assert!(print.starts_with("fp:") && print.len() == 11, "{print}");
    assert!(!print.contains(&FAKE[..6]));
    // Keyed: not the plain SHA-256 of the value, so a guess cannot be checked against it.
    let plain: String =
        Sha256::digest(FAKE.as_bytes())[..4].iter().map(|b| format!("{b:02x}")).collect();
    assert_ne!(print, format!("fp:{plain}"));
    assert_eq!(print, fingerprint(FAKE));
}
