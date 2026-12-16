//! The call state machine against a fake carrier, Chief, transcriber and voice.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::Result;
use serde_json::Value;
use tokio::sync::mpsc;

use super::*;
use crate::chief_phone::BoxFuture;
use crate::chief_phone::chief::Attachment;
use crate::chief_phone::vad::tests::{hiss, tone};

/// Hears the next queued line for each segment.
#[derive(Default)]
pub(crate) struct FakeStt(pub Mutex<VecDeque<String>>);

impl Transcriber for FakeStt {
    fn transcribe(&self, samples: Vec<i16>, _rate: u32) -> BoxFuture<'_, Result<String>> {
        assert!(!samples.is_empty());
        let line = self.0.lock().unwrap().pop_front().unwrap_or_default();
        Box::pin(async move { Ok(line) })
    }
}

/// Half a second of tone per sentence; remembers what it said.
#[derive(Default)]
pub(crate) struct FakeTts(pub Mutex<Vec<String>>);

impl Speaker for FakeTts {
    fn synthesize(&self, sentence: String) -> BoxFuture<'_, Result<Vec<i16>>> {
        self.0.lock().unwrap().push(sentence);
        Box::pin(async { Ok(tone(3000.0).repeat(25)) })
    }
}

/// Answers each line with the queued replies, after `delay`.
#[derive(Default)]
pub(crate) struct FakeChief {
    pub asked: Mutex<Vec<(String, &'static str)>>,
    pub replies: Mutex<VecDeque<Vec<String>>>,
    pub delay: Duration,
}

impl Chief for FakeChief {
    fn ask(&self, line: String, via: &'static str) -> BoxFuture<'_, Result<mpsc::Receiver<String>>> {
        self.asked.lock().unwrap().push((line, via));
        let replies = self.replies.lock().unwrap().pop_front().unwrap_or_default();
        let delay = self.delay;
        Box::pin(async move {
            let (tx, rx) = mpsc::channel(8);
            tokio::spawn(async move {
                tokio::time::sleep(delay).await;
                for reply in replies {
                    if tx.send(reply).await.is_err() {
                        return;
                    }
                }
            });
            Ok(rx)
        })
    }

    fn post(
        &self,
        text: String,
        via: &'static str,
        _attachment: Option<Attachment>,
    ) -> BoxFuture<'_, Result<()>> {
        self.asked.lock().unwrap().push((text, via));
        Box::pin(async { Ok(()) })
    }
}

struct Call {
    carrier: mpsc::Sender<String>,
    out: mpsc::Receiver<String>,
    stt: Arc<FakeStt>,
    tts: Arc<FakeTts>,
    chief: Arc<FakeChief>,
    ended: tokio::task::JoinHandle<Ended>,
}

fn limits() -> Limits {
    Limits {
        idle: Duration::from_secs(60),
        max: Duration::from_secs(600),
        start_wait: Duration::from_secs(2),
        first_progress: Duration::from_millis(1500),
        progress_every: Duration::from_secs(6),
        reply_wait: Duration::from_secs(30),
        lead_frames: 3,
    }
}

fn start_call(lines: &[&str], replies: Vec<Vec<&str>>, delay: Duration, limits: Limits) -> Call {
    let stt = Arc::new(FakeStt(Mutex::new(lines.iter().map(|s| (*s).to_owned()).collect())));
    let tts = Arc::new(FakeTts::default());
    let chief = Arc::new(FakeChief {
        replies: Mutex::new(
            replies.into_iter().map(|r| r.into_iter().map(str::to_owned).collect()).collect(),
        ),
        delay,
        ..FakeChief::default()
    });
    let (carrier, incoming) = mpsc::channel(4096);
    let (out_tx, out) = mpsc::channel(4096);
    let deps = Deps { stt: stt.clone(), tts: tts.clone(), chief: chief.clone(), limits };
    let ended = tokio::spawn(run(incoming, out_tx, deps));
    Call { carrier, out, stt, tts, chief, ended }
}

impl Call {
    async fn send_frames(&self, frame: &[i16], count: usize) {
        let text = media::media(Some("MZ1"), &media::encode(frame));
        for _ in 0..count {
            self.carrier.send(text.clone()).await.unwrap();
        }
    }

    /// A settled caller line: 400 ms of speech and 700 ms of quiet.
    async fn say_line(&self) {
        self.send_frames(&tone(6000.0), 20).await;
        self.send_frames(&hiss(), 35).await;
    }

