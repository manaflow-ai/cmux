use super::*;
use cmux_tab_snapshots::wire::{Delta, Manifest, encode_blob};
use cmux_tab_snapshots::{Kind, Mime, RowPatch};

fn h(bytes: &[u8]) -> BlobHash {
    BlobHash::of(bytes)
}

fn row(id: &str, favicon: &[u8], thumb: &[u8]) -> Row {
    Row {
        tab_id: id.to_owned(),
        title: id.to_uppercase(),
        kind: Kind::Browser,
        favicon_hash: Some(h(favicon)),
        thumb_hash: Some(h(thumb)),
        thumb_mime: Mime::Jpeg,
        ..Row::default()
    }
}

fn manifest(rev: u64, rows: Vec<Row>) -> Vec<u8> {
    Message::Manifest(Manifest { epoch: "e1".into(), rev, rows }).encode()
}

/// A written frame without its length, which must be the whole write.
fn unframed(written: &[u8]) -> Vec<u8> {
    let mut deframer = Deframer::new(1 << 20);
    deframer.push(written);
    let frame = deframer.next_frame().expect("under the cap").expect("a whole frame");
    assert_eq!(deframer.pending(), 0, "one frame per write");
    frame
}

/// One whole frame from the Mac, read in one piece.
fn recv(mirror: &TabsMirror, frame: Vec<u8>) -> TabsEvent {
    let mut events = mirror.receive(framed(&frame));
    assert_eq!(events.len(), 1, "one event per frame");
    events.remove(0)
}

fn wants(frames: &[Vec<u8>]) -> Vec<BlobHash> {
    assert_eq!(frames.len(), 1, "one want frame");
    match Message::decode(&unframed(&frames[0])) {
        Ok(Message::Want(hashes)) => hashes,
        other => panic!("not a want: {other:?}"),
    }
}

fn three() -> Vec<Row> {
    vec![row("a", b"f1", b"ta"), row("b", b"f1", b"tb"), row("c", b"f2", b"tc")]
}

#[test]
fn near_cards_fill_whole_then_other_favicons_then_other_pictures() {
    let rows = three();
    let order = want_order(&rows, &["c".to_owned()], |_| false);
    assert_eq!(order, vec![h(b"f2"), h(b"tc"), h(b"f1"), h(b"ta"), h(b"tb")]);
    // What the phone holds is never asked for, and no near card means tab order.
    let held = h(b"f1");
    let order = want_order(&rows, &[], |hash| *hash == held);
    assert_eq!(order, vec![h(b"f2"), h(b"ta"), h(b"tb"), h(b"tc")]);
}

#[test]
fn a_manifest_shows_rows_and_asks_for_what_the_disk_lacks() {
    let mirror = TabsMirror::new(vec![h(b"f1").to_hex(), "not-a-hash".to_owned()]);
    let TabsEvent::Rows { epoch, rev, rows, send } = recv(&mirror, manifest(7, three())) else {
        panic!("rows expected");
    };
    assert_eq!(epoch, "e1", "the rows say which run named their tabs");
    assert_eq!(rev, 7);
    assert_eq!(rows.iter().map(|r| r.tab_id.as_str()).collect::<Vec<_>>(), ["a", "b", "c"]);
    assert_eq!(rows[0].favicon_hash, Some(h(b"f1").to_hex()));
    assert_eq!(rows[0].thumb_mime, "image/jpeg");
    assert!(rows.iter().all(|r| !r.filled));
    assert_eq!(wants(&send), vec![h(b"f2"), h(b"ta"), h(b"tb"), h(b"tc")]);
}

#[test]
fn a_row_carries_the_tabs_durable_key_and_none_when_the_mac_sends_none() {
    let mirror = TabsMirror::new(Vec::new());
    let keyed = Row { tab_key: "res-a".to_owned(), ..row("a", b"f1", b"ta") };
    let TabsEvent::Rows { rows, .. } = recv(&mirror, manifest(1, vec![keyed, row("b", b"f1", b"tb")])) else {
        panic!("rows expected");
    };
    assert_eq!(rows[0].tab_key, "res-a");
    assert_eq!(rows[1].tab_key, "", "an older Mac sends no key");
}

