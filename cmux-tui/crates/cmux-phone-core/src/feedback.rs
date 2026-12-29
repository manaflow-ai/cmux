//! A finished recording as product feedback (Swift `PhoneFeedbackClip`): one
//! Markdown message plus the files to attach. The app passes its localized
//! strings (defaults below are the English ones) and the folder's URL.
use serde::{Deserialize, Serialize};

use crate::log_tail::LogLine;
use crate::recording::{PhonePoint, Recording, RecordingEvent};

/// The localized pieces of the summary. `inputs` is a format with two
/// integers (`%lld`, or positional `%1$lld` / `%2$lld`): inputs, then taps.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub struct Strings {
    pub title: String,
    pub inputs: String,
    pub steps: String,
    pub log_errors: String,
    pub folder: String,
}

impl Default for Strings {
    fn default() -> Self {
        Strings {
            title: "Phone feedback".into(),
            inputs: "%lld inputs, %lld taps".into(),
            steps: "Steps:".into(),
            log_errors: "Log errors:".into(),
            folder: "Recording folder:".into(),
        }
    }
}

/// The most steps listed; more end in "- …".
pub const STEP_LIMIT: usize = 30;

/// The summary and the attachments, by file name inside the recording's folder.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Clip {
    pub markdown: String,
    /// The video first, then the poster frame when there is one.
    pub attachments: Vec<String>,
}

fn push_i64(out: &mut String, n: i64) {
    let mut buf = [0u8; 20];
    let neg = n < 0;
    let mut v = n.unsigned_abs();
    let mut idx = buf.len();
    loop {
        idx -= 1;
        if let Some(slot) = buf.get_mut(idx) {
            *slot = b'0' + (v % 10) as u8;
        }
        v /= 10;
        if v == 0 {
            break;
        }
    }
    if neg {
        out.push('-');
    }
    if let Some(slice) = buf.get(idx..).and_then(|b| std::str::from_utf8(b).ok()) {
        out.push_str(slice);
    }
}

fn push_clock(out: &mut String, seconds: f64) {
    let tenths = (seconds * 10.0).round() as i64;
    let mins = tenths / 600;
    let secs = (tenths / 10) % 60;
    let frac = tenths % 10;
    push_i64(out, mins);
    out.push(':');
    if (0..10).contains(&secs) {
        out.push('0');
    }
    push_i64(out, secs);
    out.push('.');
    push_i64(out, frac);
}

/// `0:07.4`: minutes, seconds and tenths.
pub fn clock(seconds: f64) -> String {
    let mut out = String::with_capacity(8);
    push_clock(&mut out, seconds);
    out
}

/// `String(format:)` with integer arguments: `%lld`/`%d` in turn, `%N$lld`
/// by position, `%%` as a percent sign.
fn push_format_integers(out: &mut String, format: &str, values: &[i64]) {
    let mut next = 0;
    let mut rest = format;
    while let Some((before, spec)) = rest.split_once('%') {
        out.push_str(before);
        if let Some(after) = spec.strip_prefix('%') {
            out.push('%');
            rest = after;
            continue;
        }
        let digits = spec.bytes().take_while(u8::is_ascii_digit).count();
        let (number, after_digits) = spec.split_at_checked(digits).unwrap_or(("", spec));
        let (position, body) = match after_digits.strip_prefix('$') {
            Some(body) if !number.is_empty() => (number.parse::<usize>().ok(), body),
            _ => (None, spec),
        };
        let after =
            ["lld", "ld", "d"].into_iter().find_map(|conversion| body.strip_prefix(conversion));
        let Some(after) = after else {
            out.push('%');
            rest = spec;
            continue;
        };
        let index = position.map_or_else(
            || {
                next += 1;
                next - 1
            },
            |position| position.saturating_sub(1),
        );
        push_i64(out, values.get(index).copied().unwrap_or(0));
        rest = after;
    }
    out.push_str(rest);
}

fn push_point(out: &mut String, point: Option<PhonePoint>) {
    if let Some(p) = point {
        out.push('(');
        push_i64(out, p.x as i64);
        out.push_str(", ");
        push_i64(out, p.y as i64);
        out.push(')');
    }
}

fn push_describe(out: &mut String, event: &RecordingEvent) {
    match event.kind.as_str() {
        "tap" => {
            out.push_str("tap ");
            push_point(out, event.point);
        }
        "swipe" => {
            out.push_str("swipe ");
            push_point(out, event.point);
            out.push_str(" → ");
            push_point(out, event.to);
        }
        _ => match &event.detail {
            Some(detail) => {
                out.push_str(&event.kind);
                out.push_str(" `");
                out.push_str(detail);
                out.push('`');
            }
            None => out.push_str(&event.kind),
        },
    }
}

/// The clip for `recording`. `log` is the log tail (see [`crate::log_tail`]);
/// `folder_url` the recording folder's URL, linked under the recording's id.
pub fn clip(recording: &Recording, log: &[LogLine], folder_url: &str, strings: &Strings) -> Clip {
    let device = &recording.device;
    let taps = recording.events.iter().filter(|event| event.kind == "tap").count();
    let shown_events = recording.events.len().min(STEP_LIMIT);
    let est = 128
        + strings.title.len()
        + device.name.len()
        + device.model.len()
        + device.os_version.len()
        + recording.notes.len()
        + shown_events * 32
        + log.len() * 64
        + folder_url.len()
        + recording.id.len();
    let mut out = String::with_capacity(est);
    out.push_str("**");
    out.push_str(&strings.title);
    out.push_str("**: ");
    out.push_str(&device.name);
    out.push_str(" (");
    out.push_str(&device.model);
    out.push_str(", ");
    out.push_str(&device.os_version);
    out.push_str(") · ");
    push_clock(&mut out, recording.duration);
    out.push_str(" · ");
    push_format_integers(&mut out, &strings.inputs, &[recording.events.len() as i64, taps as i64]);
    let notes = recording.notes.trim();
    if !notes.is_empty() {
        out.push_str("\n\n");
        out.push_str(notes);
    }
    if !recording.events.is_empty() {
        out.push_str("\n\n");
        out.push_str(&strings.steps);
        for event in recording.events.iter().take(STEP_LIMIT) {
            out.push_str("\n- ");
            push_clock(&mut out, event.at);
            out.push(' ');
            push_describe(&mut out, event);
        }
        if recording.events.len() > STEP_LIMIT {
            out.push_str("\n- …");
        }
    }
    if !log.is_empty() {
        out.push_str("\n\n");
        out.push_str(&strings.log_errors);
        out.push_str("\n```");
        for line in log {
            out.push_str("\n[");
            out.push_str(&line.level);
            out.push_str("] ");
            out.push_str(&line.process);
            out.push_str(": ");
            out.push_str(&line.message);
        }
        out.push_str("\n```");
    }
    out.push_str("\n\n");
    out.push_str(&strings.folder);
    out.push_str(" [");
    out.push_str(&recording.id);
    out.push_str("](");
    out.push_str(folder_url);
    out.push(')');
    let mut attachments = Vec::with_capacity(1 + usize::from(recording.poster.is_some()));
    attachments.push(recording.video.clone());
    if let Some(poster) = &recording.poster {
        attachments.push(poster.clone());
    }
    Clip { markdown: out, attachments }
}
