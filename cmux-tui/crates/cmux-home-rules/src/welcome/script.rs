//! The Chief's welcome (`ChiefWelcome`, `ChiefWelcome+Shortcuts`, the steps `ChiefWelcomePlayer` runs).
//!
//! Three messages land one after another, each after a short quiet and a typing indicator sized to its
//! text. Swift localizes the strings and passes them in; English is the default.

use super::text::{format, grapheme_count, iso8601_millis};
use crate::ops::{OpError, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub const HELLO_CLIENT_ID: &str = "chief-welcome-hello-v2";
pub const ABOUT_CLIENT_ID: &str = "chief-welcome-about-v2";
pub const BACKGROUND_CLIENT_ID: &str = "chief-welcome-background-v1";
pub const BACKGROUND_LINK: &str = "cmux://settings/background";
pub const ANY_APP_LINK: &str = "cmux://settings/start-agent-from-any-app";
pub const ANY_APP_ACTION: &str = "palette.startAgentFromAnyApp";
pub const LEAD_IN_MS: u64 = 600;
pub const DEFAULT_AUTHOR: &str = "agent_mux";

pub const HELLO_TEXT: &str = "Welcome to cmux! 👋 I'm Chief.";
pub const ABOUT_TEXT: &str = "I can make new workspaces, start agents for you, and set up or customize cmux however you like.\nJust tell me what you want done.";
pub const BACKGROUND_FORMAT: &str = "Want to make it yours? [Pick a background](%@) from the built-in art or one of your own pictures. Or skip it and just say hi.";
pub const CHORD_FORMAT: &str = "`%1$@` then `%2$@`";
pub const ANY_APP_FORMAT: &str = "%1$@ %2$@ (off until you [turn it on](%3$@))";
pub const SHORTCUTS_HEADING: &str = "More shortcuts:";

/// The actions whose shortcuts the about message lists, in order.
pub const SHORTCUT_ACTIONS: &[&str] = &[
    "newTab",
    "newTab.default",
    "splitRight",
    "splitDown",
    "focusLocation",
    "openBrowser",
    "goToWorkspace",
    "commandPalette",
];

/// `ChiefWelcome.typingTime(for:)` in milliseconds.
pub fn typing_time(text: &str) -> u64 {
    1000u64.saturating_add(4u64.saturating_mul(grapheme_count(text) as u64)).clamp(1200, 2000)
}

/// `ChiefWelcome.readingPause(after:)` in milliseconds.
pub fn reading_pause(text: &str) -> u64 {
    400u64.saturating_add(3u64.saturating_mul(grapheme_count(text) as u64)).clamp(600, 1000)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Beat {
    #[serde(rename = "clientID", alias = "clientId")]
    pub client_id: String,
    pub text: String,
    #[serde(default)]
    pub quiet_ms: u64,
    #[serde(default)]
    pub typing_ms: u64,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Texts {
    pub hello: Option<String>,
    pub about: Option<String>,
    /// The finished background message; otherwise `backgroundFormat` (or English) with the link.
    pub background: Option<String>,
    pub background_format: Option<String>,
}

/// The three beats with their pacing (`ChiefWelcome.makeBeats(about:)`).
pub fn beats(texts: &Texts) -> Vec<Beat> {
    let background = texts.background.clone().unwrap_or_else(|| {
        format(texts.background_format.as_deref().unwrap_or(BACKGROUND_FORMAT), &[BACKGROUND_LINK])
    });
    let list = [
        (HELLO_CLIENT_ID, texts.hello.clone().unwrap_or_else(|| HELLO_TEXT.into())),
        (ABOUT_CLIENT_ID, texts.about.clone().unwrap_or_else(|| ABOUT_TEXT.into())),
        (BACKGROUND_CLIENT_ID, background),
    ];
    let mut above: Option<String> = None;
    list.into_iter()
        .map(|(id, text)| {
            let quiet_ms = above.as_deref().map_or(LEAD_IN_MS, reading_pause);
            let typing_ms = typing_time(&text);
            above = Some(text.clone());
            Beat { client_id: id.into(), text, quiet_ms, typing_ms }
        })
        .collect()
}

/// One thing `ChiefWelcome.play` does, in order.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Step {
    /// Sleep this long.
    Wait { ms: u64 },
    /// Show or hide the Chief's typing indicator.
    Typing { on: bool },
    /// Import these beats (by index into `beats`); on failure hide typing and stop.
    Import { beats: Vec<usize> },
}

/// `ChiefWelcome.play`: with typing shown, quiet, typing on, typing time, import, typing off per beat;
/// without, one import of every beat.
pub fn play_steps(beats: &[Beat], shows_typing: bool) -> Vec<Step> {
    if !shows_typing {
        return vec![
            Step::Import { beats: (0..beats.len()).collect() },
            Step::Typing { on: false },
        ];
    }
    beats
        .iter()
        .enumerate()
        .flat_map(|(index, beat)| {
            [
                Step::Wait { ms: beat.quiet_ms },
                Step::Typing { on: true },
                Step::Wait { ms: beat.typing_ms },
                Step::Import { beats: vec![index] },
                Step::Typing { on: false },
            ]
        })
        .collect()
}

/// One message of the daemon's `ConversationImportRequest` (`ConversationImportedMessage`), in its wire keys.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ImportedMessage {
    /// Always null: the owner assigns the id.
    pub id: Option<String>,
    pub client_msg_id: String,
    pub author: String,
    pub parts: Vec<Value>,
    pub created_at: String,
}

/// The daemon's `ConversationImportRequest`, in its wire keys.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ImportedRequest {
    pub conversation: String,
    pub messages: Vec<ImportedMessage>,
}