#[test]
fn a_blob_is_handed_over_with_the_cards_it_fills() {
    let mirror = TabsMirror::new(Vec::new());
    recv(&mirror, manifest(1, three()));
    let event = recv(&mirror, encode_blob(h(b"f1"), Mime::Png, b"f1"));
    assert_eq!(
        event,
        TabsEvent::Blob {
            hash: h(b"f1").to_hex(),
            mime: "image/png".to_owned(),
            bytes: b"f1".to_vec(),
            fresh: true,
            tab_ids: vec!["a".to_owned(), "b".to_owned()],
        }
    );
    recv(&mirror, encode_blob(h(b"ta"), Mime::Jpeg, b"ta"));
    let rows = mirror.rows();
    assert!(rows[0].filled);
    assert!(!rows[1].filled);
}

#[test]
fn a_blob_that_does_not_hash_to_its_name_is_dropped() {
    let mirror = TabsMirror::new(Vec::new());
    recv(&mirror, manifest(1, three()));
    let event = recv(&mirror, encode_blob(h(b"ta"), Mime::Jpeg, b"other bytes"));
    assert!(matches!(event, TabsEvent::Dropped { .. }), "{event:?}");
    assert!(!mirror.rows()[0].filled);
    assert!(matches!(recv(&mirror, Vec::new()), TabsEvent::Dropped { .. }));
    assert!(matches!(recv(&mirror, vec![0x7f, b'{', b'}']), TabsEvent::Dropped { .. }));
}

#[test]
fn scrolling_reorders_the_want_and_an_unchanged_order_writes_nothing() {
    let mirror = TabsMirror::new(Vec::new());
    recv(&mirror, manifest(1, three()));
    let send = mirror.set_near(vec!["c".to_owned(), "b".to_owned()]);
    assert_eq!(wants(&send), vec![h(b"f2"), h(b"tc"), h(b"f1"), h(b"tb"), h(b"ta")]);
    assert!(mirror.set_near(vec!["c".to_owned(), "b".to_owned()]).is_empty());
    // A blob arriving does not make the phone ask again for the rest.
    recv(&mirror, encode_blob(h(b"f2"), Mime::Png, b"f2"));
    assert!(mirror.set_near(vec!["c".to_owned(), "b".to_owned()]).is_empty());
}

#[test]
fn a_delta_off_its_base_is_a_gap_that_resumes_from_the_phones_rev() {
    let mirror = TabsMirror::new(Vec::new());
    recv(&mirror, manifest(5, three()));
    let delta = |base_rev, rev| {
        Message::Delta(Delta {
            epoch: "e1".into(),
            rev,
            base_rev,
            changed: vec![RowPatch {
                tab_id: "a".into(),
                title: Some("Renamed".into()),
                ..RowPatch::default()
            }],
            removed: vec!["b".into()],
            order: None,
        })
        .encode()
    };
    let TabsEvent::Gap { send } = recv(&mirror, delta(9, 10)) else {
        panic!("gap expected");
    };
    assert_eq!(send.len(), 1);
    assert!(matches!(Message::decode(&unframed(&send[0])), Ok(Message::Resume(r)) if r.rev == 5));
    assert_eq!(mirror.rev(), Some(5));
    let TabsEvent::Rows { rev, rows, .. } = recv(&mirror, delta(5, 6)) else {
        panic!("rows expected");
    };
    assert_eq!(rev, 6);
    assert_eq!(rows.iter().map(|r| r.title.as_str()).collect::<Vec<_>>(), ["Renamed", "C"]);
}

#[test]
fn frames_cut_anywhere_by_the_link_give_the_same_events() {
    let stream: Vec<u8> = [
        manifest(1, three()),
        encode_blob(h(b"f1"), Mime::Png, b"f1"),
        encode_blob(h(b"ta"), Mime::Jpeg, b"ta"),
    ]
    .iter()
    .flat_map(|frame| framed(frame))
    .collect();
    let whole = TabsMirror::new(Vec::new()).receive(stream.clone());
    assert_eq!(whole.len(), 3);
    for size in [1, 3, 5, 64] {
        let mirror = TabsMirror::new(Vec::new());
        let events: Vec<TabsEvent> =
            stream.chunks(size).flat_map(|piece| mirror.receive(piece.to_vec())).collect();
        assert_eq!(events, whole, "chunks of {size}");
        assert!(mirror.rows()[0].filled);
    }
}

