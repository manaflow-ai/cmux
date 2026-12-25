use super::*;

fn line(method: &str, thread: &str, turn: &str) -> Value {
    json!({"method": method, "params": {"threadId": thread, "turn": {"id": turn}}})
}

fn ask(method: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": 7, "method": method, "params": {}})
}

/// The link's own request `id` and Codex's answer to it, which make `thread` the chat's.
fn open(work: &mut EndWork, id: u32, method: &str, thread: &str) {
    work.sending(&json!({"id": id, "method": method, "params": {}}));
    assert!(work.observe(&json!({"id": id, "result": {"thread": {"id": thread}}})).is_empty());
}

fn started(thread: &str, parent: Option<&str>) -> Value {
    json!({"method": "thread/started",
           "params": {"thread": {"id": thread, "parentThreadId": parent}}})
}

fn spawn(sender: &str, child: &str) -> Value {
    json!({"type": "collabAgentToolCall", "tool": "spawnAgent", "senderThreadId": sender,
           "receiverThreadIds": [child]})
}

/// The threads both requests name.
fn named(work: &mut EndWork) -> BTreeSet<String> {
    let mut lines = sent(&work.request(&ask(END_TURNS)).unwrap());
    lines.extend(sent(&work.request(&ask(END_TERMINALS)).unwrap()));
    lines.into_iter().map(|(_, thread, _)| thread).collect()
}

/// What goes to Codex, as (method, thread, our id).
fn sent(out: &[Out]) -> Vec<(String, String, String)> {
    out.iter()
        .filter_map(|o| match o {
            Out::Server(v) => Some(v),
            Out::Client(_) => None,
        })
        .map(|v| {
            let text = |p: &str| v.pointer(p).and_then(Value::as_str).unwrap_or("").to_owned();
            (text("/method"), text("/params/threadId"), text("/id"))
        })
        .collect()
}

fn answers(out: &[Out]) -> Vec<Value> {
    out.iter()
        .filter_map(|o| match o {
            Out::Client(v) => Some(v.clone()),
            Out::Server(_) => None,
        })
        .collect()
}

#[test]
fn a_turn_counts_as_ended_only_once_it_said_so() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "a");
    work.observe(&line("turn/started", "a", "t1"));
    let out = work.request(&ask(END_TURNS)).unwrap();
    let interrupts = sent(&out);
    assert_eq!(interrupts.len(), 1);
    assert_eq!((interrupts[0].0.as_str(), interrupts[0].1.as_str()), ("turn/interrupt", "a"));
    assert!(answers(&out).is_empty());
    // Codex took the interrupt: the turn has not ended by that.
    let taken = work.response(&json!({"id": interrupts[0].2, "result": {}})).unwrap();
    assert!(answers(&taken).is_empty(), "an accepted interrupt is not an ended turn");
    let ended = work.observe(&line("turn/completed", "a", "t1"));
    assert_eq!(answers(&ended), vec![json!({"jsonrpc": "2.0", "id": 7, "result": {"ended": 1}})]);
}

#[test]
fn a_turn_that_starts_while_they_end_is_interrupted_too() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "a");
    work.observe(&line("turn/started", "a", "t1"));
    let first = sent(&work.request(&ask(END_TURNS)).unwrap());
    work.observe(&started("sub", Some("a")));
    let second = sent(&work.observe(&line("turn/started", "sub", "t2")));
    assert_eq!(second.len(), 1);
    assert_eq!(second[0].1, "sub");
    for id in [&first[0].2, &second[0].2] {
        assert!(answers(&work.response(&json!({"id": id, "result": {}})).unwrap()).is_empty());
    }
    assert!(answers(&work.observe(&line("turn/completed", "a", "t1"))).is_empty());
    let done = answers(&work.observe(&line("turn/completed", "sub", "t2")));
    assert_eq!(done[0]["result"]["ended"], 2);
}