/// The daemon's `ConversationImportRequest` for these beats.
pub fn import_request(
    conversation: &str,
    author: &str,
    beats: &[Beat],
    now_seconds: f64,
) -> ImportedRequest {
    let time = iso8601_millis(now_seconds);
    let messages = beats
        .iter()
        .map(|beat| ImportedMessage {
            id: None,
            client_msg_id: beat.client_id.clone(),
            author: author.into(),
            parts: vec![json!({"type": "text", "text": beat.text})],
            created_at: time.clone(),
        })
        .collect();
    ImportedRequest { conversation: conversation.into(), messages }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Shortcut {
    pub keys: String,
    #[serde(default)]
    pub then: Option<String>,
    pub title: String,
}

impl Shortcut {
    /// From an action's shortcut steps and title: the first two steps, the title without a closing `…`.
    pub fn from_steps(steps: &[String], title: &str) -> Option<Shortcut> {
        let keys = steps.first()?.clone();
        Some(Shortcut {
            keys,
            then: steps.get(1).cloned(),
            title: title.strip_suffix('…').unwrap_or(title).to_string(),
        })
    }

    pub fn markdown(&self, chord_format: &str) -> String {
        match &self.then {
            None => format!("`{}`", self.keys),
            Some(then) => format(chord_format, &[&self.keys, then]),
        }
    }
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AboutRequest {
    pub about: Option<String>,
    pub shortcuts: Vec<Shortcut>,
    pub any_app: Option<Shortcut>,
    pub any_app_on: bool,
    pub heading: Option<String>,
    pub chord_format: Option<String>,
    pub any_app_format: Option<String>,
}

/// `ChiefWelcome.text(shortcuts:anyApp:anyAppOn:)`.
pub fn about_text(req: &AboutRequest) -> String {
    let chord = req.chord_format.as_deref().unwrap_or(CHORD_FORMAT);
    let mut blocks = vec![req.about.clone().unwrap_or_else(|| ABOUT_TEXT.into())];
    let mut lines: Vec<String> =
        req.shortcuts.iter().map(|s| format!("- {} {}", s.markdown(chord), s.title)).collect();
    if let Some(any) = &req.any_app {
        let md = any.markdown(chord);
        lines.push(if req.any_app_on {
            format!("- {md} {}", any.title)
        } else {
            format!(
                "- {}",
                format(
                    req.any_app_format.as_deref().unwrap_or(ANY_APP_FORMAT),
                    &[&md, &any.title, ANY_APP_LINK]
                )
            )
        });
    }
    if !lines.is_empty() {
        let mut block = vec![req.heading.clone().unwrap_or_else(|| SHORTCUTS_HEADING.into())];
        block.extend(lines);
        blocks.push(block.join("\n"));
    }
    blocks.join("\n\n")
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TextRequest {
    text: String,
}

/// `welcome.beats` and `welcome.playSteps`: the texts (English when missing), or the beats to play.
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BeatsRequest {
    pub hello: Option<String>,
    pub about: Option<String>,
    /// The finished background message; otherwise `backgroundFormat` (or English) with the link.
    pub background: Option<String>,
    pub background_format: Option<String>,
    pub beats: Option<Vec<Beat>>,
    pub shows_typing: bool,
}

impl BeatsRequest {
    pub fn texts(&self) -> Texts {
        Texts {
            hello: self.hello.clone(),
            about: self.about.clone(),
            background: self.background.clone(),
            background_format: self.background_format.clone(),
        }
    }

    /// Its beats, else the beats of its texts.
    pub fn beats(&self) -> Vec<Beat> {
        self.beats.clone().unwrap_or_else(|| beats(&self.texts()))
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BeatsReply {
    pub beats: Vec<Beat>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PlayReply {
    pub beats: Vec<Beat>,
    pub steps: Vec<Step>,
}

/// `welcome.importRequest`: `beats`, else the beats of `texts`, from `author` (the local Chief by default).
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportRequest {
    pub conversation: String,
    #[serde(default)]
    pub author: Option<String>,
    #[serde(default)]
    pub beats: Option<Vec<Beat>>,
    #[serde(default)]
    pub texts: Option<Texts>,
    /// Seconds since 1970.
    pub now: f64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportReply {
    pub request: ImportedRequest,
}

/// `welcome.shortcut`: one action's shortcut steps and title.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShortcutRequest {
    pub steps: Vec<String>,
    pub title: String,
}

/// A shortcut line with its Markdown.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShortcutLine {
    pub keys: String,
    pub then: Option<String>,
    pub title: String,
    pub markdown: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShortcutReply {
    pub shortcut: Option<ShortcutLine>,
}

/// `welcome.shortcutActions`: the actions the about message lists, then Start Agent from Any App.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShortcutActions {
    pub actions: Vec<String>,
    pub any_app_action: String,
    pub any_app_link: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AboutReply {
    pub text: String,
}

pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "beats" => {
            let req: BeatsRequest = parse(request)?;
            reply(&BeatsReply { beats: beats(&req.texts()) })
        }
        "typingTime" => {
            let req: TextRequest = parse(request)?;
            reply(&json!({"ms": typing_time(&req.text)}))
        }
        "readingPause" => {
            let req: TextRequest = parse(request)?;
            reply(&json!({"ms": reading_pause(&req.text)}))
        }
        "playSteps" => {
            let req: BeatsRequest = parse(request)?;
            let list = req.beats();
            let steps = play_steps(&list, req.shows_typing);
            reply(&PlayReply { beats: list, steps })
        }
        "importRequest" => {
            let req: ImportRequest = parse(request)?;
            let list = req.beats.unwrap_or_else(|| beats(&req.texts.unwrap_or_default()));
            let author = req.author.as_deref().unwrap_or(DEFAULT_AUTHOR);
            reply(&ImportReply {
                request: import_request(&req.conversation, author, &list, req.now),
            })
        }
        "shortcut" => {
            let req: ShortcutRequest = parse(request)?;
            let shortcut = Shortcut::from_steps(&req.steps, &req.title).map(|s| ShortcutLine {
                markdown: s.markdown(CHORD_FORMAT),
                keys: s.keys,
                then: s.then,
                title: s.title,
            });
            reply(&ShortcutReply { shortcut })
        }
        "shortcutActions" => reply(&ShortcutActions {
            actions: SHORTCUT_ACTIONS.iter().map(|a| (*a).to_string()).collect(),
            any_app_action: ANY_APP_ACTION.into(),
            any_app_link: ANY_APP_LINK.into(),
        }),
        "aboutText" => {
            let req: AboutRequest = parse(request)?;
            reply(&AboutReply { text: about_text(&req) })
        }
        _ => Err(OpError::Unknown),
    }
}
