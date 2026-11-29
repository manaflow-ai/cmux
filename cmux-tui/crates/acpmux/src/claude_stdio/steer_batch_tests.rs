//! Other sessions' messages steered into one step go in as one line (`steer_batch.rs`). `Queue`
//! stands in for Claude Code's command queue, `cancel_async_message` included.

use super::steer_batch::BATCH_MAX_BYTES;
use super::*;

/// Claude Code's command queue during one long step.
#[derive(Default)]
struct Queue {
    waiting: Vec<Value>,
    /// Drops asked and not answered yet, so a test can answer them late or read a line first.
    drops: Vec<Value>,
}

impl Queue {
    /// Takes what acpmux wrote: user lines wait, drops are kept to answer.
    fn take(&mut self, lines: Vec<Value>) {
        for line in lines {
            match line["type"].as_str() {
                Some("user") => self.waiting.push(line),
                Some("control_request") if line["request"]["subtype"] == "cancel_async_message" => {
                    self.drops.push(line)
                }
                _ => {}
            }
        }
    }

    /// Answers every drop asked (dropping the line when it still waits), and takes what acpmux
    /// writes back, until nothing more comes; returns acpmux's answers to the hub.
    async fn settle(&mut self, t: &Translator) -> Vec<Message> {
        let mut out = Vec::new();
        while !self.drops.is_empty() {
            for drop in std::mem::take(&mut self.drops) {
                let uuid = &drop["request"]["message_uuid"];
                let before = self.waiting.len();
                self.waiting.retain(|l| &l["uuid"] != uuid);
                let cancelled = self.waiting.len() < before;
                let answer = json!({"type": "control_response", "response": {"subtype": "success", "request_id": drop["request_id"], "response": {"cancelled": cancelled}}});
                out.extend(t.inbound(&answer).await);
                self.take(t.take_stdin_replies().await);
            }
        }
        out
    }
}

fn steer(id: i64, text: &str, meta: Value) -> Message {
    let p =
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": text}], "_meta": meta});
    Message::request(id, method::SESSION_PROMPT, p)
}

/// Another session's message, as the hub marks it (`hub/steer_end.rs`).
fn from(id: i64, sender: &str, text: &str) -> Message {
    let meta = json!({"steer": true, "promptId": format!("p{id}"), "batch": {"from": sender}});
    steer(id, text, meta)
}

fn echo(line: &Value) -> Value {
    json!({"type": "user", "isReplay": true, "uuid": line["uuid"], "message": line["message"]})
}

fn text_of(line: &Value) -> String {
    let content = line["message"]["content"].as_array().cloned().unwrap_or_default();
    content.iter().filter_map(|b| b["text"].as_str()).collect()
}

fn answer(msgs: &[Message], want: i64) -> Option<Result<Value, String>> {
    msgs.iter().find_map(|m| match m {
        Message::Response { id, result, error } if *id == want => Some(match error {
            Some(e) => Err(e.message.clone()),
            None => Ok(result.clone().unwrap_or(Value::Null)),
        }),
        _ => None,
    })
}

