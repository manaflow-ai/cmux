use super::*;
use cmux_rd_proto::clipboard::ClipboardFile;
use std::cell::RefCell;
use std::rc::Rc;

/// A pasteboard in memory: the test changes it as another app would.
#[derive(Default)]
struct Fake {
    count: i64,
    text: Option<String>,
    concealed: bool,
    reads: usize,
    writes: Vec<String>,
}

#[derive(Clone, Default)]
struct Shared(Rc<RefCell<Fake>>);

impl Shared {
    fn copy(&self, text: &str) {
        let mut f = self.0.borrow_mut();
        f.count += 1;
        f.text = Some(text.to_owned());
        f.concealed = false;
    }
    /// As a password manager copies: the copy carries the concealed mark.
    fn copy_concealed(&self, text: &str) {
        self.copy(text);
        self.0.borrow_mut().concealed = true;
    }
}

impl Pasteboard for Shared {
    fn change_count(&mut self) -> i64 {
        self.0.borrow().count
    }
    fn concealed(&mut self) -> bool {
        self.0.borrow().concealed
    }
    fn read_text(&mut self, max: usize) -> TextRead {
        let mut f = self.0.borrow_mut();
        f.reads += 1;
        match &f.text {
            None => TextRead::None,
            Some(t) if t.len() > max => TextRead::TooLarge(t.len()),
            Some(t) => TextRead::Text(t.clone()),
        }
    }
    fn write_text(&mut self, text: &str) -> Result<(), String> {
        let mut f = self.0.borrow_mut();
        f.count += 1;
        f.text = Some(text.to_owned());
        f.writes.push(text.to_owned());
        Ok(())
    }
}

fn part(seq: u64, text: &str) -> ClipboardPart {
    ClipboardPart { seq, text: text.into(), offset: None, total: None, kind: None }
}

fn sent_text(c: Option<Control>) -> Option<String> {
    c.and_then(Control::into_clipboard_part).map(|p| p.text)
}

#[cfg(feature = "link")]
#[test]
fn the_cap_is_never_offered_unless_the_app_asked_for_it() {
    assert!(!offered(false, ":0"));
    // A display that is not there has no clipboard to watch, asked or not.
    if cfg!(target_os = "linux") {
        assert!(!offered(true, ":4242"));
    }
    if !cfg!(any(target_os = "macos", target_os = "linux")) {
        assert!(!offered(true, "main"));
    }
}

#[test]
fn a_concealed_copy_never_leaves_this_machine() {
    let board = Shared::default();
    let mut ch = ClipboardChannel::new(Box::new(board.clone()), 0);
    board.copy_concealed("printf '%s' 'ticket' | cmux host join");
    let mut now = POLL_INTERVAL_US;
    assert_eq!(sent_text(ch.poll(now, true)), None, "a secret went to the viewer");
    assert_eq!(board.0.borrow().reads, 0, "a secret is not even read");
    // It never goes later either, and the next plain copy goes.
    now += POLL_INTERVAL_US;
    assert_eq!(sent_text(ch.poll(now, true)), None);
    board.copy("plain");
    now += POLL_INTERVAL_US;
    assert_eq!(sent_text(ch.poll(now, true)).as_deref(), Some("plain"));
}

#[test]
fn a_view_session_never_applies_the_viewers_clipboard() {
    let board = Shared::default();
    let mut ch = ClipboardChannel::new(Box::new(board.clone()), 0);
    assert_eq!(ch.on_part(part(1, "secret"), false), Received::Refused("view"));
    assert!(board.0.borrow().writes.is_empty());
    assert_eq!(ch.counters().view_refused, 1);
    assert_eq!(ch.on_part(part(2, "ok"), true), Received::Applied(2));
    assert_eq!(board.0.borrow().writes, vec!["ok".to_owned()]);
}

#[test]
fn the_session_log_names_refusals_and_says_nothing_without_them() {
    let board = Shared::default();
    let mut ch = ClipboardChannel::new(Box::new(board), 0);
    assert_eq!(ch.counters().log_line(), None);
    ch.on_part(part(1, "secret"), false);
    let line = ch.counters().log_line().expect("a refusal is logged");
    assert!(line.contains("1 refused in view"), "{line}");
}

