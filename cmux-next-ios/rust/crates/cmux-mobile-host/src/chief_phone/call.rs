//! One call, as the Mac answers it (DESIGN section 4): joining, a greeting, then turns of
//! listening, transcribing, thinking and speaking until someone hangs up.
//!
//! The call reads carrier frames from `incoming` (closed: the room closed) and writes its own to
//! `out`. Each settled caller line is one turn task: transcribe, ask the Chief, speak the reply a
//! sentence at a time while the next one is synthesized. Caller speech for 200 ms while the bridge
//! speaks is a barge-in: `clear`, the turn is dropped, and the line being said becomes the next
//! turn. A turn that waits on the Chief says a fixed phrase now and then (at most one every 6 s).
//!
//! Every turn logs its latency (`chief_phone` target): end of caller speech to the first reply
//! frame out, split into transcription, the Chief's first reply and the first sentence's synthesis.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::time::Duration;

use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use tokio::time::Instant;

use super::chief::Chief;
use super::media::{self, FRAME_SAMPLES, InFrame, Pacer};
use super::stt::Transcriber;
use super::tts::{self, Speaker};
use super::vad::{BargeIn, Vad, VadEvent};

pub const GREETING: &str = "Hi, it's Chief.";
pub const BYE: &str = "Bye.";
/// What the voice says while the Chief works, in turn (the first one first).
pub const PROGRESS: [&str; 3] = ["One moment.", "Chief is looking that up.", "Still working on it."];
/// When the Chief answers nothing in [`Limits::reply_wait`].
pub const SLOW_REPLY: &str = "Chief is still on it. The answer will be in the app.";
/// When the Chief cannot be reached at all.
pub const NO_CHIEF: &str = "Sorry, I can't reach Chief on this Mac right now.";

/// A call's timers.
#[derive(Debug, Clone, Copy)]
pub struct Limits {
    /// Nobody spoke and no turn worked for this long: "Bye." (2 min).
    pub idle: Duration,
    /// The longest call (30 min).
    pub max: Duration,
    /// The greeting waits this long for the carrier's `start` (its stream id).
    pub start_wait: Duration,
    /// The first progress phrase after this long without a reply.
    pub first_progress: Duration,
    /// Then at most one per this long.
    pub progress_every: Duration,
    /// No reply at all in this long: [`SLOW_REPLY`], and the turn ends.
    pub reply_wait: Duration,
    /// Frames sent ahead of real time.
    pub lead_frames: u32,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            idle: Duration::from_secs(120),
            max: Duration::from_secs(30 * 60),
            start_wait: Duration::from_secs(2),
            first_progress: Duration::from_millis(1500),
            progress_every: Duration::from_secs(6),
            reply_wait: Duration::from_secs(90),
            lead_frames: 3,
        }
    }
}

/// What a call talks to.
#[derive(Clone)]
pub struct Deps {
    pub stt: Arc<dyn Transcriber>,
    pub tts: Arc<dyn Speaker>,
    pub chief: Arc<dyn Chief>,
    pub limits: Limits,
}

/// Why a call ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ended {
    /// The carrier sent `stop` (the caller hung up).
    CarrierStop,
    /// The room closed.
    RoomClosed,
    /// The caller said goodbye.
    CallerBye,
    Idle,
    MaxLength,
}

/// Where a call is (logged at each change).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Joining,
    Greeting,
    Listening,
    Transcribing,
    Thinking,
    Speaking,
    Ending,
}

/// One turn's latency, from the end of the caller's speech.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TurnLatency {
    pub stt: Duration,
    pub chief_first_reply: Option<Duration>,
    pub tts_first_sentence: Option<Duration>,
    /// The first frame of any audio (a progress phrase included).
    pub first_audio: Option<Duration>,
    /// The first frame of the reply itself.
    pub first_reply_audio: Option<Duration>,
}

/// What a turn tells the call.
#[derive(Debug)]
enum TurnEvent {
    State(State),
    /// The caller said only goodbye.
    Bye,
    Latency(TurnLatency),
    Done,
}

