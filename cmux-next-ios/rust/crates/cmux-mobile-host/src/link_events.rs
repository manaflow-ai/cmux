//! `link-events` (`link-events-v1`): the phone's own account of why its links ended.
//!
//! The phone keeps a journal of its link moments (`cmux_mobile_link::link_journal`: the app
//! leaving or coming back to the screen, the process paused, a network path change, a dial,
//! a link up and a link closed with its reason and errno) and hands the lines this Mac has not
//! had to it on each new link: one data frame per line, then `{"done":true}`. Each line is
//! written to hostd's log as a `phone link event`, beside this Mac's own `link down` lines,
//! and the phone gets `{"logged":N}`. Timestamps, kinds and short reasons only: no content,
//! no keys. A line that does not parse is dropped and counted; the channel goes on.
//! Phones only (`peer.rs`: not offered to machines), after pairing like every service.

use bytes::Bytes;
use cmux_mobile_link::ChannelEvent;
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use cmux_mobile_link::link_journal::{Line, MAX_DETAIL, clean_detail};

use crate::services::Refusal;

/// The service's name on the link.
pub const SERVICE: &str = cmux_mobile_link::link_journal::SERVICE;
/// Most lines one channel may carry (the phone keeps 300).
pub const MAX_LINES: usize = 400;
/// Largest line.
pub const MAX_LINE_BYTES: usize = 2 * 1024;

/// What one frame from the phone is.
#[derive(Debug, PartialEq)]
pub enum Frame {
    Line(Line),
    Done,
    Invalid,
}

/// Parse one frame: a journal line (its detail cleaned again), `{"done":true}`, or neither.
pub fn parse(bytes: &[u8]) -> Frame {
    if bytes.len() > MAX_LINE_BYTES {
        return Frame::Invalid;
    }
    if let Ok(value) = serde_json::from_slice::<serde_json::Value>(bytes)
        && value.get("done").and_then(serde_json::Value::as_bool) == Some(true)
    {
        return Frame::Done;
    }
    match serde_json::from_slice::<Line>(bytes) {
        Ok(mut line) => {
            line.detail = clean_detail(&line.detail);
            debug_assert!(line.detail.chars().count() <= MAX_DETAIL);
            Frame::Line(line)
        }
        Err(_) => Frame::Invalid,
    }
}

/// The phone's time of a line, as the log shows it (UTC, like the log's own times).
pub fn phone_time(at_ms: u64) -> String {
    let (days, ms) = (at_ms / 86_400_000, at_ms % 86_400_000);
    // Days since 1970-01-01 to a civil date (Howard Hinnant's `civil_from_days`).
    let z = i64::try_from(days).unwrap_or(i64::MAX / 2) + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    let (h, m, s, milli) = (ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000);
    format!("{year:04}-{month:02}-{day:02}T{h:02}:{m:02}:{s:02}.{milli:03}Z")
}

fn log(phone: &str, line: &Line) {
    let kind =
        serde_json::to_value(line.kind).ok().and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default();
    tracing::info!(
        phone,
        seq = line.seq,
        phone_at = %phone_time(line.at_ms),
        kind,
        detail = %line.detail,
        "phone link event"
    );
}

/// Take the phone's lines, log each, and answer how many were logged.
pub async fn serve(
    phone: &str,
    sender: &ChannelSender,
    mut receiver: ChannelReceiver,
) -> Result<(), Refusal> {
    let (mut logged, mut dropped) = (0usize, 0usize);
    for _ in 0..=MAX_LINES {
        match receiver.recv().await {
            Some(ChannelEvent::Data(bytes)) => match parse(&bytes) {
                Frame::Line(line) => {
                    log(phone, &line);
                    logged += 1;
                }
                Frame::Done => {
                    if dropped > 0 {
                        tracing::info!(phone, dropped, "phone link events dropped");
                    }
                    let reply = serde_json::json!({ "logged": logged }).to_string();
                    let _ = sender.send(Bytes::from(reply)).await;
                    return Ok(());
                }
                Frame::Invalid => dropped += 1,
            },
            Some(ChannelEvent::Closed(_)) | None => return Ok(()),
        }
    }
    Err(Refusal::new("too_large", format!("at most {MAX_LINES} link events at once")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use cmux_mobile_link::link_journal::Kind;

    #[test]
    fn a_journal_line_parses_and_its_detail_is_cleaned() {
        let line = br#"{"seq":4,"at_ms":1764556134000,"kind":"link_closed","detail":"a7274e12 quiet_ms=60012 read failed:\nreset (os error 54)"}"#;
        let Frame::Line(line) = parse(line) else { panic!("not a line") };
        assert_eq!(line.kind, Kind::LinkClosed);
        assert_eq!(line.detail, "a7274e12 quiet_ms=60012 read failed: reset (os error 54)");
        assert_eq!(phone_time(line.at_ms), "2025-12-01T02:28:54.000Z");
        assert_eq!(phone_time(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(phone_time(951_782_400_123), "2000-02-29T00:00:00.123Z");
    }

    #[test]
    fn done_ends_and_anything_else_is_dropped() {
        assert_eq!(parse(br#"{"done":true}"#), Frame::Done);
        assert_eq!(parse(br#"{"seq":1,"at_ms":2,"kind":"screen_content"}"#), Frame::Invalid);
        assert_eq!(parse(b"not json"), Frame::Invalid);
        assert_eq!(parse(&vec![b' '; MAX_LINE_BYTES + 1]), Frame::Invalid);
    }

    #[tokio::test]
    async fn the_phone_hands_its_journal_over_once() {
        use cmux_mobile_link::link_journal::{deliver, pending_count, record};
        use cmux_mobile_link::{Link, LinkConfig, Role};
        let (a, b) = tokio::io::duplex(64 * 1024);
        let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
        let mac = Link::new(b, Role::Mac, LinkConfig::default(), None);
        let served = tokio::spawn(async move {
            let incoming = mac.accept().await.expect("incoming");
            assert_eq!(incoming.service, SERVICE);
            let (sender, receiver) = incoming.channel.split();
            let served = serve("phone-under-test", &sender, receiver).await;
            (served.is_ok(), mac)
        });
        record(Kind::Background, "");
        record(Kind::Paused, "312 s");
        record(Kind::LinkClosed, "a7274e12 quiet_ms=60012 read failed: reset (os error 54)");
        let waiting = pending_count();
        assert!(waiting >= 3);
        assert_eq!(deliver(&phone).await.expect("delivered"), waiting);
        assert!(served.await.unwrap().0);
        // Marked sent: the next link carries nothing again.
        assert_eq!(pending_count(), 0);
    }

    #[test]
    fn every_kind_the_phone_records_parses_here() {
        for kind in [
            Kind::Launch,
            Kind::Background,
            Kind::Foreground,
            Kind::ScreenLocked,
            Kind::ScreenUnlocked,
            Kind::Paused,
            Kind::Path,
            Kind::Dial,
            Kind::DialFailed,
            Kind::LinkUp,
            Kind::LinkClosed,
        ] {
            let line = Line { seq: 1, at_ms: 0, kind, detail: "x".into() };
            assert_eq!(parse(&serde_json::to_vec(&line).unwrap()), Frame::Line(line));
        }
    }
}
