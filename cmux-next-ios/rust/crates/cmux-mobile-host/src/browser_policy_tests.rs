use super::*;

struct Mac {
    roots: Vec<PathBuf>,
    urls: Vec<String>,
}

impl MacPages for Mac {
    fn view(&self) -> BoxFuture<'_, MacView> {
        Box::pin(async move { MacView { roots: self.roots.clone(), browser_urls: self.urls.clone() } })
    }
}

async fn ok(url: &str, mac: &Mac, approved: &[String]) -> Result<(), Blocked> {
    check(url, mac, approved).await.map(|_| ())
}

#[test]
fn schemes() {
    for web in [
        "https://example.com",
        "HTTP://example.com/a?b#c",
        "about:blank",
        " about:blank ",
        "about:blank#top",
        "data:text/html,<h1>hi</h1>",
        "blob:https://example.com/0f6e",
        "view-source:https://example.com",
    ] {
        assert_eq!(classify(web), Target::Web, "{web}");
    }
    assert_eq!(classify("javascript:alert(1)"), Target::Refused(Blocked::Script));
    assert_eq!(classify(" JavaScript:alert(1)"), Target::Refused(Blocked::Script));
    for page in [
        "chrome://settings",
        "chrome-extension://abc/x.html",
        "devtools://devtools/bundled/inspector.html",
        "about:config",
        "view-source:file:///etc/passwd",
        "filesystem:https://example.com/temporary/x",
    ] {
        assert_eq!(classify(page), Target::BrowserPage, "{page}");
    }
    for app in ["zoommtg://zoom.us/join", "vscode://file/x", "x-apple.systempreferences:", "mailto:a@b.c"] {
        assert_eq!(classify(app), Target::Refused(Blocked::AppScheme), "{app}");
    }
    for bad in ["", "example.com", "http:example.com", "https:/x", "a b:c", "https://x\n.com"] {
        assert_eq!(classify(bad), Target::Refused(Blocked::Malformed), "{bad:?}");
    }
    assert_eq!(
        classify(&format!("https://{}", "a".repeat(MAX_URL_BYTES))),
        Target::Refused(Blocked::Malformed)
    );
}

#[test]
fn file_urls() {
    assert_eq!(file_path("file:///Users/me/a%20b.html"), Some(PathBuf::from("/Users/me/a b.html")));
    assert_eq!(file_path("file://localhost/tmp/x?q=1#top"), Some(PathBuf::from("/tmp/x")));
    assert!(file_path("FILE:///tmp/x").is_some());
    assert_eq!(file_path("file:/tmp/x"), Some(PathBuf::from("/tmp/x")));
    assert_eq!(file_path("file://server/share/x"), None);
    assert_eq!(file_path("file://"), None);
    assert_eq!(file_path("file:relative"), None);
    assert_eq!(file_path("file:///tmp/%00x"), None);
    assert_eq!(file_path("file:///tmp/%zz"), None);
    assert_eq!(file_path("file:///tmp/%2"), None);
}

#[tokio::test]
async fn files_load_inside_the_shared_folders_only() {
    let shared = tempfile::tempdir().unwrap();
    let elsewhere = tempfile::tempdir().unwrap();
    std::fs::write(shared.path().join("page one.html"), "<p>in</p>").unwrap();
    std::fs::write(elsewhere.path().join("secret.html"), "<p>out</p>").unwrap();
    std::os::unix::fs::symlink(elsewhere.path().join("secret.html"), shared.path().join("link.html"))
        .unwrap();
    let mac = Mac { roots: vec![shared.path().to_path_buf()], urls: vec![] };
    let inside = file_url(&shared.path().join("page one.html"));
    assert_eq!(ok(&inside, &mac, &[]).await, Ok(()));
    // A folder of a shared folder lists.
    assert_eq!(ok(&file_url(shared.path()), &mac, &[]).await, Ok(()));
    let outside = file_url(&elsewhere.path().join("secret.html"));
    assert_eq!(ok(&outside, &mac, &[]).await, Err(Blocked::FileElsewhere));
    // A symlink out of the folder, and `..`, do not escape it.
    assert_eq!(ok(&file_url(&shared.path().join("link.html")), &mac, &[]).await, Err(Blocked::FileElsewhere));
    let dotdot = format!(
        "{}/../{}/secret.html",
        file_url(shared.path()),
        elsewhere.path().file_name().unwrap().to_str().unwrap()
    );
    assert_eq!(ok(&dotdot, &mac, &[]).await, Err(Blocked::FileElsewhere));
    // Missing inside: said so; missing elsewhere: the same answer as any outside file.
    assert_eq!(ok(&file_url(&shared.path().join("gone.html")), &mac, &[]).await, Err(Blocked::FileMissing));
    assert_eq!(ok("file:///no/such/file.html", &mac, &[]).await, Err(Blocked::FileElsewhere));
    // No shared folder: nothing loads.
    let none = Mac { roots: vec![], urls: vec![] };
    assert_eq!(ok(&inside, &none, &[]).await, Err(Blocked::FileElsewhere));
}