/// Whether a settled line is only a goodbye ("bye", "goodbye", "hang up", with "okay",
/// "thanks" or "Chief" around it).
pub fn is_goodbye(line: &str) -> bool {
    let words: Vec<String> = line
        .split(|c: char| !c.is_alphanumeric() && c != '\'')
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
        .collect();
    let filler =
        ["ok", "okay", "thanks", "thank", "you", "chief", "then", "alright", "all", "right", "now", "please"];
    let core: Vec<&str> = words.iter().map(String::as_str).filter(|w| !filler.contains(w)).collect();
    matches!(core.as_slice(), ["bye"] | ["goodbye"] | ["good", "bye"] | ["bye", "bye"] | ["hang", "up"])
}

/// The call's voice: frames to the carrier, paced, with the stream id the carrier gave.
struct Voice {
    out: mpsc::Sender<String>,
    sid: std::sync::Mutex<Option<String>>,
    speaking: AtomicBool,
    marks: AtomicU32,
    lead: u32,
}

impl Voice {
    fn sid(&self) -> Option<String> {
        self.sid.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }

    fn speaking(&self) -> bool {
        self.speaking.load(Ordering::Relaxed)
    }

    async fn send(&self, frame: String) -> bool {
        self.out.send(frame).await.is_ok()
    }

    async fn clear(&self) {
        self.speaking.store(false, Ordering::Relaxed);
        self.send(media::clear(self.sid().as_deref())).await;
    }

    /// Plays `pcm` in real time, then a mark; the instant its first frame left.
    async fn play(&self, pcm: &[i16], pacer: &mut Pacer) -> Option<Instant> {
        let sid = self.sid();
        let mut first = None;
        self.speaking.store(true, Ordering::Relaxed);
        for frame in media::frames(pcm) {
            pacer.next().await;
            if !self.send(media::media(sid.as_deref(), &frame)).await {
                return first;
            }
            first.get_or_insert_with(Instant::now);
        }
        let mark = self.marks.fetch_add(1, Ordering::Relaxed) + 1;
        self.send(media::mark(sid.as_deref(), &format!("s{mark}"))).await;
        first
    }

    /// The carrier played everything: not speaking any more.
    async fn drain(&self, pacer: &Pacer) {
        tokio::time::sleep_until(pacer.drained_at()).await;
        self.speaking.store(false, Ordering::Relaxed);
    }
}

/// Says fixed words (the greeting, a goodbye).
async fn say(voice: Arc<Voice>, deps: Deps, words: &'static str) {
    match deps.tts.synthesize(words.to_owned()).await {
        Ok(pcm) => {
            let mut pacer = Pacer::new(voice.lead);
            voice.play(&pcm, &mut pacer).await;
            voice.drain(&pacer).await;
        }
        Err(error) => tracing::warn!("chief phone: could not say {words:?}: {error:#}"),
    }
}

/// Speaks `text` (Markdown) a sentence at a time, synthesizing the next while one plays.
/// Returns when the first sentence was synthesized and when its first frame left.
async fn speak(
    voice: &Voice,
    tts: &Arc<dyn Speaker>,
    text: &str,
    pacer: &mut Pacer,
) -> (Option<Instant>, Option<Instant>) {
    let sentences = tts::sentences(&tts::plain_words(text));
    let synth = |sentence: String| {
        let tts = Arc::clone(tts);
        tokio::spawn(async move { tts.synthesize(sentence).await })
    };
    let mut queue = sentences.into_iter();
    let mut next = queue.next().map(synth);
    let (mut synthesized, mut first_frame) = (None, None);
    while let Some(job) = next.take() {
        let pcm = job.await;
        next = queue.next().map(synth);
        match pcm {
            Ok(Ok(pcm)) => {
                synthesized.get_or_insert_with(Instant::now);
                let sent = voice.play(&pcm, pacer).await;
                if first_frame.is_none() {
                    first_frame = sent;
                }
            }
            Ok(Err(error)) => tracing::warn!("chief phone: a sentence was not synthesized: {error:#}"),
            Err(_) => {}
        }
    }
    (synthesized, first_frame)
}