#[test]
fn a_frame_over_the_cap_breaks_the_channel_and_link_up_starts_clean() {
    let mirror = TabsMirror::new(Vec::new());
    recv(&mirror, manifest(1, three()));
    let over = u32::try_from(MAC_FRAME_CAP.saturating_add(1)).expect("fits").to_be_bytes().to_vec();
    let events = mirror.receive(over);
    assert!(matches!(events.as_slice(), [TabsEvent::Broken { .. }]), "{events:?}");
    // The next channel does not read the old one's bytes.
    mirror.link_up(TabsViewport::default());
    let event = recv(&mirror, encode_blob(h(b"f1"), Mime::Png, b"f1"));
    assert!(matches!(event, TabsEvent::Blob { fresh: true, .. }), "{event:?}");
    assert_eq!(mirror.rev(), Some(1));
}

#[test]
fn link_up_says_have_then_resume_then_viewport() {
    let viewport = TabsViewport { card_pixel_width: 576, ..TabsViewport::default() };
    let fresh = TabsMirror::new(Vec::new());
    let frames = fresh.link_up(viewport.clone());
    assert_eq!(frames.len(), 1, "a first launch sends only its viewport");
    assert!(matches!(
        Message::decode(&unframed(&frames[0])),
        Ok(Message::Viewport(v)) if v.card_pixel_width == 576
    ));

    let mirror = TabsMirror::new(vec![h(b"f1").to_hex()]);
    recv(&mirror, manifest(3, three()));
    let kinds: Vec<u8> = mirror.link_up(viewport).iter().map(|f| unframed(f)[0]).collect();
    assert_eq!(kinds, [0x03, 0x04, 0x01]);
    // After a reconnect the Mac has no want of this phone's: the next one is written
    // even though the list did not change.
    assert_eq!(mirror.set_near(Vec::new()).len(), 1);
}

#[test]
fn a_page_frame_is_asked_first_and_keeps_the_cards_in_the_list() {
    let mut rows = three();
    rows[1].frame_hash = Some(h(b"page-b"));
    let mirror = TabsMirror::new(Vec::new());
    recv(&mirror, manifest(1, rows));
    assert!(mirror.want_frame("a".to_owned()).is_empty(), "no frame on that row");
    let order = wants(&mirror.want_frame("b".to_owned()));
    assert_eq!(order[0], h(b"page-b"));
    assert_eq!(order.len(), 6);
}

#[test]
fn only_blobs_no_row_shows_may_be_deleted() {
    let mirror = TabsMirror::new(Vec::new());
    let old = h(b"closed tab").to_hex();
    let names = vec![old.clone(), h(b"ta").to_hex(), h(b"f1").to_hex()];
    assert!(mirror.unreferenced(names.clone()).is_empty(), "nothing known before a manifest");
    recv(&mirror, manifest(1, three()));
    assert_eq!(mirror.unreferenced(names), vec![old]);
}

/// The mirror lives across reconnects: a blob the phone deleted is not in the next
/// `have`, and a row naming it again (a closed page reopened) asks for it.
#[test]
fn a_deleted_blob_is_not_claimed_on_reconnect_and_is_asked_for_again() {
    let gone = row("d", b"f-reopened", b"td");
    let mirror = TabsMirror::new(vec![h(b"f-reopened").to_hex(), h(b"td").to_hex()]);
    recv(&mirror, manifest(1, three()));
    let deleted = mirror.unreferenced(vec![h(b"f-reopened").to_hex(), h(b"td").to_hex()]);
    assert_eq!(deleted.len(), 2);
    let frames = mirror.link_up(TabsViewport::default());
    let have = frames.iter().find_map(|f| match Message::decode(&unframed(f)) {
        Ok(Message::Have(hashes)) => Some(hashes),
        _ => None,
    });
    assert!(have.is_none(), "nothing held any more: {have:?}");
    let mut rows = three();
    rows.push(gone);
    let TabsEvent::Rows { rows, send, .. } = recv(&mirror, manifest(2, rows)) else {
        panic!("rows expected");
    };
    assert!(!rows[3].filled, "a deleted blob does not fill its card");
    let wanted = wants(&send);
    assert!(wanted.contains(&h(b"f-reopened")) && wanted.contains(&h(b"td")), "{wanted:?}");
}