#[test]
fn a_refused_call_is_an_error_never_an_end() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "a");
    work.observe(&line("turn/started", "a", "t1"));
    for method in [END_TURNS, END_TERMINALS] {
        let ids = sent(&work.request(&ask(method)).unwrap());
        assert_eq!(ids.len(), 1, "{method}");
        let refused = json!({"id": ids[0].2, "error": {"code": -1, "message": "no such thread"}});
        let answer = answers(&work.response(&refused).unwrap());
        assert_eq!(answer[0]["error"]["message"], "no such thread", "{method}");
        assert!(answer[0].get("result").is_none(), "{method}");
    }
}

#[test]
fn every_open_thread_of_the_chat_is_cleaned_and_no_closed_one() {
    let mut work = EndWork::default();
    open(&mut work, 3, "thread/fork", "a");
    for child in ["sub", "gone"] {
        work.observe(&started(child, Some("a")));
        work.observe(&line("turn/started", child, "t2"));
    }
    work.observe(&json!({"method": "thread/closed", "params": {"threadId": "gone"}}));
    let cleans = sent(&work.request(&ask(END_TERMINALS)).unwrap());
    let threads: Vec<&str> = cleans.iter().map(|(_, t, _)| t.as_str()).collect();
    assert_eq!(threads, ["a", "sub"]);
    assert!(cleans.iter().all(|(m, _, _)| m == "thread/backgroundTerminals/clean"));
    assert!(answers(&work.response(&json!({"id": cleans[0].2, "result": {}})).unwrap()).is_empty());
    let done = answers(&work.response(&json!({"id": cleans[1].2, "result": {}})).unwrap());
    assert_eq!(done[0]["result"]["ended"], 2);
}

#[test]
fn with_nothing_running_it_answers_at_once() {
    let mut work = EndWork::default();
    let out = work.request(&ask(END_TURNS)).unwrap();
    assert_eq!(answers(&out)[0]["result"]["ended"], 0);
    assert!(work.request(&json!({"id": 1, "method": "session/prompt"})).is_none());
    assert!(work.response(&json!({"id": 4, "result": {}})).is_none());
}

#[test]
fn a_turn_that_ended_before_its_interrupt_is_no_failure() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "a");
    work.observe(&line("turn/started", "a", "t1"));
    let id = sent(&work.request(&ask(END_TURNS)).unwrap())[0].2.clone();
    assert!(answers(&work.observe(&line("turn/completed", "a", "t1"))).is_empty());
    let refused = json!({"id": id, "error": {"code": -32600, "message": "no active turn"}});
    let out = answers(&work.response(&refused).unwrap());
    assert_eq!(out, vec![json!({"jsonrpc": "2.0", "id": 7, "result": {"ended": 1}})]);
}

#[test]
fn a_turn_that_ran_when_the_chat_joined_again_is_ended_too() {
    let mut work = EndWork::default();
    let turns = json!([{"id": "t0", "status": "completed"}, {"id": "t1", "status": "inProgress"}]);
    work.sending(&json!({"id": 3, "method": "thread/resume"}));
    work.observe(&json!({"id": 3, "result": {"thread": {"id": "a", "turns": turns}}}));
    let out = sent(&work.request(&ask(END_TURNS)).unwrap());
    assert_eq!(out.len(), 1);
    assert_eq!((out[0].0.as_str(), out[0].1.as_str()), ("turn/interrupt", "a"));
}

