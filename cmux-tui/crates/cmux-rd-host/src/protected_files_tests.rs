use super::*;

/// A fresh fake home under the system temp folder (resolved, so the kernel's path matches).
fn home(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("cmux-protected-files-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("Library/Safari")).unwrap();
    std::fs::canonicalize(&dir).unwrap()
}

#[test]
fn only_safaris_own_files_under_the_home_are_allowed() {
    let home = Path::new("/Users/someone");
    for file in [
        "Library/Safari/Bookmarks.plist",
        "Library/Safari/History.db",
        "Library/Safari/History.db-wal",
        "Library/SafariTechnologyPreview/History.db",
        "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies",
        // The Mac's volume ignores case.
        "library/safari/bookmarks.plist",
    ] {
        assert!(allowed(&home.join(file), home), "{file}");
    }
    for path in ["/Users/someone/Library/Safari/LastSession.plist",
        "/Users/someone/Library/Mail/V10/MailData/Envelope Index",
        "/Users/someone/Library/Safari/../Mail/Bookmarks.plist",
        "/Users/someone/Library/Safari/./Bookmarks.plist",
        "/Users/other/Library/Safari/Bookmarks.plist",
        "Library/Safari/Bookmarks.plist",
        "/Users/someone/Library/Containers/com.other.app/Data/Library/Cookies/Cookies.binarycookies"]
    {
        assert!(!allowed(Path::new(path), home), "{path}");
    }
}

#[test]
fn read_streams_an_allowed_file_and_says_why_another_did_not_read() {
    let home = home("read");
    let bookmarks = home.join("Library/Safari/Bookmarks.plist");
    std::fs::write(&bookmarks, b"bplist00 bytes").unwrap();
    let mut out = Vec::new();
    assert_eq!(read(&bookmarks, &home, &mut out), 0);
    assert_eq!(out, b"bplist00 bytes");

    let mut out = Vec::new();
    assert_eq!(read(&home.join("Library/Safari/History.db"), &home, &mut out), EXIT_MISSING);
    assert!(out.is_empty());

    let probed = probe(&[bookmarks.clone(), home.join("Library/Safari/History.db")], &home);
    assert_eq!(probed["files"][0]["access"], "readable");
    assert_eq!(probed["files"][1]["access"], "missing");
    let _ = std::fs::remove_dir_all(&home);
}

#[cfg(unix)]
#[test]
fn a_link_in_the_folder_never_widens_the_list() {
    let home = home("link");
    let secret = home.join("secret.txt");
    std::fs::write(&secret, b"not safari").unwrap();
    // A final link is not followed.
    let history = home.join("Library/Safari/History.db");
    std::os::unix::fs::symlink(&secret, &history).unwrap();
    let mut out = Vec::new();
    assert_eq!(read(&history, &home, &mut out), EXIT_DENIED);
    assert!(out.is_empty());
    // A linked folder: the open file's real path is not an allowed one.
    std::fs::create_dir_all(home.join("elsewhere")).unwrap();
    std::fs::write(home.join("elsewhere/Bookmarks.plist"), b"x").unwrap();
    std::os::unix::fs::symlink(
        home.join("elsewhere"),
        home.join("Library/SafariTechnologyPreview"),
    )
    .unwrap();
    let mut out = Vec::new();
    assert_eq!(
        read(&home.join("Library/SafariTechnologyPreview/Bookmarks.plist"), &home, &mut out),
        EXIT_DENIED
    );
    assert!(out.is_empty());
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn a_folder_in_place_of_a_file_is_not_read() {
    let home = home("dir");
    std::fs::create_dir_all(home.join("Library/Safari/History.db")).unwrap();
    let mut out = Vec::new();
    assert_ne!(read(&home.join("Library/Safari/History.db"), &home, &mut out), 0);
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn usage_errors_exit_before_anything_is_opened() {
    assert_eq!(run(&[]), 2);
}