#[tokio::test]
async fn a_shared_file_loads_at_its_resolved_path() {
    let shared = tempfile::tempdir().unwrap();
    std::fs::create_dir(shared.path().join("sub")).unwrap();
    std::fs::write(shared.path().join("sub/a b.html"), "x").unwrap();
    let mac = Mac { roots: vec![shared.path().to_path_buf()], urls: vec![] };
    let written = format!("{}/sub/../sub/a%20b.html", file_url(shared.path()));
    let resolved = std::fs::canonicalize(shared.path().join("sub/a b.html")).unwrap();
    assert_eq!(check(&written, &mac, &[]).await, Ok(Allowed::SharedFile(resolved.clone())));
    assert_eq!(file_path(&file_url(&resolved)), Some(resolved));
    assert_eq!(
        resolved_file_url("file:///x/a.html?q=1#install", Path::new("/r/a b.html")),
        "file:///r/a%20b.html?q=1#install"
    );
    assert_eq!(resolved_file_url("file:///x/a.html", Path::new("/r/a.html")), "file:///r/a.html");
    // Web addresses never ask the Mac.
    assert!(!needs_view("https://example.com") && !needs_view("data:,x") && needs_view("file:///x"));
}

#[tokio::test]
async fn a_page_the_mac_shows_always_loads() {
    let elsewhere = tempfile::tempdir().unwrap();
    let page = elsewhere.path().join("iphone link sequence.html");
    std::fs::write(&page, "<p>mac</p>").unwrap();
    // The daemon spells it percent-encoded; the phone may spell it either way.
    let shown = file_url(&page);
    let mac = Mac { roots: vec![], urls: vec![shown.clone(), "chrome://version/".into()] };
    assert_eq!(ok(&shown, &mac, &[]).await, Ok(()));
    assert_eq!(
        ok(&format!("file://localhost{}", page.display()).replace(' ', "%20"), &mac, &[]).await,
        Ok(())
    );
    assert_eq!(ok("chrome://version/", &mac, &[]).await, Ok(()));
    // Another file in the same folder, or another browser page, does not.
    assert_eq!(
        ok(&file_url(&elsewhere.path().join("other.html")), &mac, &[]).await,
        Err(Blocked::FileElsewhere)
    );
    assert_eq!(ok("chrome://settings", &mac, &[]).await, Err(Blocked::BrowserPage));
    // Approved at open: still loads after the Mac's tab moved on.
    let moved = Mac { roots: vec![], urls: vec![] };
    assert_eq!(ok(&shown, &moved, std::slice::from_ref(&shown)).await, Ok(()));
    // A script or an app scheme never loads, even if the daemon listed it.
    let odd = Mac { roots: vec![], urls: vec!["javascript:alert(1)".into(), "zoommtg://x".into()] };
    assert_eq!(ok("javascript:alert(1)", &odd, &[]).await, Err(Blocked::Script));
    assert_eq!(ok("zoommtg://x", &odd, &[]).await, Err(Blocked::AppScheme));
}

#[test]
fn messages_are_sentences() {
    assert_eq!(
        Blocked::FileElsewhere.message(),
        "This file isn't in a folder this Mac shares with your iPhone."
    );
    for b in [
        Blocked::Script,
        Blocked::BrowserPage,
        Blocked::AppScheme,
        Blocked::FileElsewhere,
        Blocked::FileMissing,
        Blocked::Malformed,
    ] {
        assert!(b.message().ends_with('.') && !b.message().contains("http"), "{b:?}");
    }
}