/// A turn running its long step, its prompt read.
async fn stepping() -> (Arc<Translator>, Queue) {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let Outbound::Lines(first) = t.outbound(&steer(1, "long-step", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    (t, Queue::default())
}

async fn write(t: &Translator, q: &mut Queue, msg: &Message) {
    let Outbound::Lines(lines) = t.outbound(msg).await else { panic!("answered at once") };
    q.take(lines);
}

const SENDERS: [&str; 3] = ["lane-a", "lane-b", "lane-c"];

/// Ten messages from three sessions while the step runs: one line waits, and it holds every
/// message whole, under its sender, oldest first, after a line that says what it holds. Its echo
/// answers each message's own request.
#[tokio::test]
async fn ten_messages_during_a_step_wait_as_one_line_with_every_word_in_order() {
    let (t, mut q) = stepping().await;
    let mut answers = Vec::new();
    for i in 1..=10 {
        let sender = SENDERS[(i - 1) % 3];
        write(&t, &mut q, &from(i as i64 + 1, sender, &format!("message {i}\nsecond line"))).await;
        // Some drops are answered at once, some late: either way they end as one line.
        if i % 4 == 0 {
            answers.extend(q.settle(&t).await);
        }
    }
    answers.extend(q.settle(&t).await);
    assert_eq!(q.waiting.len(), 1, "one waiting line, not one per message: {:#?}", q.waiting);
    assert!(answers.is_empty(), "a message was answered before Claude Code read it: {answers:?}");
    let text = text_of(&q.waiting[0]);
    assert!(text.starts_with("10 messages from 3 sessions arrived during this step."), "{text}");
    let mut at = 0;
    for i in 1..=10 {
        let sender = SENDERS[(i - 1) % 3];
        for want in
            [format!("[message {i} of 10] from {sender}\n"), format!("message {i}\nsecond line")]
        {
            let found = text[at..]
                .find(&want)
                .unwrap_or_else(|| panic!("{want:?} missing or out of order in {text}"));
            at += found + want.len();
        }
    }
    let read = t.inbound(&echo(&q.waiting[0])).await;
    for id in 2..=11 {
        assert_eq!(answer(&read, id).unwrap().unwrap()["stopReason"], "steered", "{id}: {read:?}");
    }
}

/// The person's steer and one read now (`steerNow`) never wait for a drop: each is written at
/// once, its own line.
#[tokio::test]
async fn the_persons_steer_and_one_read_now_are_written_at_once() {
    let (t, mut q) = stepping().await;
    write(&t, &mut q, &from(2, "lane-a", "first")).await;
    write(&t, &mut q, &from(3, "lane-b", "second")).await;
    assert_eq!(q.drops.len(), 1, "the second joins the first");
    let person = steer(4, "use Rust", json!({"steer": true, "promptId": "p4"}));
    let Outbound::Lines(lines) = t.outbound(&person).await else { panic!() };
    assert_eq!(text_of(&lines[0]), "use Rust", "the person's steer waited: {lines:?}");
    q.take(lines);
    let mut urgent = from(5, "lane-c", "stop now");
    if let Message::Request { params: Some(p), .. } = &mut urgent {
        p["_meta"]["steerNow"] = json!(true);
    }
    let Outbound::Lines(lines) = t.outbound(&urgent).await else { panic!() };
    // A read now stops the step, so its line ends with the note that no one stopped the agent
    // (`STEP_STOPPED_NOTE`); its words go in as sent, unbatched.
    let urgent_text = format!("stop now{}", super::steer_batch::STEP_STOPPED_NOTE);
    assert_eq!(text_of(&lines[0]), urgent_text, "the steer read now waited: {lines:?}");
    q.take(lines);
    q.settle(&t).await;
    let texts: Vec<String> = q.waiting.iter().map(text_of).collect();
    assert_eq!(texts.len(), 3, "{texts:?}");
    assert!(texts[0] == "use Rust" && texts[1] == urgent_text, "{texts:?}");
    assert!(texts[2].starts_with("2 messages from 2 sessions"), "{texts:?}");
}

/// Claude Code read the line before the drop reached it: that line stands, answered at its echo,
/// and the message that came goes in as the next line.
#[tokio::test]
async fn a_line_read_first_stands_and_the_new_message_goes_next() {
    let (t, mut q) = stepping().await;
    write(&t, &mut q, &from(2, "lane-a", "first")).await;
    write(&t, &mut q, &from(3, "lane-b", "second")).await;
    let read = t.inbound(&echo(&q.waiting.remove(0))).await;
    assert_eq!(answer(&read, 2).unwrap().unwrap()["stopReason"], "steered");
    let answers = q.settle(&t).await;
    assert!(answers.is_empty(), "{answers:?}");
    assert_eq!(q.waiting.len(), 1);
    assert_eq!(text_of(&q.waiting[0]), "second");
    let read = t.inbound(&echo(&q.waiting[0])).await;
    assert_eq!(answer(&read, 3).unwrap().unwrap()["stopReason"], "steered");
    assert!(answer(&read, 2).is_none(), "the first answered twice");
}

/// The X on one message of a line of several that waits: Claude Code drops the line, the message
/// is taken back (`withdrawn: true`, its steer answered withdrawn), and the line's other messages
/// go in again as one line, each answered at its echo (Leo, 2026-11-06: "I can't ... cancel and
/// edit these messages. Why? Is it because the ... codex thing sent them?").
#[tokio::test]
async fn a_withdraw_of_one_batched_message_takes_it_back_and_keeps_the_others() {
    let (t, mut q) = stepping().await;
    for (id, sender) in [(2, "lane-a"), (3, "codex-lane"), (4, "lane-c")] {
        write(&t, &mut q, &from(id, sender, &format!("text {id}"))).await;
        q.settle(&t).await;
    }
    assert_eq!(q.waiting.len(), 1, "{:#?}", q.waiting);
    let withdraw = Message::request(
        8,
        method::MUX_STEER_WITHDRAW,
        json!({"sessionId": "acp-1", "promptId": "p3"}),
    );
    let Outbound::Lines(lines) = t.outbound(&withdraw).await else {
        panic!("a batched message was refused at once")
    };
    q.take(lines);
    let answers = q.settle(&t).await;
    assert_eq!(answer(&answers, 8).unwrap().unwrap()["withdrawn"], true, "{answers:?}");
    assert!(answer(&answers, 3).unwrap().unwrap_err().starts_with(STEER_WITHDRAWN), "{answers:?}");
    assert!(answer(&answers, 2).is_none() && answer(&answers, 4).is_none(), "{answers:?}");
    assert_eq!(q.waiting.len(), 1, "{:#?}", q.waiting);
    let text = text_of(&q.waiting[0]);
    assert!(text.starts_with("2 messages from 2 sessions"), "{text}");
    assert!(
        text.contains("text 2") && text.contains("text 4") && !text.contains("text 3"),
        "{text}"
    );
    let read = t.inbound(&echo(&q.waiting[0])).await;
    for id in [2, 4] {
        assert_eq!(answer(&read, id).unwrap().unwrap()["stopReason"], "steered", "{id}");
    }
    assert!(answer(&read, 3).is_none(), "the withdrawn message answered twice");
}

fn withdraw(n: i64, prompt_id: &str) -> Message {
    let p = json!({"sessionId": "acp-1", "promptId": prompt_id});
    Message::request(n, method::MUX_STEER_WITHDRAW, p)
}

/// Review of #37203: a line written again goes in after every line waiting then, so only the
/// newest waiting line gives one of its messages back. One in an older line stays, and the
/// lines keep the order their messages came in.
#[tokio::test]
async fn a_withdraw_keeps_the_order_of_lines_past_the_cap() {
    let (t, mut q) = stepping().await;
    let big = |i: usize| format!("{i}:{}", "x".repeat(BATCH_MAX_BYTES * 2 / 5));
    for (i, sender) in SENDERS.iter().enumerate() {
        write(&t, &mut q, &from(i as i64 + 2, sender, &big(i))).await;
        q.settle(&t).await;
    }
    write(&t, &mut q, &from(5, "lane-d", "text 5")).await;
    q.settle(&t).await;
    assert_eq!(q.waiting.len(), 2, "{:#?}", q.waiting.iter().map(text_of).collect::<Vec<_>>());
    let Outbound::Reply(reply) = t.outbound(&withdraw(8, "p2")).await else {
        panic!("a message of the older line was dropped to be written after the newer one")
    };
    assert_eq!(answer(&[reply], 8).unwrap().unwrap()["withdrawn"], false);
    let Outbound::Lines(lines) = t.outbound(&withdraw(9, "p5")).await else {
        panic!("the newest line's message was refused")
    };
    q.take(lines);
    let answers = q.settle(&t).await;
    assert_eq!(answer(&answers, 9).unwrap().unwrap()["withdrawn"], true, "{answers:?}");
    assert!(answer(&answers, 5).unwrap().unwrap_err().starts_with(STEER_WITHDRAWN));
    let texts: Vec<String> = q.waiting.iter().map(text_of).collect();
    assert_eq!(texts.len(), 2);
    assert!(texts[0].contains(&big(0)) && texts[0].contains(&big(1)), "first line moved");
    assert!(texts[1].contains(&big(2)) && !texts[1].contains("text 5"), "{}", texts[1].len());
    for (line, ids) in [(&q.waiting[0], [2, 3]), (&q.waiting[1], [4, 4])] {
        let read = t.inbound(&echo(line)).await;
        for id in ids {
            assert_eq!(answer(&read, id).unwrap().unwrap()["stopReason"], "steered", "{id}");
        }
    }
}

/// Review of #37203: a message that comes while a withdraw's drop is on its way waits for it,
/// with no second drop of the same line, then goes in after the line's other messages; the
/// withdraw still takes its message back.
#[tokio::test]
async fn a_message_during_a_withdraw_waits_for_it_and_goes_in_last() {
    let (t, mut q) = stepping().await;
    for (id, sender) in [(2, "lane-a"), (3, "codex-lane"), (4, "lane-c")] {
        write(&t, &mut q, &from(id, sender, &format!("text {id}"))).await;
        q.settle(&t).await;
    }
    let Outbound::Lines(lines) = t.outbound(&withdraw(8, "p3")).await else {
        panic!("a batched message was refused at once")
    };
    q.take(lines);
    write(&t, &mut q, &from(5, "lane-d", "text 5")).await;
    assert_eq!(q.drops.len(), 1, "a second drop of the line: {:#?}", q.drops);
    let Outbound::Reply(reply) = t.outbound(&withdraw(9, "p5")).await else {
        panic!("a held message was asked to be dropped")
    };
    assert_eq!(answer(&[reply], 9).unwrap().unwrap()["withdrawn"], false);
    let answers = q.settle(&t).await;
    assert_eq!(answer(&answers, 8).unwrap().unwrap()["withdrawn"], true, "{answers:?}");
    assert!(answer(&answers, 3).unwrap().unwrap_err().starts_with(STEER_WITHDRAWN));
    assert_eq!(q.waiting.len(), 1, "{:#?}", q.waiting);
    let text = text_of(&q.waiting[0]);
    let at = |s: &str| text.find(s).unwrap_or_else(|| panic!("{s} missing: {text}"));
    assert!(at("text 2") < at("text 4") && at("text 4") < at("text 5"), "{text}");
    assert!(!text.contains("text 3"), "{text}");
    let read = t.inbound(&echo(&q.waiting[0])).await;
    for id in [2, 4, 5] {
        assert_eq!(answer(&read, id).unwrap().unwrap()["stopReason"], "steered", "{id}");
    }
}

/// The X on a message of a line being written again, or on one held for it: nothing is taken
/// back (`withdrawn: false`) until that drop is answered, as for a message Claude Code read
/// first, and every message still goes in the one line.
#[tokio::test]
async fn a_withdraw_of_a_message_being_rebatched_takes_nothing_back() {
    let (t, mut q) = stepping().await;
    for (id, sender) in [(2, "lane-a"), (3, "lane-b")] {
        write(&t, &mut q, &from(id, sender, &format!("text {id}"))).await;
    }
    q.settle(&t).await;
    write(&t, &mut q, &from(4, "lane-c", "text 4")).await;
    for (n, prompt_id) in [(8, "p3"), (9, "p4")] {
        let withdraw = Message::request(
            n,
            method::MUX_STEER_WITHDRAW,
            json!({"sessionId": "acp-1", "promptId": prompt_id}),
        );
        let Outbound::Reply(reply) = t.outbound(&withdraw).await else {
            panic!("{prompt_id}: asked Claude Code to drop a batched message")
        };
        assert_eq!(answer(&[reply], n).unwrap().unwrap()["withdrawn"], false, "{prompt_id}");
    }
    assert!(q.settle(&t).await.is_empty());
    assert_eq!(q.waiting.len(), 1);
    let read = t.inbound(&echo(&q.waiting[0])).await;
    for id in 2..=4 {
        assert_eq!(answer(&read, id).unwrap().unwrap()["stopReason"], "steered", "{id}");
    }
}

/// The turn's result came while a line's drop was on its way (review 2 of #26707): the turn
/// ends with Claude Code's, naming both messages for the next turn (`carry.rs`); the drop goes
/// through, and the line written in its place, which Claude Code runs as a turn of its own, is
/// echoed and its result ends that next turn.
#[tokio::test]
async fn a_result_before_the_drop_answer_still_ends_the_turn() {
    let (t, mut q) = stepping().await;
    write(&t, &mut q, &from(2, "lane-a", "first")).await;
    write(&t, &mut q, &from(3, "lane-b", "second")).await;
    let result = json!({"type": "result", "subtype": "success", "result": "done", "num_turns": 1, "duration_api_ms": 1, "usage": {"input_tokens": 1, "output_tokens": 1}});
    let early = t.inbound(&result).await;
    let ended = answer(&early, 1).expect("the turn ended with Claude Code's").unwrap();
    assert_eq!(ended["stopReason"], "end_turn", "{ended}");
    assert_eq!(ended["_meta"]["claude"]["carried"]["promptIds"], json!(["p2", "p3"]), "{ended}");
    let next = json!({"sessionId": "acp-1", "prompt": [], "_meta": {"carried": true}});
    let Outbound::Lines(written) =
        t.outbound(&Message::request(4, method::SESSION_PROMPT, next)).await
    else {
        panic!("the next turn's prompt was answered before its result")
    };
    assert!(written.is_empty(), "{written:?}");
    assert!(q.settle(&t).await.is_empty());
    assert_eq!(q.waiting.len(), 1, "{:?}", q.waiting);
    assert!(text_of(&q.waiting[0]).starts_with("2 messages from 2 sessions"));
    let read = t.inbound(&echo(&q.waiting[0])).await;
    let seq = &ended["_meta"]["claude"]["carried"]["seq"];
    for id in [2, 3] {
        let steered = answer(&read, id).unwrap().unwrap();
        assert_eq!(steered["stopReason"], "steered");
        assert_eq!(&steered["_meta"]["claude"]["carried"], seq, "{steered}");
    }
    let ended = t.inbound(&result).await;
    assert_eq!(answer(&ended, 4).unwrap().unwrap()["stopReason"], "end_turn", "{ended:?}");
}

/// A Claude Code that cannot drop a line: the line stands, the held message goes next, and the
/// messages after it are written at once with no drop asked again.
#[tokio::test]
async fn a_refused_drop_leaves_each_line_as_it_was() {
    let (t, mut q) = stepping().await;
    write(&t, &mut q, &from(2, "lane-a", "first")).await;
    write(&t, &mut q, &from(3, "lane-b", "second")).await;
    let drop = q.drops.remove(0);
    let refused = json!({"type": "control_response", "response": {"subtype": "error", "request_id": drop["request_id"], "error": "Unsupported control request subtype: cancel_async_message"}});
    assert!(t.inbound(&refused).await.is_empty());
    q.take(t.take_stdin_replies().await);
    write(&t, &mut q, &from(4, "lane-c", "third")).await;
    assert!(q.drops.is_empty(), "asked to drop again");
    let texts: Vec<String> = q.waiting.iter().map(text_of).collect();
    assert_eq!(texts, ["first", "second", "third"]);
}

/// Review of #37203: Claude Code that refuses the drop a withdraw asked for (`cancel_async_message`
/// unsupported) is not asked to drop a line again: the withdraw takes nothing back, and the next
/// message goes in as its own line, as after a refused rebatch.
#[tokio::test]
async fn a_refused_withdraw_drop_is_not_asked_again() {
    let (t, mut q) = stepping().await;
    for (id, sender) in [(2, "lane-a"), (3, "codex-lane")] {
        write(&t, &mut q, &from(id, sender, &format!("text {id}"))).await;
        q.settle(&t).await;
    }
    let Outbound::Lines(lines) = t.outbound(&withdraw(8, "p3")).await else {
        panic!("a batched message was refused at once")
    };
    q.take(lines);
    let drop = q.drops.remove(0);
    let refused = json!({"type": "control_response", "response": {"subtype": "error", "request_id": drop["request_id"], "error": "Unsupported control request subtype: cancel_async_message"}});
    let answers = t.inbound(&refused).await;
    assert_eq!(answer(&answers, 8).unwrap().unwrap()["withdrawn"], false, "{answers:?}");
    q.take(t.take_stdin_replies().await);
    write(&t, &mut q, &from(4, "lane-c", "text 4")).await;
    assert!(q.drops.is_empty(), "asked to drop again: {:#?}", q.drops);
    assert_eq!(q.waiting.len(), 2, "{:#?}", q.waiting.iter().map(text_of).collect::<Vec<_>>());
    assert_eq!(text_of(&q.waiting[1]), "text 4");
}

/// The answer was lost while messages were held for a drop: each held message is answered too,
/// so no send waits forever.
#[tokio::test]
async fn a_lost_answer_answers_the_held_messages_too() {
    let (t, mut q) = stepping().await;
    write(&t, &mut q, &from(2, "lane-a", "first")).await;
    write(&t, &mut q, &from(3, "lane-b", "second")).await;
    let failed = t.fail_pending("the agent's answer was too large").await;
    assert!(answer(&failed, 2).unwrap().is_err(), "{failed:?}");
    assert!(answer(&failed, 3).unwrap().is_err(), "{failed:?}");
    let answers = q.settle(&t).await;
    assert!(answers.is_empty(), "answered twice: {answers:?}");
}

/// One line is written again at a time (review 1 of #26707): with a drop on its way, a person's
/// steer goes in at once, and the next session's message waits with the held one instead of
/// asking a second drop, so the messages reach Claude Code in the order they came.
#[tokio::test]
async fn one_line_is_written_again_at_a_time() {
    let (t, mut q) = stepping().await;
    write(&t, &mut q, &from(2, "lane-a", "first")).await;
    write(&t, &mut q, &from(3, "lane-b", "second")).await;
    write(&t, &mut q, &steer(4, "use Rust", json!({"steer": true, "promptId": "p4"}))).await;
    write(&t, &mut q, &from(5, "lane-c", "third")).await;
    write(&t, &mut q, &from(6, "lane-a", "fourth")).await;
    assert_eq!(q.drops.len(), 1, "a second drop was asked: {:?}", q.drops);
    q.settle(&t).await;
    let texts: Vec<String> = q.waiting.iter().map(text_of).collect();
    assert_eq!(texts.len(), 2, "{texts:?}");
    assert_eq!(texts[0], "use Rust");
    let at = |s: &str| texts[1].find(s).unwrap_or_else(|| panic!("{s:?} missing: {}", texts[1]));
    assert!(texts[1].starts_with("4 messages from 3 sessions"), "{}", texts[1]);
    assert!(at("first") < at("second") && at("second") < at("third") && at("third") < at("fourth"));
}

/// The turn ended between `outbound`'s look and the steer's locks (review 1 of #26707): the steer
/// answers `STEER_NO_TURN`, so the hub queues it, never left waiting for an echo.
#[tokio::test]
async fn a_steer_after_the_turn_ended_answers_no_turn() {
    let (t, _) = stepping().await;
    t.in_turn.store(false, Ordering::SeqCst);
    let meta = json!({"steer": true, "promptId": "p2", "batch": {"from": "lane-a"}});
    let p = json!({"sessionId": "acp-1", "_meta": meta});
    let content = vec![json!({"type": "text", "text": "late"})];
    let Outbound::Reply(reply) = t.write_steer(&json!(2), &p, content).await else {
        panic!("a steer was written after its turn ended")
    };
    assert!(answer(&[reply], 2).unwrap().unwrap_err().starts_with(STEER_NO_TURN));
    assert!(t.steers.lock().await.is_empty());
}

/// Messages that each fit but together pass the cap (review 3 of #26707): they go in more than
/// one line, whole messages each, in order, every line under the cap, so no line nears the agent
/// host's frame limit; nothing is cut.
#[tokio::test]
async fn messages_past_the_cap_split_into_lines_of_whole_messages() {
    let (t, mut q) = stepping().await;
    let big = |i: usize| format!("{i}:{}", "x".repeat(BATCH_MAX_BYTES / 3));
    for i in 0..7 {
        write(&t, &mut q, &from(i as i64 + 2, SENDERS[i % 3], &big(i))).await;
        q.settle(&t).await;
    }
    assert!(q.waiting.len() > 1, "one line past the cap");
    let mut next = 0;
    for line in &q.waiting {
        let size = serde_json::to_string(&line["message"]["content"]).unwrap().len();
        assert!(size <= BATCH_MAX_BYTES + 4096, "a line of {size} bytes");
        let text = text_of(line);
        while next < 7 && text.contains(&big(next)) {
            next += 1;
        }
    }
    assert_eq!(next, 7, "a message is missing, cut or out of order");
    let mut answered = 0;
    for line in q.waiting.clone() {
        let read = t.inbound(&echo(&line)).await;
        answered += (2..=8).filter(|id| answer(&read, *id).is_some()).count();
    }
    assert_eq!(answered, 7);
}

/// Leo, 2026-11-05 ("WTF IS THIS", at "Not sent: steer: the turn ended before Claude Code read the
/// message"): a steer that loses the race with its turn's end is never dropped. The turn ends with
/// no echo of the steer, so Claude Code never read it, and the steer answers `STEER_NO_TURN`: the
/// hub runs it as the next prompt (`hub/steer_end.rs`), with nothing for the person to retry.
#[tokio::test]
async fn a_steer_the_turn_ended_before_reading_answers_no_turn() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    // The turn's prompt goes in; the turn ends before Claude Code echoes anything of it.
    let Outbound::Lines(_) = t.outbound(&steer(1, "long-step", json!({}))).await else { panic!() };
    let mut q = Queue::default();
    write(
        &t,
        &mut q,
        &steer(2, "we have them if you append Z", json!({"steer": true, "promptId": "p2"})),
    )
    .await;
    assert_eq!(q.waiting.len(), 1, "the person's steer is written at once: {:?}", q.waiting);
    let done = json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 1, "result": "ok"});
    let ended = t.inbound(&done).await;
    let refused = answer(&ended, 2).expect("the steer is answered at the turn's end").unwrap_err();
    assert!(refused.starts_with(STEER_NO_TURN), "it runs next, not \"Not sent\": {refused}");
    assert!(t.steers.lock().await.is_empty());
}

