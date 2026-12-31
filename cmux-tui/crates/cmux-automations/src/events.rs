//! Named events: "when an agent goes idle", "when a pull request is opened".
//!
//! An event trigger (`--when agent-idle`) is a `watch` whose command cmux
//! supplies: the runner keeps `cmux automation events NAME` alive, and every
//! line it prints is one event, through the same debounce, condition and
//! guardrails as any `--watch`. The vocabulary is this table, so adding an
//! event is one row here plus its source in the CLI
//! (`cli/automation/events.rs`).

use std::{fmt, str::FromStr};

/// A canonical dotted event class, such as `agent.idle`.
#[derive(Clone, Debug, Eq, Hash, PartialEq)]
pub struct EventClass {
    text: String,
    segments: Vec<String>,
}

impl EventClass {
    /// Parses one concrete event class. Wildcards are only valid in patterns.
    pub fn parse(text: &str) -> Result<Self, EventClassError> {
        let segments = parse_segments(text, false)?;
        Ok(Self { text: text.to_owned(), segments })
    }

    /// The canonical dotted spelling.
    pub fn as_str(&self) -> &str {
        &self.text
    }

    /// Whether this concrete class is matched by `pattern`.
    pub fn matches(&self, pattern: &EventPattern) -> bool {
        pattern.matches(self)
    }
}

impl FromStr for EventClass {
    type Err = EventClassError;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        Self::parse(text)
    }
}

impl fmt::Display for EventClass {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

/// A dotted event pattern. `*` matches one segment and `**` matches zero or
/// more segments.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct EventPattern {
    segments: Vec<EventPatternSegment>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
enum EventPatternSegment {
    Exact(String),
    One,
    Many,
}

impl EventPattern {
    /// Parses a dotted pattern with whole-segment wildcards.
    pub fn parse(text: &str) -> Result<Self, EventClassError> {
        let segments = parse_segments(text, true)?
            .into_iter()
            .map(|segment| match segment.as_str() {
                "*" => EventPatternSegment::One,
                "**" => EventPatternSegment::Many,
                _ => EventPatternSegment::Exact(segment),
            })
            .collect();
        Ok(Self { segments })
    }

    /// Whether this pattern matches a concrete event class.
    pub fn matches(&self, class: &EventClass) -> bool {
        matches_segments(&self.segments, &class.segments)
    }
}

impl FromStr for EventPattern {
    type Err = EventClassError;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        Self::parse(text)
    }
}

impl fmt::Display for EventPattern {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut first = true;
        for segment in &self.segments {
            if !first {
                formatter.write_str(".")?;
            }
            first = false;
            formatter.write_str(match segment {
                EventPatternSegment::Exact(text) => text,
                EventPatternSegment::One => "*",
                EventPatternSegment::Many => "**",
            })?;
        }
        Ok(())
    }
}

/// Why a class or pattern is not valid dotted event syntax.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct EventClassError(pub String);

impl fmt::Display for EventClassError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for EventClassError {}

fn parse_segments(text: &str, pattern: bool) -> Result<Vec<String>, EventClassError> {
    if text.is_empty() {
        return Err(EventClassError("event class is empty".into()));
    }
    text.split('.')
        .map(|segment| {
            if segment.is_empty() {
                return Err(EventClassError("event class has an empty segment".into()));
            }
            if matches!(segment, "*" | "**") {
                if pattern {
                    return Ok(segment.to_owned());
                }
                return Err(EventClassError("wildcards are only valid in event patterns".into()));
            }
            if segment.contains('*') {
                return Err(EventClassError(
                    "wildcards must occupy a complete event class segment".into(),
                ));
            }
            if !segment
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
            {
                return Err(EventClassError(format!("invalid event class segment {segment:?}")));
            }
            Ok(segment.to_owned())
        })
        .collect()
}

fn matches_segments(pattern: &[EventPatternSegment], class: &[String]) -> bool {
    match (pattern, class) {
        ([], []) => true,
        ([EventPatternSegment::Many, rest @ ..], []) => matches_segments(rest, class),
        ([], _) => false,
        ([EventPatternSegment::Many, rest @ ..], [_, class_rest @ ..]) => {
            matches_segments(rest, class) || matches_segments(pattern, class_rest)
        }
        ([EventPatternSegment::One, rest @ ..], [_, class_rest @ ..]) => {
            matches_segments(rest, class_rest)
        }
        ([EventPatternSegment::Exact(want), rest @ ..], [got, class_rest @ ..]) => {
            want == got && matches_segments(rest, class_rest)
        }
        _ => false,
    }
}