/// Another chat's thread, in every line a shared server can send this link about it: none of the
/// two requests names it.
#[test]
fn a_thread_of_another_chat_is_never_named() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "mine");
    let theirs = json!({"id": "theirs", "turns": [{"id": "t9", "status": "inProgress",
                        "items": [spawn("theirs", "theirs-sub")]}]});
    work.sending(&json!({"id": 2, "method": "thread/read", "params": {"threadId": "theirs"}}));
    for foreign in [
        started("theirs", None),
        started("theirs-sub", Some("theirs")),
        json!({"id": 2, "result": {"thread": theirs}}),
        json!({"id": 3, "result": {"thread": theirs}}),
        json!({"method": "thread/status/changed",
               "params": {"threadId": "theirs", "status": {"type": "active"}}}),
        json!({"method": "thread/name/updated", "params": {"threadId": "theirs"}}),
        json!({"method": "thread/unarchived", "params": {"threadId": "theirs"}}),
        line("turn/started", "theirs", "t9"),
        json!({"method": "item/started",
               "params": {"threadId": "theirs", "item": spawn("theirs", "theirs-sub")}}),
        // One of ours that names a thread it did not spawn.
        json!({"method": "item/started",
               "params": {"threadId": "mine", "item": spawn("theirs", "theirs-sub")}}),
        json!({"id": 9, "method": "item/commandExecution/requestApproval",
               "params": {"threadId": "theirs"}}),
    ] {
        assert!(work.observe(&foreign).is_empty(), "{foreign}");
    }
    assert_eq!(named(&mut work), BTreeSet::from(["mine".to_owned()]));
    // Nor does one that starts a turn while this chat's end.
    assert!(work.observe(&line("turn/started", "theirs", "t10")).is_empty());
}

/// A subagent that ran before this link joined its chat again is known from the chat's own spawn;
/// its turn is asked for and interrupted.
#[test]
fn a_subagent_from_before_the_chat_joined_again_is_ended_too() {
    let mut work = EndWork::default();
    work.sending(&json!({"id": 1, "method": "thread/resume"}));
    let turns = json!([{"id": "t1", "status": "completed", "items": [spawn("a", "sub")]}]);
    work.observe(&json!({"id": 1, "result": {"thread": {"id": "a", "turns": turns}}}));
    let read = sent(&work.request(&ask(END_TURNS)).unwrap());
    assert_eq!((read[0].0.as_str(), read[0].1.as_str()), ("thread/read", "sub"));
    let sub = json!({"id": "sub", "turns": [{"id": "s1", "status": "inProgress"}]});
    let out = work.response(&json!({"id": read[0].2, "result": {"thread": sub}})).unwrap();
    assert!(answers(&out).is_empty(), "its turn has not ended");
    let interrupt = sent(&out);
    assert_eq!((interrupt[0].0.as_str(), interrupt[0].1.as_str()), ("turn/interrupt", "sub"));
    assert!(answers(&work.observe(&line("turn/completed", "sub", "s1"))).is_empty());
    let done = answers(&work.response(&json!({"id": interrupt[0].2, "result": {}})).unwrap());
    assert_eq!(done[0]["result"]["ended"], 1);
}

/// A subagent Codex has not loaded runs nothing, whatever its stored turn says; one it cannot
/// read may run something, and is not counted as ended.
#[test]
fn a_subagent_that_cannot_be_read_is_not_counted_as_ended() {
    for (answer, ended) in [
        (
            json!({"result": {"thread": {"id": "sub", "status": {"type": "notLoaded"},
                "turns": [{"id": "s1", "status": "inProgress"}]}}}),
            true,
        ),
        (json!({"error": {"code": -32600, "message": "cannot read it"}}), false),
    ] {
        let mut work = EndWork::default();
        open(&mut work, 1, "thread/start", "a");
        work.observe(&json!({"method": "item/completed",
                             "params": {"threadId": "a", "item": spawn("a", "sub")}}));
        let read = sent(&work.request(&ask(END_TURNS)).unwrap());
        let mut answer = answer;
        answer["id"] = json!(read[0].2);
        let out = work.response(&answer).unwrap();
        assert!(sent(&out).is_empty(), "nothing to interrupt");
        assert_eq!(answers(&out)[0].get("result").is_some(), ended, "{answer}");
    }
}