/// Leo's coordinator (2026-11-21): about 56 helpers running in the background, their messages and
/// Claude Code's notices flooding in, and the person's message unread: "They have tons of helpers
/// and they're not really responding to my messages". The person's Send now stops the step even
/// with every helper running, goes in as its own line, never into the helpers' batch, and is the
/// line Claude Code reads first after the stop; no helper is stopped.
#[tokio::test]
async fn a_persons_send_now_stops_the_step_through_a_flood_of_helpers() {
    let (t, mut q) = stepping().await;
    let mut calls: Vec<Value> = (0..56)
        .map(|i| json!({"type": "tool_use", "id": format!("toolu_helper{i}"), "name": "Agent",
            "input": {"description": format!("helper {i}"), "prompt": "work", "run_in_background": true}}))
        .collect();
    calls.push(json!({"type": "tool_use", "id": "toolu_step", "name": "Bash", "input": {"command": "sleep 600"}}));
    t.inbound(&json!({"type": "assistant", "message": {"content": calls}})).await;
    for i in 0..40 {
        write(&t, &mut q, &from(i + 2, SENDERS[i as usize % 3], &format!("helper report {i}")))
            .await;
        if i % 5 == 0 {
            q.settle(&t).await;
        }
    }
    q.settle(&t).await;
    assert_eq!(q.waiting.len(), 1, "the helpers' messages wait as one line: {:#?}", q.waiting);

    let person = steer(
        100,
        "Stop and answer me",
        json!({"steer": true, "steerNow": true, "promptId": "p100"}),
    );
    let Outbound::Lines(lines) = t.outbound(&person).await else { panic!("answered at once") };
    let interrupts = lines
        .iter()
        .filter(|l| l["type"] == "control_request" && l["request"]["subtype"] == "interrupt");
    assert_eq!(
        interrupts.count(),
        1,
        "Send now stopped nothing beside 56 background helpers: {lines:#?}"
    );
    let own: Vec<&Value> = lines.iter().filter(|l| l["type"] == "user").collect();
    assert_eq!(own.len(), 1, "{lines:#?}");
    // The person's words, as sent, then the note that the stop was the delivery
    // (`STEP_STOPPED_NOTE`): nothing of the helpers' batch.
    let blocks: Vec<&str> = own[0]["message"]["content"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|b| b["text"].as_str())
        .collect();
    assert_eq!(
        blocks,
        ["Stop and answer me", super::steer_batch::STEP_STOPPED_NOTE],
        "the person's words went into a batch"
    );
    q.take(lines.clone());
    q.settle(&t).await;
    assert!(
        !text_of(&q.waiting[0]).contains("Stop and answer me"),
        "the person's message joined the helpers' batch"
    );

    // Claude Code ends the stopped step, then reads the person's line: the steer is answered.
    let mut msgs = t
        .inbound(&json!({"type": "result", "subtype": "error_during_execution", "is_error": true, "result": null, "num_turns": 1}))
        .await;
    msgs.extend(t.inbound(&echo(own[0])).await);
    assert_eq!(
        answer(&msgs, 100).expect("the person's steer was never answered").unwrap()["stopReason"],
        "steered"
    );
    assert_eq!(t.subagents.lock().await.len(), 56, "a helper stopped with the step");
}