    /// Our frames until one matches `event` (and its name, for a mark).
    async fn until(&mut self, event: &str) -> Vec<Value> {
        let mut seen = Vec::new();
        loop {
            let frame = tokio::time::timeout(Duration::from_secs(120), self.out.recv())
                .await
                .unwrap_or_else(|_| panic!("no {event} frame; saw {} frames", seen.len()))
                .unwrap_or_else(|| panic!("the call ended before a {event} frame"));
            let value: Value = serde_json::from_str(&frame).unwrap();
            let done = value["event"] == event;
            seen.push(value);
            if done {
                return seen;
            }
        }
    }
}

#[tokio::test(start_paused = true)]
async fn greets_then_answers_a_line_with_the_chiefs_reply_and_ends_on_stop() {
    let mut call = start_call(
        &["what's on my calendar"],
        vec![vec!["**Two** meetings. First at 10."]],
        Duration::ZERO,
        limits(),
    );
    call.carrier.send(r#"{"event":"connected"}"#.into()).await.unwrap();
    call.carrier.send(r#"{"event":"start","start":{"streamSid":"MZ1"}}"#.into()).await.unwrap();
    let greeting = call.until("mark").await;
    assert!(greeting.iter().all(|f| f["streamSid"] == "MZ1"));
    assert_eq!(greeting.iter().filter(|f| f["event"] == "media").count(), 25);
    assert_eq!(call.tts.0.lock().unwrap()[0], GREETING);

    call.say_line().await;
    call.until("mark").await;
    call.until("mark").await;
    assert_eq!(call.chief.asked.lock().unwrap().clone(), [("what's on my calendar".to_owned(), "call")]);
    let said = call.tts.0.lock().unwrap().clone();
    assert_eq!(said[1..], ["Two meetings.", "First at 10."]);
    assert!(call.stt.0.lock().unwrap().is_empty());

    call.carrier.send(r#"{"event":"stop"}"#.into()).await.unwrap();
    assert_eq!(call.ended.await.unwrap(), Ended::CarrierStop);
}

#[tokio::test(start_paused = true)]
async fn barge_in_sends_clear_drops_the_rest_and_takes_the_new_line() {
    let long = vec!["One. Two. Three. Four. Five. Six."];
    let mut call = start_call(
        &["tell me everything", "stop, just the first"],
        vec![long, vec!["Sure."]],
        Duration::ZERO,
        limits(),
    );
    call.carrier.send(r#"{"event":"start","start":{"streamSid":"MZ1"}}"#.into()).await.unwrap();
    call.until("mark").await;
    call.say_line().await;
    // The reply is playing: its first sentence's mark.
    call.until("mark").await;
    // The caller talks over it for 200 ms and more.
    call.send_frames(&tone(6000.0), 15).await;
    let frames = call.until("clear").await;
    assert!(frames.last().unwrap()["streamSid"] == "MZ1");
    call.send_frames(&hiss(), 35).await;
    // The new line goes to the Chief, whose answer is spoken; the rest of the old reply is not.
    let after = call.until("mark").await;
    assert!(after.iter().any(|f| f["event"] == "media"));
    let asked: Vec<String> = call.chief.asked.lock().unwrap().iter().map(|(l, _)| l.clone()).collect();
    assert_eq!(asked, ["tell me everything", "stop, just the first"]);
    let said = call.tts.0.lock().unwrap().clone();
    assert!(said.contains(&"Sure.".to_owned()), "{said:?}");
    assert!(!said.contains(&"Six.".to_owned()), "the rest of the reply was dropped: {said:?}");
    drop(call.carrier);
    assert_eq!(call.ended.await.unwrap(), Ended::RoomClosed);
}

#[tokio::test(start_paused = true)]
async fn saying_goodbye_says_bye_and_hangs_up() {
    let mut call = start_call(&["okay, bye Chief"], vec![], Duration::ZERO, limits());
    call.carrier.send(r#"{"event":"start","start":{"streamSid":"MZ1"}}"#.into()).await.unwrap();
    call.until("mark").await;
    call.say_line().await;
    let frames = call.until("hangup").await;
    assert!(frames.iter().any(|f| f["event"] == "media"), "Bye. was said");
    assert_eq!(call.tts.0.lock().unwrap().last().unwrap(), BYE);
    assert!(call.chief.asked.lock().unwrap().is_empty(), "a goodbye is not sent to the Chief");
    assert_eq!(call.ended.await.unwrap(), Ended::CallerBye);
}

#[tokio::test(start_paused = true)]
async fn the_idle_limit_and_the_maximum_end_the_call_with_a_hangup() {
    let mut idle = limits();
    idle.idle = Duration::from_secs(5);
    let mut call = start_call(&[], vec![], Duration::ZERO, idle);
    call.carrier.send(r#"{"event":"start","start":{"streamSid":"MZ1"}}"#.into()).await.unwrap();
    call.until("hangup").await;
    assert_eq!(call.ended.await.unwrap(), Ended::Idle);

    let mut max = limits();
    max.max = Duration::from_secs(8);
    let mut call = start_call(&[], vec![], Duration::ZERO, max);
    // The caller keeps talking (nothing settles), so only the maximum ends it.
    let talker = {
        let carrier = call.carrier.clone();
        tokio::spawn(async move {
            let text = media::media(None, &media::encode(&tone(6000.0)));
            loop {
                if carrier.send(text.clone()).await.is_err() {
                    return;
                }
                tokio::time::sleep(media::FRAME).await;
            }
        })
    };
    call.until("hangup").await;
    talker.abort();
    assert_eq!(call.ended.await.unwrap(), Ended::MaxLength);
}

#[tokio::test(start_paused = true)]
async fn a_slow_chief_gets_progress_phrases() {
    let mut call = start_call(&["build status"], vec![vec!["All green."]], Duration::from_secs(12), limits());
    call.carrier.send(r#"{"event":"start","start":{"streamSid":"MZ1"}}"#.into()).await.unwrap();
    call.until("mark").await;
    call.say_line().await;
    // Greeting, "One moment." (1.5 s), "Chief is looking that up." (6 s after "One moment." finished
    // playing, about 8 s), then the reply at 12 s, before a third phrase would be due (about 14.5 s).
    for _ in 0..3 {
        call.until("mark").await;
    }
    let said = call.tts.0.lock().unwrap().clone();
    assert_eq!(said, [GREETING, PROGRESS[0], PROGRESS[1], "All green."]);
    drop(call.carrier);
    assert_eq!(call.ended.await.unwrap(), Ended::RoomClosed);
}

#[test]
fn goodbyes_are_only_goodbyes() {
    for line in ["Bye.", "Goodbye!", "good bye", "Okay, bye Chief.", "Thanks, bye", "Hang up.", "bye bye"] {
        assert!(is_goodbye(line), "{line}");
    }
    for line in
        ["Say bye to Sam", "Hang up the meeting invite", "goodbye email draft", "", "byebye now later"]
    {
        assert!(!is_goodbye(line), "{line}");
    }
}
