//! The codec, search and import suites, under `bookmark_*::` so the fleet's
//! one-substring test filter (`bookmark`) selects them.

#[path = "bookmarks/codec.rs"]
mod bookmark_codec;

#[path = "bookmarks/search.rs"]
mod bookmark_search;

#[test]
fn netscape_scanner_handles_favicons_entities_duplicates_and_many_folders() {
    use cmux_bookmarks_ops::{import_plan, netscape};

    let big_icon = "A".repeat(2048);
    let html = format!(
        "<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<!-- comment <A HREF=\"https://ignored.test\">bad</A> -->\n<DL><p>\n\
         <DT><H3 ADD_DATE=\"1700000000\" PERSONAL_TOOLBAR_FOLDER=\"TRUE\">Bar &amp; &#x26; &#38;</H3>\n\
         <DL><p>\n\
           <DT><A HREF=\"https://first.test\" HREF='https://second.test/?a=1&AMP;b=2' ICON=\"data:image/png;base64,{big_icon}\" ADD_DATE=1700000100>Link &lt;1&gt; &quot;hi&quot;</A>\n\
           <DT><A HREF=https://unquoted.test/path>Unclosed title\n\
         </DL><p>\n\
         <DT><A HREF=\"https://other.test\">Other &apos;item&apos;</A>\n\
         </DL><p>\n"
    );
    let doc = netscape::read(&html);
    assert!(!doc.too_deep);
    let bar = doc.bar.expect("toolbar folder");
    assert_eq!(bar.len(), 2);
    assert_eq!(bar[0].url.as_deref(), Some("https://second.test/?a=1&b=2"));
    assert_eq!(bar[0].title, "Link <1> \"hi\"");
    assert_eq!(bar[0].created_ms, Some(1_700_000_100_000));
    assert_eq!(bar[1].url.as_deref(), Some("https://unquoted.test/path"));
    assert_eq!(bar[1].title, "Unclosed title");
    assert_eq!(doc.other.len(), 1);
    assert_eq!(doc.other[0].title, "Other 'item'");

    // Many folders + duplicate URL skipping via O(1) folder index.
    let mut items = Vec::new();
    for f in 0..64 {
        for i in 0..4 {
            items.push(import_plan::SourceItem {
                title: format!("Item {f}-{i}"),
                url: format!("https://example.test/{f}/{}", i % 3),
                folder_path: vec!["Bookmarks Bar".into(), format!("Folder {f}")],
                created_ms: Some(1_700_000_000_000),
            });
        }
    }
    let plan = import_plan::source("p1", "Chrome", "chrome:default", &items).expect("valid plan");
    assert_eq!(plan.added, 64 * 3);
    assert_eq!(plan.duplicates, 64);
    assert_eq!(plan.skipped, 0);
}