/// The person's steer, as the hub marks it (`hub/steer_end.rs`): `author` empty for the owner.
fn person(id: i64, author: &str, text: &str) -> Message {
    let meta = json!({"steer": true, "promptId": format!("p{id}"), "batch": {"person": author}});
    steer(id, text, meta)
}

/// One message the person sent in pieces while the step runs goes in as one line, the pieces a
/// blank line apart with no headers, and its echo answers every piece (Leo, 2026-11-25: "wait that
/// message got split up and queued").
#[tokio::test]
async fn the_persons_steers_during_a_step_wait_as_one_line() {
    let (t, mut q) = stepping().await;
    for (id, text) in [(2, "first part"), (3, "second part"), (4, "third part")] {
        write(&t, &mut q, &person(id, "", text)).await;
        assert!(q.settle(&t).await.is_empty());
    }
    assert_eq!(q.waiting.len(), 1, "one line, not one per piece: {:#?}", q.waiting);
    assert_eq!(text_of(&q.waiting[0]), "first part\n\nsecond part\n\nthird part");
    let read = t.inbound(&echo(&q.waiting[0])).await;
    for id in 2..=4 {
        assert_eq!(answer(&read, id).unwrap().unwrap()["stopReason"], "steered", "{id}: {read:?}");
    }
}

