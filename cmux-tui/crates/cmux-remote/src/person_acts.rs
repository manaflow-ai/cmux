//! Which lines of a session's mux control stream are a person's act: typing, pasting, a click.
//!
//! A machine that cmux paused by itself is started again for a person's act and for nothing else
//! ([`crate::connection::ClientConnection::person_acts`]). A client says far more than that with
//! nobody there: it attaches its terminals and resizes them as its windows come back, reports the
//! focus, polls, forwards ports, moves files, and answers what a program asks its terminal. So the
//! acts are named here, and a command added later is none until it is ([`counts`]).
//!
//! What this cannot tell apart: text an agent or a script types into a terminal through cmux
//! arrives as the same `send`.

use base64::Engine;
use serde::Deserialize;

use crate::mux_lanes::LenientName as Word;

/// What a line is judged by. A field of another type reads as absent; a line that does not read
/// is no act.
#[derive(Deserialize)]
struct Line<'a> {
    #[serde(borrow, default)]
    cmd: Word<'a>,
    #[serde(borrow, default)]
    operation: Word<'a>,
    #[serde(borrow, default)]
    op: Word<'a>,
    #[serde(borrow, default)]
    kind: Word<'a>,
    #[serde(borrow, default)]
    text: Word<'a>,
    #[serde(borrow, default)]
    bytes: Word<'a>,
    #[serde(borrow, default)]
    params: Option<Params<'a>>,
}

/// The same, where a resource request (`operation`) carries it.
#[derive(Default, Deserialize)]
struct Params<'a> {
    #[serde(borrow, default)]
    kind: Word<'a>,
    #[serde(borrow, default)]
    text: Word<'a>,
    #[serde(borrow, default)]
    bytes_base64: Word<'a>,
}

/// What makes a named kind of line a person's act.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Counts {
    /// The line itself: a key, a wheel, a terminal somebody opens, a command they run.
    Always,
    /// Its text or bytes, unless a terminal wrote them by itself ([`only_reports`]).
    Typed,
    /// Its start and its end, not the chunks between: a file or picture put into a terminal.
    File,
    /// A button, not the pointer alone passing over a pane.
    Pointer,
}

/// The kinds of line that are a person's act. Every other one the daemon knows is listed in
/// `person_acts_by_itself.txt`; a kind in neither fails a test, so a new one is sorted by whoever
/// adds it.
fn counts(name: &str) -> Option<Counts> {
    Some(match name {
        "send" | "terminal.input.write" => Counts::Typed,
        "paste-image" => Counts::File,
        "browser-mouse"
        | "browser-mouse-guarded"
        | "terminal.input.mouse"
        | "browser.input.mouse" => Counts::Pointer,
        // Keys and wheels.
        "send-key"
        | "browser-key"
        | "browser-key-press"
        | "browser-insert-text"
        | "browser-wheel"
        | "browser-wheel-guarded"
        | "terminal.input.keys"
        | "browser.input.key"
        | "browser.input.text"
        | "browser.input.wheel"
        // A terminal, a pane or a workspace somebody opens. Two are not here, for the app also
        // sends them by itself as it shows a window again: `create-terminal` gives an empty
        // workspace a terminal, `restart-tab` starts a kept tab's shell (`wakeParkedTabs`).
        | "new-tab"
        | "new-pane"
        | "new-pane-right"
        | "split"
        | "new-workspace"
        | "tab.create_terminal"
        | "pane.create"
        | "pane.split"
        | "workspace.create"
        // A command or a message for that machine. `shell-run` is not here: the app reads git
        // through it by itself.
        | "run"
        | "pane.run"
        | "workspace.run"
        | "agent.message.send"
        | "conversation.send"
        // A page somebody opens in a browser that runs there.
        | "new-browser-tab"
        | "tab.create_browser"
        | "browser-navigate"
        | "browser-back"
        | "browser-forward"
        | "browser-reload"
        | "browser.navigate"
        | "browser.back"
        | "browser.forward"
        | "browser.reload" => Counts::Always,
        _ => return None,
    })
}

/// Whether LINE, one client line of the mux control stream, is a person's act.
pub(crate) fn is_act(line: &[u8]) -> bool {
    let Ok(line) = serde_json::from_slice::<Line<'_>>(line) else { return false };
    let params = line.params.unwrap_or_default();
    let (kind, text, bytes) = match line.cmd.as_str() {
        Some(_) => (line.kind, line.text, line.bytes),
        None => (params.kind, params.text, params.bytes_base64),
    };
    let Some(name) = line.cmd.as_str().or(line.operation.as_str()) else { return false };
    match counts(name) {
        Some(Counts::Always) => true,
        Some(Counts::Typed) => typed(text.as_str(), bytes.as_str()),
        Some(Counts::File) => matches!(line.op.as_str(), Some("begin" | "commit")),
        Some(Counts::Pointer) => kind.as_str() != Some("move"),
        None => false,
    }
}

fn typed(text: Option<&str>, bytes: Option<&str>) -> bool {
    if text.is_some_and(|text| !only_reports(text.as_bytes())) {
        return true;
    }
    let Some(encoded) = bytes else { return false };
    // Reports are short; what is longer is not decoded to look.
    encoded.len() > 4096
        || base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .is_ok_and(|bytes| !only_reports(&bytes))
}

/// Whether BYTES are nothing but what a terminal writes by itself: focus reports, a pointer that
/// moves with no button down, and answers to a program's questions (device attributes, cursor
/// position, modes, colors, versions). Nothing at all is that too.
pub(crate) fn only_reports(mut bytes: &[u8]) -> bool {
    while !bytes.is_empty() {
        let Some(rest) = after_report(bytes) else { return false };
        bytes = rest;
    }
    true
}

/// What follows the terminal's report BYTES start with, if they do.
fn after_report(bytes: &[u8]) -> Option<&[u8]> {
    match bytes {
        [0x1b, b'[', rest @ ..] => {
            let end = rest.iter().position(|byte| (0x40..=0x7e).contains(byte))?;
            let (params, last) = (&rest[..end], rest[end]);
            let report = match last {
                b'I' | b'O' => params.is_empty(),
                b'c' | b'n' | b'y' => !params.is_empty(),
                // `CSI row ; column R`. F3 with a modifier (`CSI 1 ; 2 R`) reads the same.
                b'R' => params.contains(&b';'),
                // The keyboard mode's answer; a key itself has no `?`.
                b'u' => params.starts_with(b"?"),
                b'M' | b'm' => moves_only(params),
                _ => false,
            };
            report.then(|| &rest[end + 1..])
        }
        // OSC and DCS answers, to their terminator.
        [0x1b, b']' | b'P', rest @ ..] => {
            let end = rest.iter().position(|byte| matches!(byte, 0x07 | 0x1b))?;
            match &rest[end..] {
                [0x07, rest @ ..] | [0x1b, b'\\', rest @ ..] => Some(rest),
                _ => None,
            }
        }
        _ => None,
    }
}

/// `CSI < button ; column ; row M` of a pointer that moves with no button down: 35, and the bits
/// of the modifiers held (4, 8, 16).
fn moves_only(params: &[u8]) -> bool {
    let Some(rest) = params.strip_prefix(b"<") else { return false };
    let button = rest.split(|byte| *byte == b';').next().and_then(|digits| {
        std::str::from_utf8(digits).ok().and_then(|digits| digits.parse::<u16>().ok())
    });
    button.is_some_and(|button| button & !(4 | 8 | 16) == 35)
}

#[cfg(test)]
#[path = "person_acts_tests.rs"]
mod tests;