/// One turn: the caller's segment to the Chief and back.
async fn turn(
    voice: Arc<Voice>,
    deps: Deps,
    segment: Vec<i16>,
    ended_at: Instant,
    events: mpsc::Sender<TurnEvent>,
) {
    let limits = deps.limits;
    let _ = events.send(TurnEvent::State(State::Transcribing)).await;
    let heard = deps.stt.transcribe(segment, media::SAMPLE_RATE).await;
    let mut latency = TurnLatency { stt: ended_at.elapsed(), ..TurnLatency::default() };
    let line = match heard {
        Ok(line) => line,
        Err(error) => {
            tracing::warn!("chief phone: transcription failed: {error:#}");
            String::new()
        }
    };
    if line.trim().is_empty() {
        let _ = events.send(TurnEvent::Done).await;
        return;
    }
    if is_goodbye(&line) {
        let _ = events.send(TurnEvent::Bye).await;
        return;
    }
    let _ = events.send(TurnEvent::State(State::Thinking)).await;
    let mut pacer = Pacer::new(voice.lead);
    let mut replies = match deps.chief.ask(line, "call").await {
        Ok(replies) => replies,
        Err(error) => {
            tracing::warn!("chief phone: the Chief is out of reach: {error:#}");
            speak(&voice, &deps.tts, NO_CHIEF, &mut pacer).await;
            voice.drain(&pacer).await;
            let _ = events.send(TurnEvent::Done).await;
            return;
        }
    };
    let asked = Instant::now();
    let mut next_progress = asked + limits.first_progress;
    let mut progress = PROGRESS.iter().cycle();
    let mut replied = false;
    loop {
        let wait_until = asked + limits.reply_wait;
        tokio::select! {
            reply = replies.recv() => {
                let Some(reply) = reply else { break };
                if !replied {
                    replied = true;
                    latency.chief_first_reply = Some(ended_at.elapsed());
                    let _ = events.send(TurnEvent::State(State::Speaking)).await;
                }
                let (synthesized, first_frame) = speak(&voice, &deps.tts, &reply, &mut pacer).await;
                if latency.first_reply_audio.is_none() && let Some(first) = first_frame {
                    latency.tts_first_sentence = synthesized.map(|at| at.saturating_duration_since(asked));
                    latency.first_reply_audio = Some(first - ended_at);
                    latency.first_audio.get_or_insert(first - ended_at);
                    log_latency(&latency);
                    let _ = events.send(TurnEvent::Latency(latency)).await;
                }
                next_progress = Instant::now().max(pacer.drained_at()) + limits.progress_every;
            }
            () = tokio::time::sleep_until(next_progress) => {
                let words = progress.next().copied().unwrap_or(PROGRESS[0]);
                let (_, first_frame) = speak(&voice, &deps.tts, words, &mut pacer).await;
                if let Some(first) = first_frame {
                    latency.first_audio.get_or_insert(first - ended_at);
                }
                next_progress = pacer.drained_at() + limits.progress_every;
            }
            () = tokio::time::sleep_until(wait_until), if !replied => {
                speak(&voice, &deps.tts, SLOW_REPLY, &mut pacer).await;
                break;
            }
        }
    }
    voice.drain(&pacer).await;
    let _ = events.send(TurnEvent::Done).await;
}

fn log_latency(latency: &TurnLatency) {
    let ms = |d: Option<Duration>| d.map_or(-1, |d| d.as_millis() as i64);
    tracing::info!(
        target: "chief_phone",
        stt_ms = latency.stt.as_millis() as u64,
        chief_ms = ms(latency.chief_first_reply),
        tts_ms = ms(latency.tts_first_sentence),
        first_audio_ms = ms(latency.first_audio),
        first_reply_audio_ms = ms(latency.first_reply_audio),
        "chief phone turn latency (from the end of the caller's speech)"
    );
}

/// The call's own task handles.
struct Turns {
    current: Option<JoinHandle<()>>,
}

impl Turns {
    fn busy(&self) -> bool {
        self.current.as_ref().is_some_and(|task| !task.is_finished())
    }

    fn stop(&mut self) {
        if let Some(task) = self.current.take() {
            task.abort();
        }
    }

    fn start(&mut self, task: JoinHandle<()>) {
        self.stop();
        self.current = Some(task);
    }
}