fn closed(thread: &str) -> Value {
    json!({"method": "thread/closed", "params": {"threadId": thread}})
}

/// A thread that closes without `turn/completed` leaves nothing to wait for, whether or not Codex
/// answered the interrupt; the chat's other turn is still waited for.
#[test]
fn a_thread_that_closes_is_not_waited_for() {
    for answered in [true, false] {
        let mut work = EndWork::default();
        open(&mut work, 1, "thread/start", "a");
        work.observe(&started("sub", Some("a")));
        work.observe(&line("turn/started", "a", "t1"));
        work.observe(&line("turn/started", "sub", "s1"));
        let ids = sent(&work.request(&ask(END_TURNS)).unwrap());
        let id = |thread: &str| ids.iter().find(|(_, t, _)| t == thread).unwrap().2.clone();
        if answered {
            assert!(
                answers(&work.response(&json!({"id": id("sub"), "result": {}})).unwrap())
                    .is_empty()
            );
        }
        assert!(answers(&work.observe(&closed("sub"))).is_empty(), "the chat's own turn runs");
        assert!(answers(&work.response(&json!({"id": id("a"), "result": {}})).unwrap()).is_empty());
        let done = answers(&work.observe(&line("turn/completed", "a", "t1")));
        assert_eq!(done, vec![json!({"jsonrpc": "2.0", "id": 7, "result": {"ended": 2}})]);
        let late = work.response(&json!({"id": id("sub"), "result": {}})).unwrap();
        assert!(answers(&late).is_empty(), "one answer to the hub");
    }
}

/// The same for the only thread, which answers at once.
#[test]
fn the_last_thread_that_closes_answers_the_request() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "a");
    work.observe(&line("turn/started", "a", "t1"));
    assert!(answers(&work.request(&ask(END_TURNS)).unwrap()).is_empty());
    let done = answers(&work.observe(&closed("a")));
    assert_eq!(done, vec![json!({"jsonrpc": "2.0", "id": 7, "result": {"ended": 1}})]);
}

/// A clean Codex does not answer because its thread closed; another thread's is still waited for.
#[test]
fn a_clean_of_a_closed_thread_is_not_waited_for() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "a");
    work.observe(&started("sub", Some("a")));
    let ids = sent(&work.request(&ask(END_TERMINALS)).unwrap());
    assert!(answers(&work.observe(&closed("sub"))).is_empty(), "the other clean is open");
    let own = ids.iter().find(|(_, t, _)| t == "a").unwrap().2.clone();
    let done = answers(&work.response(&json!({"id": own, "result": {}})).unwrap());
    assert_eq!(done[0]["result"]["ended"], 2);
}

/// A read Codex does not answer because its thread closed; a late answer starts no interrupt.
#[test]
fn a_read_of_a_closed_thread_is_not_waited_for() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "a");
    work.observe(&json!({"method": "item/completed",
                         "params": {"threadId": "a", "item": spawn("a", "sub")}}));
    let read = sent(&work.request(&ask(END_TURNS)).unwrap());
    assert_eq!(read[0].0, "thread/read");
    let done = answers(&work.observe(&closed("sub")));
    assert_eq!(done, vec![json!({"jsonrpc": "2.0", "id": 7, "result": {"ended": 0}})]);
    let sub = json!({"id": "sub", "turns": [{"id": "s1", "status": "inProgress"}]});
    let late = work.response(&json!({"id": read[0].2, "result": {"thread": sub}})).unwrap();
    assert!(late.is_empty(), "nothing is sent for a closed thread");
}

/// Another chat's thread that closes changes nothing here.
#[test]
fn another_chats_closed_thread_answers_nothing() {
    let mut work = EndWork::default();
    open(&mut work, 1, "thread/start", "a");
    work.observe(&line("turn/started", "a", "t1"));
    work.request(&ask(END_TURNS)).unwrap();
    assert!(work.observe(&closed("theirs")).is_empty());
}