#[test]
fn a_view_session_never_reads_or_sends_the_hosts_clipboard() {
    let board = Shared::default();
    let mut ch = ClipboardChannel::new(Box::new(board.clone()), 0);
    board.copy("host secret");
    for t in 0..10 {
        assert!(ch.poll(t * POLL_INTERVAL_US, false).is_none());
    }
    assert_eq!(board.0.borrow().reads, 0);
    assert_eq!(ch.next_deadline_us(false), None);
    // Control comes back: the change made in view is not sent later.
    assert!(ch.poll(11 * POLL_INTERVAL_US, true).is_none());
    assert_eq!(board.0.borrow().reads, 0);
}

#[test]
fn a_host_change_goes_out_once_at_the_poll_rate() {
    let board = Shared::default();
    board.copy("before the session");
    let mut ch = ClipboardChannel::new(Box::new(board.clone()), 0);
    // What the clipboard held at the start is not sent.
    assert!(ch.poll(POLL_INTERVAL_US, true).is_none());
    board.copy("copied on the host");
    // Not before the next poll.
    assert!(ch.poll(POLL_INTERVAL_US + 1, true).is_none());
    assert_eq!(ch.next_deadline_us(true), Some(2 * POLL_INTERVAL_US));
    assert_eq!(
        sent_text(ch.poll(2 * POLL_INTERVAL_US, true)).as_deref(),
        Some("copied on the host")
    );
    assert!(ch.poll(3 * POLL_INTERVAL_US, true).is_none());
    assert_eq!(board.0.borrow().reads, 1);
}

#[test]
fn the_viewers_text_is_not_echoed_back() {
    let board = Shared::default();
    let mut ch = ClipboardChannel::new(Box::new(board.clone()), 0);
    assert_eq!(ch.on_part(part(1, "from viewer"), true), Received::Applied(1));
    for t in 1..5 {
        assert!(ch.poll(t * POLL_INTERVAL_US, true).is_none());
    }
    // Another app copies the same text again (a new change count): still not sent,
    // the viewer has it.
    board.copy("from viewer");
    assert!(ch.poll(6 * POLL_INTERVAL_US, true).is_none());
    // A different text is.
    board.copy("new on host");
    assert_eq!(sent_text(ch.poll(7 * POLL_INTERVAL_US, true)).as_deref(), Some("new on host"));
}

#[test]
fn a_host_text_over_the_bound_is_counted_not_sent() {
    let board = Shared::default();
    let mut ch = ClipboardChannel::new(Box::new(board.clone()), 0);
    board.copy(&"x".repeat(MAX_CLIPBOARD_TEXT + 1));
    assert!(ch.poll(POLL_INTERVAL_US, true).is_none());
    assert_eq!(ch.counters().local_too_large, 1);
}

/// A pasteboard that also holds an image or files, as the Mac and X11 ones do.
#[derive(Clone, Default)]
struct MediaBoard {
    text: Shared,
    media: Rc<RefCell<Option<ClipboardItem>>>,
    media_writes: Rc<RefCell<Vec<ClipboardItem>>>,
}

impl MediaBoard {
    fn copy_media(&self, item: ClipboardItem) {
        self.text.0.borrow_mut().count += 1;
        self.text.0.borrow_mut().text = None;
        *self.media.borrow_mut() = Some(item);
    }
}

impl Pasteboard for MediaBoard {
    fn change_count(&mut self) -> i64 {
        self.text.change_count()
    }
    fn read_text(&mut self, max: usize) -> TextRead {
        self.text.read_text(max)
    }
    fn write_text(&mut self, text: &str) -> Result<(), String> {
        *self.media.borrow_mut() = None;
        self.text.write_text(text)
    }
    fn media(&self) -> bool {
        true
    }
    fn read_media(&mut self, max: usize) -> MediaRead {
        match self.media.borrow().clone() {
            None => MediaRead::None,
            Some(item) if item.size() > max => MediaRead::TooLarge(item.size()),
            Some(item) => MediaRead::Item(item),
        }
    }
    fn write_media(&mut self, item: &ClipboardItem) -> Result<(), String> {
        self.text.0.borrow_mut().count += 1;
        *self.media.borrow_mut() = Some(item.clone());
        self.media_writes.borrow_mut().push(item.clone());
        Ok(())
    }
}

fn media_caps() -> Vec<String> {
    use cmux_rd_core::service::caps;
    vec![caps::CLIPBOARD_TEXT.into(), caps::CLIPBOARD_MEDIA.into()]
}

/// Every part `ch` sends until it has nothing left, joined by a viewer-side sync.
fn joined(ch: &mut ClipboardChannel, from_us: u64) -> Option<ClipboardItem> {
    let mut viewer = ClipboardSync::with_media(true);
    let mut now = from_us;
    let mut out = None;
    for _ in 0..100_000 {
        if let Some(part) = ch.poll(now, true).and_then(Control::into_clipboard_part) {
            if let Some((_, item)) = viewer.receive(part).expect("part") {
                out = Some(item);
            }
        } else if out.is_some() {
            break;
        }
        now += cmux_rd_proto::clipboard::PART_INTERVAL_US;
    }
    out
}

