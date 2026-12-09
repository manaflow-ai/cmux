//! The turn's answer on its group row (RFD 0226 section 6, step 1): the page's `answerAt` rule,
//! worked out as the turn's lines come.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    reason = "deterministic inputs and assertions"
)]
use super::super::*;
use super::{render_name, visible};

fn update(seq: u64, payload: &str) -> String {
    format!(
        r#"{{"seq":{seq},"at":1000,"dir":"in","kind":"session/update","msg":{{"method":"session/update","params":{{"update":{payload}}}}}}}"#
    )
}
fn mux(seq: u64, kind: &str, msg: &str) -> String {
    format!(r#"{{"seq":{seq},"at":1000,"dir":"mux","kind":"{kind}","msg":{msg}}}"#)
}
/// A turn's lines, numbered as they go.
#[derive(Default)]
struct Turn {
    lines: Vec<String>,
}
impl Turn {
    fn new() -> Self {
        let mut turn = Self::default();
        turn.push(|seq| mux(seq, "user_message", r#"{"text":"q","turnId":"t"}"#));
        turn
    }
    fn push(&mut self, line: impl FnOnce(u64) -> String) -> &mut Self {
        let seq = self.lines.len() as u64 + 1;
        self.lines.push(line(seq));
        self
    }
    fn say(&mut self, message: &str, text: &str) -> &mut Self {
        let payload = format!(
            r#"{{"sessionUpdate":"agent_message_chunk","messageId":{},"content":{{"type":"text","text":{}}}}}"#,
            serde_json::to_string(message).unwrap(),
            serde_json::to_string(text).unwrap()
        );
        self.push(|seq| update(seq, &payload))
    }
    /// A call that starts and, unless `status` is empty, ends at once.
    fn call(&mut self, id: &str, kind: &str, title: &str, input: &str, status: &str) -> &mut Self {
        let start = format!(
            r#"{{"sessionUpdate":"tool_call","toolCallId":"{id}","kind":"{kind}","title":{},"rawInput":{input},"status":"in_progress"}}"#,
            serde_json::to_string(title).unwrap()
        );
        self.push(|seq| update(seq, &start));
        if !status.is_empty() {
            let end = format!(
                r#"{{"sessionUpdate":"tool_call_update","toolCallId":"{id}","status":"{status}"}}"#
            );
            self.push(|seq| update(seq, &end));
        }
        self
    }
    fn run(&mut self, id: &str) -> &mut Self {
        self.call(id, "execute", "ls", "{}", "completed")
    }
    fn end(&mut self) -> &mut Self {
        self.push(|seq| mux(seq, "turn_result", r#"{"turnId":"t","status":"completed"}"#))
    }
    /// The ops of the lines so far, in a fresh state.
    fn ops(&self) -> Vec<Op> {
        let mut state = State::default();
        let mut ops = Vec::new();
        for line in &self.lines {
            ops.extend(translate(&mut state, Harness::V1, 0, 1, line.as_bytes()).unwrap());
        }
        ops
    }
    /// The answer the group row last said: a row's text, `None` for `null`, or `Some("<none>")`
    /// when it never said one.
    fn answer(&self) -> Option<String> {
        let ops = self.ops();
        let mut text: BTreeMap<u64, String> = BTreeMap::new();
        let mut answer = Some("<none>".to_owned());
        for op in &ops {
            match &op.change {
                Change::Row(row) if row.kind == RowKind::Group => {
                    if let Some(id) = row.fields.get("answer") {
                        answer = id.parse::<u64>().ok().map(|id| format!("#{id}"));
                    }
                }
                _ => {}
            }
            if let Change::Body {
                id,
                field: BodyField::Text,
                source: BodySource::Text(piece),
                ..
            } = &op.change
            {
                text.entry(*id).or_default().push_str(piece);
            }
        }
        answer.map(|said| {
            said.strip_prefix('#')
                .and_then(|id| text.get(&id.parse::<u64>().unwrap()).cloned())
                .unwrap_or(said)
        })
    }
}

const NOTE: &str = "Let me check the logs.";
const FINDING: &str = "The cache was stale: [the fix](https://example.com/fix).";

#[test]
fn the_answer_is_the_last_reply_after_the_last_work() {
    let mut turn = Turn::new();
    turn.say("a", NOTE).run("c1").say("b", "Fixed.").end();
    assert_eq!(turn.answer().as_deref(), Some("Fixed."));
}

#[test]
fn a_turn_that_ended_on_work_answers_with_its_last_takeaway() {
    let mut turn = Turn::new();
    turn.say("a", FINDING).run("c1").say("b", NOTE).run("c2").end();
    assert_eq!(turn.answer().as_deref(), Some(FINDING));
}

#[test]
fn narration_then_work_is_no_answer() {
    let mut turn = Turn::new();
    turn.say("a", NOTE).run("c1").end();
    assert_eq!(turn.answer(), None);
}

#[test]
fn an_edit_after_the_reply_is_not_work() {
    let mut turn = Turn::new();
    turn.say("a", NOTE).call("e1", "edit", "Edit a.rs", "{}", "completed").end();
    assert_eq!(turn.answer().as_deref(), Some(NOTE));
}

#[test]
fn a_render_that_rendered_is_not_work_and_one_that_failed_is() {
    let html = r#"{"html":"<p>hi</p>"}"#;
    let mut rendered = Turn::new();
    rendered.say("a", NOTE).call("r1", "other", "mcp__cmux__render", html, "completed").end();
    assert_eq!(rendered.answer().as_deref(), Some(NOTE));
    let mut failed = Turn::new();
    failed.say("a", NOTE).call("r1", "other", "mcp__cmux__render", html, "failed").end();
    assert_eq!(failed.answer(), None);
    let mut blank = Turn::new();
    blank.say("a", NOTE).call("r1", "other", "cmux.render", r#"{"html":"  "}"#, "completed").end();
    assert_eq!(blank.answer(), None);
}

#[test]
fn a_reply_of_only_zero_width_characters_is_no_reply() {
    let mut turn = Turn::new();
    turn.say("a", FINDING).run("c1").say("b", "\u{200B}\n").end();
    assert_eq!(turn.answer().as_deref(), Some(FINDING));
}

#[test]
fn the_running_turn_names_its_answer_as_it_changes() {
    let mut turn = Turn::new();
    turn.say("a", NOTE);
    assert_eq!(turn.answer().as_deref(), Some(NOTE));
    turn.run("c1");
    assert_eq!(turn.answer(), None);
}

#[test]
fn render_names_are_the_pages() {
    for name in [
        "render",
        "mcp__cmux__render",
        "cmux.render",
        "cmux/render",
        "html_render",
        "Render (cmux)",
    ] {
        assert!(render_name(name), "{name}");
    }
    for name in ["prerender", "render page", "Bash", ""] {
        assert!(!render_name(name), "{name}");
    }
    assert!(!visible('\u{200B}') && !visible(' ') && visible('a'));
}
