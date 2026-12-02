use super::*;
use tokio::sync::mpsc;
use tokio::time::Instant;

type Frames = std::pin::Pin<Box<dyn Stream<Item = Result<Message, std::convert::Infallible>> + Send>>;

/// acpmux as a stream of frames fed by `tx`.
fn acpmux() -> (mpsc::UnboundedSender<Message>, Frames) {
    let (tx, mut rx) = mpsc::unbounded_channel::<Message>();
    let frames = futures_util::stream::poll_fn(move |cx| rx.poll_recv(cx).map(|m| m.map(Ok)));
    (tx, Box::pin(frames))
}

/// `elapsed` is `expected`, give or take the timer's millisecond.
fn about(elapsed: Duration, expected: Duration) {
    assert!(
        elapsed >= expected && elapsed < expected + Duration::from_millis(5),
        "{elapsed:?} vs {expected:?}"
    );
}

fn notice() -> Message {
    Message::Text(json!({"jsonrpc":"2.0","method":"session/update","params":{}}).to_string().into())
}

#[tokio::test(start_paused = true)]
async fn an_acpmux_that_keeps_talking_is_waited_for_past_the_old_round_trip() {
    // Leo, 2026-11-24: "if it's making good progress, it shiukd be allowed to keep going?"
    // A frame every 8 s for 2 minutes against the 10 s bound that used to count from the send:
    // the answer at 2 minutes is taken, not refused.
    let (tx, mut frames) = acpmux();
    let talker = tokio::spawn(async move {
        for _ in 0..15 {
            tokio::time::sleep(Duration::from_secs(8)).await;
            tx.send(notice()).unwrap();
        }
        let answer = json!({"jsonrpc":"2.0","id":"mailbox-1","result":{"ok":true}});
        tx.send(Message::Text(answer.to_string().into())).unwrap();
        tx
    });
    let started = Instant::now();
    let answer = answer_within(&mut frames, "mailbox-1", ACPMUX_SILENCE, Some(ACPMUX_CAP)).await;
    assert_eq!(answer, Ok(json!({"ok":true})));
    about(started.elapsed(), Duration::from_secs(120));
    drop(talker.await.unwrap());
}

#[tokio::test(start_paused = true)]
async fn a_silent_acpmux_is_given_up_at_the_silence_bound_and_the_reply_kept() {
    let (tx, mut frames) = acpmux();
    let started = Instant::now();
    let answer = answer_within(&mut frames, "mailbox-1", ACPMUX_SILENCE, Some(ACPMUX_CAP)).await;
    assert!(matches!(answer, Err(Rejection::Unavailable(_))), "{answer:?}");
    about(started.elapsed(), ACPMUX_SILENCE);
    drop(tx);
}

#[tokio::test(start_paused = true)]
async fn an_acpmux_that_talked_then_went_quiet_is_given_up_one_bound_after_its_last_frame() {
    let (tx, mut frames) = acpmux();
    let talker = tokio::spawn(async move {
        for _ in 0..3 {
            tokio::time::sleep(Duration::from_secs(8)).await;
            tx.send(notice()).unwrap();
        }
        tx
    });
    let started = Instant::now();
    let answer = answer_within(&mut frames, "mailbox-1", ACPMUX_SILENCE, Some(ACPMUX_CAP)).await;
    assert!(matches!(answer, Err(Rejection::Unavailable(_))), "{answer:?}");
    about(started.elapsed(), Duration::from_secs(24) + ACPMUX_SILENCE);
    drop(talker.await.unwrap());
}

#[tokio::test(start_paused = true)]
async fn an_acpmux_that_talks_forever_without_answering_ends_at_the_backstop_kept() {
    let (tx, mut frames) = acpmux();
    let talker = tokio::spawn(async move {
        while tx.send(notice()).is_ok() {
            tokio::time::sleep(Duration::from_secs(5)).await;
        }
    });
    let started = Instant::now();
    let answer = answer_within(&mut frames, "mailbox-1", ACPMUX_SILENCE, Some(ACPMUX_CAP)).await;
    assert!(matches!(answer, Err(Rejection::Unavailable(_))), "{answer:?}");
    about(started.elapsed(), ACPMUX_CAP);
    drop(frames);
    talker.await.unwrap();
}