/// What the phone needs on the wire to paint the overview of 29 tabs: the cold manifest,
/// one tab's delta, and nothing when nothing visible changed. Frames come from the real
/// `Producer` and `Session` (no push, so blobs are not counted here: they are separate
/// frames, sized by the Mac's encoder). Bytes are framed (4-byte length included), before
/// any link compression. Run with `--nocapture` to see the numbers.
#[test]
fn wire_bytes_the_phone_needs_for_29_tabs() {
    use cmux_tab_snapshots::{FaviconInput, ImageInput, Observation, Producer, ScreenInput, Session};

    const SITES: [(&str, &str); 20] = [
        ("Pull requests · manaflow-ai/cmux", "https://github.com/manaflow-ai/cmux/pulls"),
        ("Inbox (14) - leo@example.com - Gmail", "https://mail.google.com/mail/u/0/#inbox"),
        (
            "Linear - CMUX-4821 Tab overview blank previews",
            "https://linear.app/manaflow/issue/CMUX-4821/tab-overview-blank-previews",
        ),
        ("Slack | #cmux-leo | Manaflow", "https://app.slack.com/client/T01ABCDEF/C02GHIJKL"),
        (
            "Rust std::collections::HashMap - Rust",
            "https://doc.rust-lang.org/std/collections/struct.HashMap.html",
        ),
        ("Vercel - cmux-web - Deployments", "https://vercel.com/manaflow/cmux-web/deployments"),
        (
            "Google Calendar - Week of 22 Nov 2026",
            "https://calendar.google.com/calendar/u/0/r/week/2026/11/22",
        ),
        ("Hacker News", "https://news.ycombinator.com/"),
        (
            "Stack Overflow - Where developers learn, share, & build careers",
            "https://stackoverflow.com/questions/tagged/rust",
        ),
        ("Apple Developer Documentation - UIKit", "https://developer.apple.com/documentation/uikit"),
        (
            "Figma - cmux next iPhone overview",
            "https://www.figma.com/design/AbCdEf123456/cmux-next-iPhone-overview",
        ),
        ("Notion - Roadmap Q4", "https://www.notion.so/manaflow/Roadmap-Q4-0123456789abcdef0123456789abcdef"),
        (
            "Sentry - Issues - cmux-mobile-host",
            "https://sentry.io/organizations/manaflow/issues/?project=4501234567",
        ),
        (
            "PostHog - Insights - Weekly active devices",
            "https://us.posthog.com/project/12345/insights/AbCdEfGh",
        ),
        ("Anthropic Console - Usage", "https://console.anthropic.com/settings/usage"),
        (
            "Wikipedia - Content-addressable storage",
            "https://en.wikipedia.org/wiki/Content-addressable_storage",
        ),
        ("YouTube - Rust in 100 Seconds", "https://www.youtube.com/watch?v=5C_HPTJg5ek"),
        (
            "Cloudflare Dashboard - manaflow.com - DNS",
            "https://dash.cloudflare.com/0123456789abcdef/manaflow.com/dns",
        ),
        (
            "MDN Web Docs - IntersectionObserver",
            "https://developer.mozilla.org/en-US/docs/Web/API/IntersectionObserver",
        ),
        ("Stripe Dashboard - Payments", "https://dashboard.stripe.com/payments"),
    ];

    // Realistic size classes for the blobs, only so the hashes differ; their bytes are
    // never sent in this test.
    let browser = |i: usize, title: &str, thumb_rev: u32| Observation {
        tab_id: format!("{}", 1000 + i),
        tab_key: String::new(),
        title: title.to_owned(),
        kind: Kind::Browser,
        favicon: Some(FaviconInput { mime: Mime::Png, bytes: format!("favicon-{}", i % 12).into_bytes() }),
        thumb: Some(ImageInput {
            mime: Mime::Jpeg,
            bytes: format!("thumb-{i}-{thumb_rev}").into_bytes(),
            width: 576,
            height: 768,
        }),
        screen: None,
        frame: None,
        captured_at_ms: 1_763_900_000_000 + i64::from(thumb_rev),
    };
    let terminal = |i: usize, title: &str| Observation {
        tab_id: format!("{}", 1000 + i),
        tab_key: String::new(),
        title: title.to_owned(),
        kind: if i.is_multiple_of(2) { Kind::Terminal } else { Kind::Agent },
        favicon: None,
        thumb: None,
        screen: Some(ScreenInput { text: format!("$ cargo test {i}\n"), cols: 120, rows: 40 }),
        frame: None,
        captured_at_ms: 1_763_900_000_000,
    };

    let mut producer = Producer::new("0f3a9c1e7b2d4c58", 0, 256, 64);
    for i in 0..29 {
        if i < 20 {
            let (title, _url) = SITES[i];
            producer.observe(browser(i, title, 0));
        } else {
            let title = [
                "~/Projects/cmux — zsh",
                "cargo test -p cmux-mobile-link-ffi",
                "claude — ios-tabs-phone-mirror",
                "codex — lane review",
                "htop",
                "ssh cosmic-gray",
                "claude — perf lane",
                "tail -f host.log",
                "git log --oneline",
            ][i - 20];
            producer.observe(terminal(i, title));
        }
    }
    // 20 browser tabs plus 9 terminals and agents.
    assert_eq!(producer.rows().len(), 29);

    let mut session = Session::without_push();
    session.on_message(Message::Viewport(Viewport::default())).expect("viewport");
    let cold = session.next_frame(&producer).expect("a cold manifest");
    assert_eq!(cold[0], 0x11, "a manifest");
    assert!(session.next_frame(&producer).is_none(), "no push: no blobs, no second frame");
    let cold_framed = framed(&cold).len();

    // One tab's page loads: new title and a new thumbnail.
    assert!(producer.observe(browser(3, "Slack | #cmux-leo | Manaflow (2 new)", 1)));
    let one = session.next_frame(&producer).expect("one delta");
    assert_eq!(one[0], 0x12, "a delta");
    assert!(session.next_frame(&producer).is_none());
    let delta_framed = framed(&one).len();

    // The same content again, only recaptured later: no rev, no frame.
    assert!(!producer.observe(browser(3, "Slack | #cmux-leo | Manaflow (2 new)", 1)));
    let mut again = browser(3, "Slack | #cmux-leo | Manaflow (2 new)", 1);
    again.captured_at_ms += 60_000;
    assert!(!producer.observe(again));
    let idle_frames = std::iter::from_fn(|| session.next_frame(&producer)).count();

    println!(
        "tabs wire: cold manifest, 29 tabs (20 browser, 9 terminal/agent): {cold_framed} framed bytes, {} bytes per row",
        cold_framed / 29
    );
    println!("tabs wire: one-tab delta (title + thumbnail hash): {delta_framed} framed bytes");
    println!("tabs wire: nothing visible changed: {idle_frames} frames, 0 framed bytes");
    println!(
        "tabs wire: one-tab delta is {:.1}% of the manifest",
        100.0 * delta_framed as f64 / cold_framed as f64
    );

    // The property: a change costs a small slice of the manifest, a non-change costs nothing.
    assert!(cold_framed / 29 < 600, "a row stays a few hundred bytes: {}", cold_framed / 29);
    assert!(delta_framed * 10 < cold_framed, "one-tab delta {delta_framed} vs manifest {cold_framed}");
    assert_eq!(idle_frames, 0);
    // And the phone paints from it: the delta applies on the mirror.
    let mirror = TabsMirror::new(Vec::new());
    recv(&mirror, cold);
    let TabsEvent::Rows { rows, .. } = recv(&mirror, one) else { panic!("rows expected") };
    assert_eq!(rows.len(), 29);
    assert_eq!(rows[3].title, "Slack | #cmux-leo | Manaflow (2 new)");
}
