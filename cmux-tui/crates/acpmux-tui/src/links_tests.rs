use super::html_preview;
use std::path::Path;

#[cfg(unix)]
#[test]
fn html_preview_opens_local_files_in_the_session_app() {
    let cli = Path::new("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux");
    for (target, expected) in [
        ("report.HTML", "/work/report.HTML"),
        ("output/report.htm", "/work/output/report.htm"),
        ("/other/view.xhtml", "/other/view.xhtml"),
        ("file:///work/hello%20world.html", "/work/hello world.html"),
    ] {
        assert!(super::find(target).iter().any(|link| link.target == target));
        let cmd = html_preview(target, "/work", cli).expect("expected a local HTML preview");
        assert_eq!(cmd.get_program(), cli.as_os_str());
        assert!(cmd.get_args().eq(["open", "--focus", "--", expected]));
    }
}

#[test]
fn html_preview_preserves_editor_and_external_routes() {
    let cli = Path::new("/app/bin/cmux");
    for target in [
        "view.html:10",
        "view.html:10:3",
        "view.html.rs",
        "file:///work/view.html#L9",
        "file:///work/view.html?q=1",
        "file://remote/work/view.html",
        "https://example.org/view.html",
        "ssh://example.org/view.html",
    ] {
        assert!(html_preview(target, "/work", cli).is_none(), "{target}");
    }
    assert!(html_preview("/work/view.html", "/work", Path::new("cmux")).is_none());
}