/// Runs one call to its end. `incoming`: the carrier's frames; `out`: ours.
pub async fn run(mut incoming: mpsc::Receiver<String>, out: mpsc::Sender<String>, deps: Deps) -> Ended {
    let limits = deps.limits;
    let voice = Arc::new(Voice {
        out,
        sid: std::sync::Mutex::new(None),
        speaking: AtomicBool::new(false),
        marks: AtomicU32::new(0),
        lead: limits.lead_frames,
    });
    let (turn_tx, mut turn_rx) = mpsc::channel(32);
    let mut turns = Turns { current: None };
    let mut vad = Vad::default();
    let mut barge = BargeIn::default();
    let mut barged = false;
    let mut carry: Vec<i16> = Vec::new();
    let start = Instant::now();
    let mut last_activity = start;
    let mut greeted = false;
    let mut state = State::Joining;
    let set = |state: &mut State, next: State| {
        if *state != next {
            tracing::debug!(target: "chief_phone", from = ?*state, to = ?next, "call state");
            *state = next;
        }
    };
    let greet = |turns: &mut Turns| {
        turns.start(tokio::spawn(say(Arc::clone(&voice), deps.clone(), GREETING)));
    };
    let reason = loop {
        let idle_at = last_activity + limits.idle;
        let max_at = start + limits.max;
        tokio::select! {
            frame = incoming.recv() => {
                let Some(text) = frame else { break Ended::RoomClosed };
                match media::parse(&text) {
                    InFrame::Start { stream_sid } => {
                        *voice.sid.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = stream_sid;
                        if !greeted {
                            greeted = true;
                            set(&mut state, State::Greeting);
                            greet(&mut turns);
                        }
                    }
                    InFrame::Media(bytes) => {
                        carry.extend(media::decode(&bytes));
                        while carry.len() >= FRAME_SAMPLES {
                            let frame: Vec<i16> = carry.drain(..FRAME_SAMPLES).collect();
                            let (speech, event) = vad.feed(&frame);
                            if barge.feed(speech, voice.speaking()) {
                                tracing::info!(target: "chief_phone", "barge-in: the caller spoke over the reply");
                                barged = true;
                                turns.stop();
                                voice.clear().await;
                                set(&mut state, State::Listening);
                            }
                            match event {
                                Some(VadEvent::Started) => last_activity = Instant::now(),
                                Some(VadEvent::Ended(segment)) => {
                                    last_activity = Instant::now();
                                    if voice.speaking() && !barged {
                                        // Short words over the reply ("mm", "yes"): not a new line.
                                        continue;
                                    }
                                    barged = false;
                                    barge.reset();
                                    let task = turn(Arc::clone(&voice), deps.clone(), segment, Instant::now(), turn_tx.clone());
                                    turns.start(tokio::spawn(task));
                                }
                                None => {}
                            }
                        }
                    }
                    InFrame::Stop => break Ended::CarrierStop,
                    InFrame::Connected | InFrame::Dtmf(_) | InFrame::Mark(_) | InFrame::Other => {}
                }
            }
            () = tokio::time::sleep_until(start + limits.start_wait), if !greeted => {
                // No `start` yet: greet without a stream id rather than keep the caller waiting.
                greeted = true;
                set(&mut state, State::Greeting);
                greet(&mut turns);
            }
            Some(event) = turn_rx.recv() => match event {
                TurnEvent::State(next) => set(&mut state, next),
                TurnEvent::Latency(latency) => tracing::debug!(target: "chief_phone", ?latency, "turn latency"),
                TurnEvent::Bye => break Ended::CallerBye,
                TurnEvent::Done => {
                    last_activity = Instant::now();
                    if !turns.busy() || !voice.speaking() {
                        set(&mut state, State::Listening);
                    }
                }
            },
            () = tokio::time::sleep_until(idle_at) => {
                if turns.busy() || vad.in_speech() || voice.speaking() {
                    last_activity = Instant::now();
                } else {
                    break Ended::Idle;
                }
            }
            () = tokio::time::sleep_until(max_at) => break Ended::MaxLength,
        }
    };
    set(&mut state, State::Ending);
    turns.stop();
    if matches!(reason, Ended::CallerBye | Ended::Idle | Ended::MaxLength) {
        voice.clear().await;
        // "Bye." then the hang-up; the caller hanging up first ends it at once.
        let goodbye = tokio::spawn(say(Arc::clone(&voice), deps.clone(), BYE));
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut goodbye = std::pin::pin!(goodbye);
        loop {
            tokio::select! {
                _ = &mut goodbye => break,
                frame = incoming.recv() => match frame.as_deref().map(media::parse) {
                    None | Some(InFrame::Stop) => return reason,
                    Some(_) => {}
                },
                () = tokio::time::sleep_until(deadline) => break,
            }
        }
        voice.send(media::hangup()).await;
    }
    tracing::info!(target: "chief_phone", ?reason, seconds = start.elapsed().as_secs(), "chief phone call ended");
    reason
}

#[cfg(test)]
#[path = "call_tests.rs"]
pub(crate) mod tests;
