//! The guard of a streamed browser tab's addresses (`browser.rs`): the viewer's `rb.navigate`,
//! the host's `rb.page`, and the host's `rb.file_policy`.
//!
//! A phone's tab is open (T45, Aziz, 2026-12-06: "remove every single thing that blocks the
//! phone from doing something on the mac"): any address that is an address loads, every page
//! the host reports shows, and the host's file policy lets every file load, as in the Mac's own
//! tabs. A machine peer's tab keeps the rules a phone had before T45 ([`crate::browser_policy`]):
//! web pages, files in the shared folders and pages the Mac shows; a page the person clicked
//! into elsewhere is taken back.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use serde_json::Value;

/// Pages a tab keeps as approved because the Mac showed them.
const MAX_APPROVED: usize = 32;
/// How long one read of the Mac's state answers the guard's checks: one
/// `list-workspaces` per burst of page reports, not one per report.
const VIEW_TTL: Duration = Duration::from_secs(2);
/// Take-backs in a row (no phone navigation and no new allowed page between)
/// after which the guard sends the host to `about:blank`: a page that bounces to a refused address on
/// load would otherwise loop.
const MAX_TAKE_BACKS: u32 = 3;
/// How long a page must stay before the take-back count starts again.
const SETTLED: Duration = Duration::from_secs(1);

/// What a viewer's tab may show, and which page it shows (the guard of
/// the viewer's `rb.navigate` and the host's `rb.page`).
pub(crate) struct PageGuard<'a> {
    mac: &'a dyn crate::browser_policy::MacPages,
    /// A phone's tab (T45): any address loads and any page shows; the host's file policy lets
    /// every file load ([`OPEN_FILE_POLICY`]). Off for a machine peer's tab.
    open: bool,
    /// Pages this tab may load because the Mac showed them (its open
    /// address first, kept). Files in shared folders are checked every time.
    approved: Vec<String>,
    /// The last page the phone was shown.
    shown: Option<String>,
    /// A page the host committed that is not allowed (being taken back).
    blocked: Option<String>,
    take_backs: u32,
    /// When the guard last forwarded a new page: the take-back count starts again
    /// only once a page stayed a while ([`SETTLED`]), so a page that forwards
    /// itself on to one that bounces still counts.
    shown_at: Option<Instant>,
    view: Option<(Instant, crate::browser_policy::MacView)>,
    /// The last `rb.file_policy` sent to the host (sent again only when it changes).
    sent_policy: Option<Value>,
}

impl<'a> PageGuard<'a> {
    pub(crate) fn new(
        mac: &'a dyn crate::browser_policy::MacPages,
        opened: Option<String>,
        open: bool,
    ) -> Self {
        Self {
            mac,
            open,
            approved: opened.into_iter().collect(),
            shown: None,
            blocked: None,
            take_backs: 0,
            shown_at: None,
            view: None,
            sent_policy: None,
        }
    }

    fn approve(&mut self, url: &str) {
        if !self.approved.iter().any(|a| a == url) {
            if self.approved.len() >= MAX_APPROVED {
                // The open address (index 0) stays; the oldest of the rest goes.
                self.approved.remove(1.min(self.approved.len() - 1));
            }
            self.approved.push(url.to_owned());
        }
    }

    async fn check(
        &mut self,
        url: &str,
    ) -> Result<crate::browser_policy::Allowed, crate::browser_policy::Blocked> {
        use crate::browser_policy::{Allowed, MacView, decide, needs_view};
        if self.open {
            return crate::browser_policy::address(url).map(|()| Allowed::Web);
        }
        let fresh = self.view.as_ref().is_some_and(|(at, _)| at.elapsed() < VIEW_TTL);
        if needs_view(url) && !fresh {
            self.view = Some((Instant::now(), self.mac.view().await));
        }
        let empty = MacView::default();
        let view = self.view.as_ref().map_or(&empty, |(_, view)| view);
        let allowed = decide(url, view, &self.approved)?;
        if allowed == Allowed::MacShows {
            self.approve(url);
        }
        Ok(allowed)
    }

    /// The phone's `rb.navigate`: the address the host loads (a shared file
    /// at its resolved path), or why not.
    /// Reads the Mac's state now (the splice's start, before the host loads anything).
    pub(crate) async fn refresh_view(&mut self) {
        if self.open {
            return;
        }
        self.view = Some((Instant::now(), self.mac.view().await));
    }