fn viewer_parts(item: ClipboardItem) -> Vec<ClipboardPart> {
    let mut viewer = ClipboardSync::with_media(true);
    assert!(matches!(viewer.offer_item(item), Offer::Queued(_)));
    let mut parts = Vec::new();
    let mut now = 0;
    while let Some(due) = viewer.next_deadline_us() {
        now = now.max(due);
        parts.extend(viewer.next_part(now));
    }
    parts
}

#[test]
fn a_host_image_and_files_go_to_a_media_viewer() {
    let board = MediaBoard::default();
    let mut ch = ClipboardChannel::with_caps(Box::new(board.clone()), &media_caps(), 0);
    let png = ClipboardItem::Png(vec![0x89, b'P', b'N', b'G', 1, 2, 3]);
    board.copy_media(png.clone());
    assert_eq!(joined(&mut ch, POLL_INTERVAL_US), Some(png));
    let files =
        ClipboardItem::Files(vec![ClipboardFile { name: "a.txt".into(), data: vec![7; 50_000] }]);
    board.copy_media(files.clone());
    assert_eq!(joined(&mut ch, 1_000 * POLL_INTERVAL_US), Some(files));
}

#[test]
fn a_text_only_viewer_gets_the_text_of_a_media_copy_or_nothing() {
    let board = MediaBoard::default();
    let text_caps = vec![cmux_rd_core::service::caps::CLIPBOARD_TEXT.to_owned()];
    let mut ch = ClipboardChannel::with_caps(Box::new(board.clone()), &text_caps, 0);
    board.copy_media(ClipboardItem::Png(vec![1, 2, 3]));
    assert!(ch.poll(POLL_INTERVAL_US, true).is_none());
    // A viewer's media part is refused when the cap was not agreed.
    let parts = viewer_parts(ClipboardItem::Png(vec![1, 2, 3]));
    assert_eq!(ch.on_part(parts[0].clone(), true), Received::Refused("part"));
    assert!(board.media_writes.borrow().is_empty());
}

#[test]
fn a_view_session_never_applies_the_viewers_image_or_files() {
    let board = MediaBoard::default();
    let mut ch = ClipboardChannel::with_caps(Box::new(board.clone()), &media_caps(), 0);
    let item = ClipboardItem::Files(vec![ClipboardFile { name: "x".into(), data: vec![1] }]);
    let parts = viewer_parts(item.clone());
    assert_eq!(ch.on_part(parts[0].clone(), false), Received::Refused("view"));
    assert!(board.media_writes.borrow().is_empty());
    // Nor reads or sends the host's while in view.
    board.copy_media(ClipboardItem::Png(vec![9]));
    for t in 1..5 {
        assert!(ch.poll(t * POLL_INTERVAL_US, false).is_none());
    }
    assert_eq!(ch.on_part(parts[0].clone(), true), Received::Applied(1));
    assert_eq!(*board.media_writes.borrow(), vec![item]);
}

#[test]
fn the_viewers_image_is_not_echoed_back() {
    let board = MediaBoard::default();
    let mut ch = ClipboardChannel::with_caps(Box::new(board.clone()), &media_caps(), 0);
    let png = ClipboardItem::Png(vec![5; 100_000]);
    let mut applied = None;
    for part in viewer_parts(png.clone()) {
        if let Received::Applied(seq) = ch.on_part(part, true) {
            applied = Some(seq);
        }
    }
    assert_eq!(applied, Some(1));
    assert_eq!(*board.media_writes.borrow(), vec![png]);
    for t in 1..8 {
        assert!(ch.poll(t * POLL_INTERVAL_US, true).is_none());
    }
}

#[test]
fn a_host_image_over_the_bound_is_counted_not_sent() {
    let board = MediaBoard::default();
    let mut ch = ClipboardChannel::with_caps(Box::new(board.clone()), &media_caps(), 0);
    board.copy_media(ClipboardItem::Png(vec![0; MAX_CLIPBOARD_MEDIA + 1]));
    assert!(ch.poll(POLL_INTERVAL_US, true).is_none());
    assert_eq!(ch.counters().local_media_too_large, 1);
    assert!(ch.counters().log_line().is_some_and(|l| l.contains("1 local images or files")));
}