/// One event an automation can start on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EventKind {
    /// The `--when` word: `agent-idle`.
    pub name: &'static str,
    /// The canonical dotted class in emitted event payloads.
    pub class: &'static str,
    /// How the GUI and `show` say the trigger: "When an agent goes idle".
    pub label: &'static str,
    /// One line for `cmux automation events`.
    pub summary: &'static str,
    /// Where the event comes from and how late it can be, said plainly.
    pub source: &'static str,
    /// Lines closer together than this are one event.
    pub debounce_seconds: u64,
    /// The guardrails a new automation on this event gets unless flags say otherwise.
    pub cooldown_seconds: u64,
    pub max_runs_per_day: Option<u32>,
    /// What `cmux automation test` feeds the condition and the prompt when no
    /// `--event` is given: one line the source would print.
    pub sample: &'static str,
}

/// Every event, in the order `cmux automation events` lists them.
pub const EVENTS: &[EventKind] = &[
    EventKind {
        name: "agent-idle",
        class: "agent.idle",
        label: "When an agent goes idle",
        summary: "an agent in a terminal or an agent chat finishes its turn and waits",
        source: "pushed by the cmux daemon for terminal agents; agent chats are read from the \
                 cmux daemon's chat list once a second, so a run starts within a few seconds",
        debounce_seconds: 5,
        cooldown_seconds: 60,
        max_runs_per_day: Some(48),
        sample: r#"{"event":"agent-idle","class":"agent.idle","kind":"agent","change":"state","id":"tab_1","source":"chat","state":"idle","agent_session":"fix-login"}"#,
    },
    EventKind {
        name: "agent-needs-input",
        class: "agent.needs_input",
        label: "When an agent needs input",
        summary: "an agent asks a question or waits on a permission prompt",
        source: "pushed by the cmux daemon for terminal agents; agent chats are read from the \
                 cmux daemon's chat list and permission prompts from the cmux app once a second",
        debounce_seconds: 5,
        cooldown_seconds: 60,
        max_runs_per_day: Some(48),
        sample: r#"{"event":"agent-needs-input","class":"agent.needs_input","kind":"dialog","change":"opened","id":"req_1","dialog_kind":"permissionRequest"}"#,
    },
    EventKind {
        name: "pr-opened",
        class: "pull_request.opened",
        label: "When a pull request is opened",
        summary: "you, or an agent signed in as you, open a pull request on GitHub",
        source: "nothing pushes GitHub changes to cmux yet: read through `gh` (signed in) every \
                 5 minutes, the GitHub pull requests signal's own pace, so a run starts up to \
                 5 minutes after the pull request opens",
        debounce_seconds: 5,
        cooldown_seconds: 0,
        max_runs_per_day: Some(24),
        sample: r#"{"event":"pr-opened","class":"pull_request.opened","url":"https://github.com/octo/app/pull/7","repo":"octo/app","number":7,"title":"Fix the login redirect","draft":false}"#,
    },
];

/// The event named `name`.
pub fn find(name: &str) -> Option<&'static EventKind> {
    EVENTS.iter().find(|e| e.name == name)
}

/// The names, joined for an error or a help line: `agent-idle, agent-needs-input, pr-opened`.
pub fn names() -> String {
    let cap =
        EVENTS.iter().map(|e| e.name.len()).sum::<usize>() + EVENTS.len().saturating_sub(1) * 2;
    let mut out = String::with_capacity(cap);
    for (idx, event) in EVENTS.iter().enumerate() {
        if idx > 0 {
            out.push_str(", ");
        }
        out.push_str(event.name);
    }
    out
}

/// The watch command the runner keeps alive for `name`: `cmux automation
/// events NAME` through `program` (the runner's own binary), quoted for `/bin/sh -c`.
pub fn watch_command(program: &str, name: &str) -> String {
    const MID: &str = " automation events ";
    let mut out = String::with_capacity(program.len() + MID.len() + name.len() + 4);
    push_sh_quoted(&mut out, program);
    out.push_str(MID);
    push_sh_quoted(&mut out, name);
    out
}

fn push_sh_quoted(out: &mut String, word: &str) {
    if !word.is_empty()
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_./:@+".contains(&b))
    {
        out.push_str(word);
        return;
    }
    out.push('\'');
    let mut rest = word;
    while let Some(pos) = rest.find('\'') {
        if let Some(head) = rest.get(..pos) {
            out.push_str(head);
        }
        out.push_str(r"'\''");
        rest = rest.get(pos + 1..).unwrap_or("");
    }
    out.push_str(rest);
    out.push('\'');
}

#[cfg(test)]
#[path = "events_tests.rs"]
mod tests;