    /// The host's `rb.file_policy` (its per-load check of every `file:` navigation
    /// and subresource) when it differs from the one sent: the shared folders and
    /// the files the Mac showed this tab.
    pub(crate) fn policy_update(&mut self) -> Option<Vec<u8>> {
        let view = self.view.as_ref().map(|(_, view)| view.clone()).unwrap_or_default();
        let body = if self.open { open_file_policy() } else { file_policy(&view, &self.approved) };
        if self.sent_policy.as_ref() == Some(&body) {
            return None;
        }
        self.sent_policy = Some(body.clone());
        Some(crate::browser::rb_frame(body))
    }

    pub(crate) async fn navigate(&mut self, url: &str) -> Result<String, crate::browser_policy::Blocked> {
        self.take_backs = 0;
        Ok(match self.check(url).await? {
            crate::browser_policy::Allowed::SharedFile(path) => {
                crate::browser_policy::resolved_file_url(url, &path)
            }
            _ => url.to_owned(),
        })
    }
}

/// The `rb.file_policy` body for the Mac's state and a tab's approved pages: the
/// shared folders as roots, and each page the Mac showed as one file (never its
/// folder: its siblings load only when they are in a shared folder).
fn file_policy(view: &crate::browser_policy::MacView, approved: &[String]) -> Value {
    let roots: Vec<PathBuf> = view.roots.iter().filter_map(|r| std::fs::canonicalize(r).ok()).collect();
    let mut files: Vec<PathBuf> = Vec::new();
    for url in approved {
        if let crate::browser_policy::Target::File(path) = crate::browser_policy::classify(url)
            && let Ok(file) = std::fs::canonicalize(&path)
            && !files.contains(&file)
        {
            files.push(file);
        }
    }
    serde_json::json!({"t": "rb.file_policy", "roots": roots, "files": files})
}

/// The root every resolved path is inside: a phone's host loads any file, and a policy a machine
/// peer's viewer left on the same tab's host is replaced (a policy is never removed).
const OPEN_FILE_POLICY: &str = "/";

/// The `rb.file_policy` body of a phone's tab: every file loads, as in the Mac's own tabs.
fn open_file_policy() -> Value {
    serde_json::json!({"t": "rb.file_policy", "roots": [OPEN_FILE_POLICY], "files": []})
}

/// What the guard does with one host `rb.page`.
pub(crate) enum PageVerdict {
    Forward,
    Swallow,
    /// Swallow, tell the phone, and send the host these bytes.
    TakeBack {
        to_phone: Vec<u8>,
        to_host: Vec<u8>,
    },
}