/// The person's steers and other sessions' messages never share a line, and two people of a
/// shared chat never share one: each joins only the newest line of its own kind.
#[tokio::test]
async fn the_persons_steers_join_neither_agents_nor_another_person() {
    let (t, mut q) = stepping().await;
    write(&t, &mut q, &from(2, "lane-a", "from a lane")).await;
    write(&t, &mut q, &person(3, "", "mine")).await;
    write(&t, &mut q, &person(4, "", "mine too")).await;
    q.settle(&t).await;
    write(&t, &mut q, &person(5, "guest-1", "a guest's")).await;
    write(&t, &mut q, &from(6, "lane-b", "another lane")).await;
    q.settle(&t).await;
    let texts: Vec<String> = q.waiting.iter().map(text_of).collect();
    assert_eq!(texts, ["from a lane", "mine\n\nmine too", "a guest's", "another lane"]);
}

/// A shared chat's label (`author::agent_label`) opens a line of one person's steers once.
#[test]
fn a_line_of_one_persons_steers_says_who_sent_it_once() {
    let label =
        json!({"type": "text", "text": "[Message from Ana, a participant in this shared chat]"});
    let part = |id: &str, text: &str| super::steer_batch::Part {
        id: id.into(),
        prompt_id: Some(id.into()),
        from: String::new(),
        person: Some("ana".into()),
        content: vec![label.clone(), json!({"type": "text", "text": text})],
        bytes: 10,
    };
    let content = super::steer_batch::batch_content(&[part("1", "one"), part("2", "two")]);
    let text: String = content.iter().filter_map(|b| b["text"].as_str()).collect();
    assert_eq!(text, "[Message from Ana, a participant in this shared chat]one\n\ntwo");
}

/// Lines written again never mix kinds: a person's steer held behind a line of agents' messages
/// starts its own line.
#[test]
fn lines_written_again_keep_each_kind_apart() {
    let part = |id: &str, person: Option<&str>| super::steer_batch::Part {
        id: id.into(),
        prompt_id: None,
        from: if person.is_some() { String::new() } else { "lane".into() },
        person: person.map(str::to_owned),
        content: vec![json!({"type": "text", "text": id})],
        bytes: 1,
    };
    let lines = super::steer_batch::lines_of(vec![
        part("a1", None),
        part("a2", None),
        part("p1", Some("")),
        part("p2", Some("")),
        part("a3", None),
    ]);
    let ids: Vec<Vec<&str>> =
        lines.iter().map(|l| l.iter().map(|p| p.id.as_str()).collect()).collect();
    assert_eq!(ids, [vec!["a1", "a2"], vec!["p1", "p2"], vec!["a3"]]);
}