impl PageGuard<'_> {
    pub(crate) async fn page(&mut self, url: &str, can_go_back: bool) -> PageVerdict {
        if url.is_empty() || self.open {
            return PageVerdict::Forward;
        }
        // The blocked page's later facts (title, loading) while the host goes back.
        if self.blocked.as_deref() == Some(url) {
            return PageVerdict::Swallow;
        }
        // The host left it: the same link followed again is taken back again.
        let returned = self.blocked.take().is_some();
        if self.shown.as_deref() == Some(url) {
            // Back on the shown page after a take-back: it has to stay a while again
            // before the count starts over (a page that bounces on load never does).
            if returned {
                self.shown_at = Some(Instant::now());
            }
            return PageVerdict::Forward;
        }
        match self.check(url).await {
            Ok(_) => {
                // The page before this one stayed a while: the bounce count starts again
                // (a redirecting page, or one bouncing back to the shown page, never does).
                if self.shown_at.is_some_and(|at| at.elapsed() >= SETTLED) {
                    self.take_backs = 0;
                }
                self.shown_at = Some(Instant::now());
                self.shown = Some(url.to_owned());
                PageVerdict::Forward
            }
            Err(blocked) => {
                // The shown page stayed a while (the person tapped a link on it): a
                // fresh count, so refused links on a page that stays never blank it.
                if self.shown_at.is_some_and(|at| at.elapsed() >= SETTLED) {
                    self.take_backs = 0;
                }
                tracing::info!(
                    ?blocked,
                    "browser: the page went somewhere the phone may not load; taking it back"
                );
                self.blocked = Some(url.to_owned());
                self.take_backs += 1;
                let back = if self.take_backs > MAX_TAKE_BACKS {
                    // A page that keeps going back to it: stop on the blank page.
                    self.shown = None;
                    serde_json::json!({"t": "rb.navigate", "url": "about:blank"})
                } else if can_go_back {
                    serde_json::json!({"t": "rb.history", "op": "back"})
                } else {
                    let to = self.shown.clone().unwrap_or_else(|| "about:blank".into());
                    serde_json::json!({"t": "rb.navigate", "url": to})
                };
                PageVerdict::TakeBack {
                    to_phone: crate::browser::refused_frame(url, blocked),
                    to_host: crate::browser::rb_frame(back),
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::Ordering;

    use cmux_rd_proto::{STREAM_CONTROL, StreamDeframer};
    use futures_util::future::BoxFuture;

    use super::*;

    struct NoMac(std::sync::atomic::AtomicUsize);
    impl crate::browser_policy::MacPages for NoMac {
        fn view(&self) -> BoxFuture<'_, crate::browser_policy::MacView> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { crate::browser_policy::MacView::default() })
        }
    }

    fn rb_body(frame: &[u8]) -> Value {
        let mut deframer = StreamDeframer::default();
        deframer.extend(frame);
        let (kind, payload) = deframer.next_frame().unwrap().unwrap();
        assert_eq!(kind, STREAM_CONTROL);
        let control: Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(control["service"], "rb/1");
        control["body"].clone()
    }

    #[tokio::test]
    async fn a_page_the_phone_may_not_load_is_taken_back() {
        let mac = NoMac(Default::default());
        let mut guard = PageGuard::new(&mac, Some("file:///Users/me/opened-by-mac.html".into()), false);
        // The page the Mac opened, then the web: shown.
        assert!(matches!(
            guard.page("file:///Users/me/opened-by-mac.html", false).await,
            PageVerdict::Forward
        ));
        assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
        // A link out to a file that is not shared: swallowed, the phone told, the host sent back.
        let PageVerdict::TakeBack { to_phone, to_host } =
            guard.page("file:///Users/me/.ssh/id_ed25519", true).await
        else {
            panic!("not taken back")
        };
        let notice = rb_body(&to_phone);
        assert_eq!(notice["t"], "rb.navigate.refused");
        assert_eq!(notice["url"], "file:///Users/me/.ssh/id_ed25519");
        assert_eq!(notice["reason"], "This file isn't in a folder this Mac shares with your iPhone.");
        assert_eq!(notice["code"], "file_not_shared");
        assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.history", "op": "back"}));
        // Its later facts (title, loading) are swallowed too, then the page it went back to shows.
        assert!(matches!(guard.page("file:///Users/me/.ssh/id_ed25519", true).await, PageVerdict::Swallow));
        assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
        // The same link followed again is taken back again, not swallowed.
        assert!(matches!(
            guard.page("file:///Users/me/.ssh/id_ed25519", true).await,
            PageVerdict::TakeBack { .. }
        ));
        assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
        // With no history (the page replaced itself), the host goes to the last shown page.
        let PageVerdict::TakeBack { to_host, .. } = guard.page("chrome://settings", false).await else {
            panic!("not taken back")
        };
        assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.navigate", "url": "https://example.com/"}));
        // A page that keeps bouncing back to the shown page: the fourth take-back in a
        // row stops on the blank page.
        assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
        let PageVerdict::TakeBack { to_host, .. } = guard.page("chrome://settings", true).await else {
            panic!("not taken back")
        };
        assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.navigate", "url": "about:blank"}));
        // A redirecting page (a new allowed page that did not stay) does not reset it.
        assert!(matches!(guard.page("https://redirect.example/", true).await, PageVerdict::Forward));
        let PageVerdict::TakeBack { to_host, .. } = guard.page("chrome://flags", true).await else {
            panic!("not taken back")
        };
        assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.navigate", "url": "about:blank"}));
        // Browsing on from a page that stayed starts the count again.
        guard.shown_at = guard.shown_at.map(|at| at - SETTLED);
        assert!(matches!(guard.page("https://example.org/", true).await, PageVerdict::Forward));
        let PageVerdict::TakeBack { to_host, .. } = guard.page("chrome://flags", true).await else {
            panic!("not taken back")
        };
        assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.history", "op": "back"}));
        // Web pages never ask the Mac.
        let before = mac.0.load(Ordering::SeqCst);
        assert!(guard.navigate("https://cmux.com/").await.is_ok());
        assert_eq!(mac.0.load(Ordering::SeqCst), before);
    }

    #[tokio::test]
    async fn refused_links_on_a_page_that_stays_never_blank_it() {
        let mac = NoMac(Default::default());
        let mut guard = PageGuard::new(&mac, None, false);
        assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
        for i in 0..(MAX_TAKE_BACKS + 3) {
            // The person reads the page a while, then taps a refused link.
            guard.shown_at = guard.shown_at.map(|at| at - SETTLED);
            let PageVerdict::TakeBack { to_host, .. } = guard.page(&format!("chrome://link-{i}"), true).await
            else {
                panic!("not taken back")
            };
            assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.history", "op": "back"}), "link {i}");
            assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
        }
    }

    #[test]
    fn the_hosts_file_policy_names_the_shared_folders_and_the_macs_pages() {
        let base = tempfile::tempdir().unwrap();
        let home = std::fs::canonicalize(base.path()).unwrap().join("home");
        let shared = home.join("work");
        let downloads = home.join("Downloads");
        for dir in [&shared, &downloads] {
            std::fs::create_dir_all(dir).unwrap();
        }
        std::fs::write(downloads.join("mac page.html"), "x").unwrap();
        let view = crate::browser_policy::MacView { roots: vec![shared.clone()], browser_urls: vec![] };
        let approved = vec![
            crate::browser_policy::file_url(&downloads.join("mac page.html")),
            "chrome://version/".to_owned(),
        ];
        let body = file_policy(&view, &approved);
        assert_eq!(body["t"], "rb.file_policy");
        // The Mac's page is one file; its folder (Downloads) is never a root.
        assert_eq!(body["roots"], serde_json::json!([shared]));
        assert_eq!(body["files"], serde_json::json!([downloads.join("mac page.html")]));
    }

    #[tokio::test]
    async fn the_policy_is_sent_once_and_again_when_it_changes() {
        let mac = NoMac(Default::default());
        let mut guard = PageGuard::new(&mac, None, false);
        guard.refresh_view().await;
        let first = guard.policy_update().expect("first policy");
        assert_eq!(rb_body(&first)["t"], "rb.file_policy");
        assert!(guard.policy_update().is_none());
        guard.approve("file:///");
        assert!(guard.policy_update().is_some());
    }

    #[tokio::test]
    async fn checks_share_one_read_of_the_mac_per_burst() {
        let mac = NoMac(Default::default());
        let mut guard = PageGuard::new(&mac, None, false);
        assert!(guard.navigate("chrome://a").await.is_err());
        assert!(guard.navigate("file:///b").await.is_err());
        assert_eq!(mac.0.load(Ordering::SeqCst), 1);
        // An old read is read again.
        if let Some((at, _)) = guard.view.as_mut() {
            *at -= VIEW_TTL;
        }
        assert!(guard.navigate("chrome://c").await.is_err());
        assert_eq!(mac.0.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn the_open_address_stays_approved() {
        let mac = NoMac(Default::default());
        let opened = "file:///Users/me/opened-by-mac.html";
        let mut guard = PageGuard::new(&mac, Some(opened.into()), false);
        for i in 0..(MAX_APPROVED + 5) {
            guard.approve(&format!("chrome://page-{i}"));
        }
        assert_eq!(guard.approved.len(), MAX_APPROVED);
        assert_eq!(guard.approved[0], opened);
        assert!(guard.navigate(opened).await.is_ok());
        // A shared file is not remembered: with no folder shared it no longer loads.
        assert!(guard.navigate("file:///Users/me/was-shared.html").await.is_err());
    }

    /// T45: a phone's tab loads any address and shows any page; the host lets every file load.
    /// The old rules refused `javascript:`, browser pages, app schemes, files outside the shared
    /// folders and addresses over 8 KiB, and took back pages the person clicked into.
    #[tokio::test]
    async fn t45_a_phones_tab_loads_and_shows_anything() {
        let mac = NoMac(Default::default());
        let mut guard = PageGuard::new(&mac, None, true);
        guard.refresh_view().await;
        let long = format!("https://example.com/{}", "a".repeat(crate::browser_policy::MAX_URL_BYTES));
        for url in [
            "file:///Users/me/.ssh/id_ed25519",
            "javascript:alert(1)",
            "chrome://settings",
            "zoommtg://zoom.us/join",
            "about:config",
            long.as_str(),
        ] {
            assert_eq!(guard.navigate(url).await, Ok(url.to_owned()), "{url}");
            assert!(matches!(guard.page(url, true).await, PageVerdict::Forward), "{url}");
        }
        assert_eq!(guard.navigate("not an address").await, Err(crate::browser_policy::Blocked::Malformed));
        assert_eq!(mac.0.load(Ordering::SeqCst), 0, "a phone's tab never reads the Mac's shared folders");
        let policy = rb_body(&guard.policy_update().expect("the open policy"));
        assert_eq!(policy, serde_json::json!({"t": "rb.file_policy", "roots": ["/"], "files": []}));
        assert!(guard.policy_update().is_none());
    }
}
