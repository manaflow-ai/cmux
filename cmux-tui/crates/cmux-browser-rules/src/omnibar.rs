//! The omnibar state machine, out of the Swift `OmnibarReducer` (CmuxNextBrowser
//! `Omnibox/OmnibarReducer*.swift`, `OmnibarRules`, `OmnibarKeyword`): `(state, input) -> (state, effects)`,
//! pure. Rules are in plans/cmux-next/focus.md, section "Omnibar".
//!
//! Swift keeps what needs its libraries and answers it as data. The request carries the extension
//! keywords, the default search engine's keyword and, for the URLs the step will likely read, their
//! display and editing texts (`BrowserURLDisplay`). Anything else the step needs from the resolver
//! (where typed text goes, the typo fix, a URL for text, a search URL, the late-row merge, a URL's
//! texts) it asks for: the reply is `{asks}` instead of `{transition}`, and Swift calls again with
//! the answers. A missing answer reads as nothing (no destination, no URL, empty texts) until it is
//! answered, so a step with asks never leaves the library.
//!
//! Text follows Swift: lengths and ranges in UTF-16 units (`NSString`, `NSRange`), `count`,
//! `prefix` and `dropFirst` in grapheme clusters, `==` and `hasPrefix` under canonical
//! equivalence, `lowercased()` scalar by scalar, and `CharacterSet.whitespaces` (Zs and tab) and
//! `.newlines` for trimming.
//!
//! | op | request | reply |
//! | --- | --- | --- |
//! | `browser_rules_omnibar_reduce` | [`ReduceRequest`] | `{asks}` or `{transition}` ([`Reply`]) |

use crate::ops::OpError;
use crate::tab_state::{Url, UrlParts};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

/// `NSRange` as Foundation encodes it: `[location, length]`.
pub type Range = (i64, i64);
/// `CGPoint` as CoreGraphics encodes it: `[x, y]`.
pub type Point = (f64, f64);

/// Foundation's `NSNotFound` (`Int.max`).
pub const NOT_FOUND: i64 = i64::MAX;
/// Undo entries kept per editing session.
pub const UNDO_LIMIT: usize = 100;

// MARK: State

/// `OmnibarState.Phase`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Phase {
    Idle {},
    Focused {},
    Editing {},
    Committing { display: Option<Url> },
}

/// `OmnibarState.Edit`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Edit {
    pub user_text: String,
    pub inline_completion: String,
    pub selection: Range,
    pub marked: Option<Range>,
    pub suppress_completion: bool,
}

/// `OmnibarState.HighlightSource`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HighlightSource {
    Keyboard {},
    Mouse {},
}

/// `BrowserSuggestion.Kind`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Navigate {},
    Search {},
    History {},
    Bookmark {},
    Keyword {},
    SwitchToTab {},
    Answer {},
}

fn yes() -> bool {
    true
}

/// `BrowserSuggestion`, one row of the card.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Row {
    pub kind: Kind,
    pub title: String,
    pub detail: String,
    pub url: Url,
    pub score: f64,
    pub content: Option<String>,
    #[serde(default = "yes")]
    pub inline_completable: bool,
    pub tab_key: Option<String>,
}

/// `OmnibarState.Popup`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Popup {
    pub rows: Vec<Row>,
    pub selected: Option<i64>,
    pub hover: Option<i64>,
    pub source: HighlightSource,
    pub pointer: Option<Point>,
    pub stale: bool,
}

impl Popup {
    fn contains(&self, row: i64) -> bool {
        row >= 0 && (row as usize) < self.rows.len()
    }

    /// The one row drawn highlighted.
    pub fn highlighted(&self) -> Option<i64> {
        if self.source == (HighlightSource::Mouse {})
            && let Some(hover) = self.hover
            && self.contains(hover)
        {
            return Some(hover);
        }
        self.selected.filter(|selected| self.contains(*selected))
    }

    /// The keyboard selection when it is an arrowed row (past the default one).
    fn arrowed(&self) -> Option<usize> {
        self.selected
            .filter(|selected| *selected > 0 && self.contains(*selected))
            .map(|row| row as usize)
    }
}

/// `OmnibarState.UndoEntry`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UndoEntry {
    pub text: String,
    pub selection: Range,
    pub untouched: bool,
}

impl UndoEntry {
    /// Swift's synthesized `==` (the text compares under canonical equivalence).
    fn same(&self, other: &Self) -> bool {
        swift_eq(&self.text, &other.text)
            && self.selection == other.selection
            && self.untouched == other.untouched
    }
}

/// `OmnibarState.EditKind`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EditKind {
    Insert {},
    Delete {},
    Paste {},
}

/// `OmnibarState.KeywordEntry`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum KeywordEntry {
    Space {},
    Tab {},
    Shortcut {},
}

impl Default for HighlightSource {
    fn default() -> Self {
        Self::Keyboard {}
    }
}

impl Default for KeywordEntry {
    fn default() -> Self {
        Self::Space {}
    }
}

/// `OmnibarInput.MouseButton`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MouseButton {
    Left {},
    Right {},
}

/// `OmnibarState.Mouse`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Mouse {
    pub pressed: bool,
    pub click_count: i64,
    pub button: MouseButton,
    pub select_all_on_release: bool,
    pub word_at_press: Option<Range>,
    #[serde(default)]
    pub dragged: bool,
}

/// `OmnibarKeyword`. The search engine stays the JSON Swift gave: only whether there is one counts here.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Keyword {
    #[serde(rename = "extensionID")]
    pub extension_id: String,
    pub keyword: String,
    pub name: String,
    pub default_description: Option<String>,
    pub search_engine: Option<Value>,
}

/// `OmnibarState`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct State {
    pub phase: Phase,
    pub keyword: Option<Keyword>,
    pub keyword_entry: KeywordEntry,
    #[serde(rename = "pageURL")]
    pub page_url: Option<Url>,
    pub retained_text: Option<String>,
    pub saved_selection: Option<Range>,
    pub edit: Edit,
    pub popup: Popup,
    pub generation: u64,
    pub elided: bool,
    pub mouse: Option<Mouse>,
    pub double_click_word: Option<Range>,
    pub undo: Vec<UndoEntry>,
    pub redo: Vec<UndoEntry>,
    pub last_edit_kind: Option<EditKind>,
    pub edit_has_paste: bool,
    #[serde(rename = "showsFullURLs")]
    pub shows_full_urls: bool,
}

impl State {
    /// `OmnibarState(pageURL:)`.
    pub fn new(page_url: Option<Url>) -> Self {
        Self {
            phase: Phase::Idle {},
            keyword: None,
            keyword_entry: KeywordEntry::Space {},
            page_url,
            retained_text: None,
            saved_selection: None,
            edit: Edit::default(),
            popup: Popup::default(),
            generation: 0,
            elided: false,
            mouse: None,
            double_click_word: None,
            undo: Vec::new(),
            redo: Vec::new(),
            last_edit_kind: None,
            edit_has_paste: false,
            shows_full_urls: false,
        }
    }

    pub fn has_focus(&self) -> bool {
        matches!(self.phase, Phase::Focused {} | Phase::Editing {})
    }

    pub fn is_composing(&self) -> bool {
        self.edit.marked.is_some()
    }

    fn is_editing(&self) -> bool {
        self.phase == (Phase::Editing {})
    }

    fn is_focused(&self) -> bool {
        self.phase == (Phase::Focused {})
    }

    /// The selected suffix range while an inline completion shows.
    pub fn completion_range(&self) -> Range {
        (length(&self.edit.user_text), length(&self.edit.inline_completion))
    }

    /// True when the suggestion panel is on screen.
    pub fn is_popup_open(&self) -> bool {
        self.is_editing() && !self.popup.rows.is_empty()
    }
}

// MARK: Input and effects

/// `OmnibarInput.Field`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Field {
    pub text: String,
    pub selection: Range,
    pub marked: Option<Range>,
}

/// `OmnibarInput.Disposition`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Disposition {
    CurrentTab {},
    NewBackgroundTab {},
    NewForegroundTab {},
    NewWindow {},
}

/// `OmnibarInput.Key`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Key {
    Up {},
    Down {},
    Tab {},
    BackTab {},
    Enter {
        #[serde(rename = "_0")]
        disposition: Disposition,
    },
    #[serde(rename = "enterAddingTLD")]
    EnterAddingTld {
        #[serde(rename = "_0")]
        disposition: Disposition,
    },
    Escape {},
    SelectAll {},
    FocusLocation {},
    Home {
        extend: bool,
    },
    DeleteSuggestion {},
    Undo {},
    Redo {},
    BackspaceAtStart {},
    SearchWithDefaultEngine {},
}

/// `OmnibarInput.FocusSource`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FocusSource {
    Mouse {},
    Keyboard {},
    Programmatic {},
}

/// `OmnibarInput`. `dropped` text arrives cleaned (`OmnibarRules.droppedText`, which Swift keeps for
/// the drop target).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Input {
    FocusGained {
        #[serde(rename = "_0")]
        source: FocusSource,
    },
    FocusLost {},
    FieldChanged {
        #[serde(rename = "_0")]
        field: Field,
        #[serde(rename = "_1")]
        kind: Option<EditKind>,
    },
    Key {
        #[serde(rename = "_0")]
        key: Key,
    },
    #[serde(rename_all = "camelCase")]
    FieldMouseDown {
        click_count: i64,
        button: MouseButton,
        word: Option<Range>,
    },
    FieldMouseDragged {},
    FieldMouseUp {},
    RowHover {
        row: Option<i64>,
        pointer: Point,
    },
    RowClick {
        row: i64,
        #[serde(rename = "_1")]
        disposition: Disposition,
    },
    PopupScroll {},
    Suggestions {
        generation: u64,
        rows: Vec<Row>,
    },
    MoreSuggestions {
        generation: u64,
        rows: Vec<Row>,
        capacity: i64,
    },
    #[serde(rename = "pageURLChanged")]
    PageUrlChanged {
        #[serde(rename = "_0")]
        url: Option<Url>,
    },
    #[serde(rename = "showFullURLsChanged")]
    ShowFullUrlsChanged {
        #[serde(rename = "_0")]
        full: bool,
    },
    SearchEngineChanged {},
    PasteAndGo {
        #[serde(rename = "_0")]
        text: String,
    },
    Dropped {
        #[serde(rename = "_0")]
        text: String,
    },
}

/// `OmnibarEndReason`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EndReason {
    Commit {
        #[serde(rename = "_0")]
        url: Url,
    },
    Open {
        #[serde(rename = "_0")]
        url: Url,
        #[serde(rename = "_1")]
        disposition: Disposition,
    },
    Cancel {},
    Blur {},
    Keyword {
        #[serde(rename = "extensionID")]
        extension_id: String,
        text: String,
        disposition: Disposition,
    },
    SwitchToTab {
        key: String,
    },
}

/// `OmnibarEffect`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Effect {
    Query {
        generation: u64,
        text: String,
    },
    CancelQuery {},
    Beep {},
    Began {},
    Ended {
        #[serde(rename = "_0")]
        reason: EndReason,
    },
    DeleteSuggestion {
        #[serde(rename = "_0")]
        url: Url,
    },
    TypedNavigation {
        #[serde(rename = "_0")]
        url: Url,
    },
    #[serde(rename = "typedHTTPSUpgrade")]
    TypedHttpsUpgrade {
        #[serde(rename = "_0")]
        url: Url,
    },
    HostTypoFixed {
        #[serde(rename = "typedHost")]
        typed_host: String,
    },
    CopyAnswer {
        #[serde(rename = "_0")]
        text: String,
    },
    KeywordStarted {
        #[serde(rename = "extensionID")]
        extension_id: String,
    },
    KeywordInput {
        #[serde(rename = "extensionID")]
        extension_id: String,
        text: String,
        generation: u64,
    },
    KeywordEnded {
        #[serde(rename = "extensionID")]
        extension_id: String,
    },
}

/// `OmnibarTransition`: the result of one step.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Transition {
    pub state: State,
    pub effects: Vec<Effect>,
    /// The input was consumed. For keys, false means the field editor runs its default.
    pub handled: bool,
}

// MARK: What Swift answers

/// `OmniboxDestination`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Destination {
    Url {
        #[serde(rename = "_0")]
        url: Url,
    },
    Search {
        query: String,
        url: Url,
    },
}

impl Destination {
    pub fn url(&self) -> &Url {
        match self {
            Self::Url { url } | Self::Search { url, .. } => url,
        }
    }
}

/// `OmniboxResolver.typoFixedURL(for:)`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TypoFix {
    pub url: Url,
    pub typed_host: String,
}

/// A URL's texts (`BrowserURLDisplay`): `display` is `displayText(for:)`, `editing` is
/// `editingText(for:)`, `root` is `url.path() == "/"`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UrlInfo {
    pub url: Url,
    pub display: String,
    pub editing: String,
    pub root: bool,
}

/// What the step needs Swift to answer.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Ask {
    /// `resolver.destination(for: text)`: answer `destination`.
    Destination { text: String },
    /// `resolver.typoFixedURL(for: text)`: answer `typoFix`.
    TypoFixed { text: String },
    /// `resolver.urlResolver.url(for: text)`: answer `url`.
    Url { text: String },
    /// `engine.searchURL(for: query) ?? (query.isEmpty ? engine.siteURL : nil)`: answer `url`.
    KeywordUrl { engine: Value, query: String },
    /// `OmniboxMerge.merge(visible:highlight:incoming:capacity:)`: answer `rows`.
    Merge { visible: Vec<Row>, highlight: i64, incoming: Vec<Row>, capacity: i64 },
    /// The URL's texts: answer by adding them to the request's `urls`.
    UrlInfo { url: Url },
}

/// One answered ask. Fields that do not apply to the ask are absent; an absent answer is nil.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Answer {
    pub ask: Ask,
    pub destination: Option<Destination>,
    pub typo_fix: Option<TypoFix>,
    pub url: Option<Url>,
    pub rows: Option<Vec<Row>>,
}

/// `browser_rules_omnibar_reduce`'s request.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReduceRequest {
    pub state: State,
    pub input: Input,
    /// `resolver.keywords`.
    #[serde(default)]
    pub keywords: Vec<Keyword>,
    /// The default search engine's keyword: its entry among `keywords`, else one made from it.
    pub default_keyword: Keyword,
    /// Texts of URLs the step may read.
    #[serde(default)]
    pub urls: Vec<UrlInfo>,
    #[serde(default)]
    pub answers: Vec<Answer>,
}

/// `browser_rules_omnibar_reduce`'s reply: asks to answer, or the step's result.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub enum Reply {
    #[serde(rename = "asks")]
    Asks(Vec<Ask>),
    #[serde(rename = "transition")]
    Transition(Transition),
}

/// Runs one step. Asks the step could not answer from `request` come back instead of a result.
pub fn reduce(request: &ReduceRequest) -> Reply {
    let mut step = Step {
        state: request.state.clone(),
        effects: Vec::new(),
        handled: true,
        oracle: Oracle { request, asks: Vec::new() },
    };
    step.handle(request.input.clone());
    if step.oracle.asks.is_empty() {
        Reply::Transition(Transition {
            state: step.state,
            effects: step.effects,
            handled: step.handled,
        })
    } else {
        Reply::Asks(step.oracle.asks)
    }
}

/// Answers the `browser_rules_omnibar_*` ops; None for other ops.
pub fn call(op: &str, request: Value) -> Option<Result<Value, OpError>> {
    match op {
        "browser_rules_omnibar_reduce" => Some(
            serde_json::from_value::<ReduceRequest>(request)
                .map_err(|error| OpError::Invalid(error.to_string()))
                .map(|request| serde_json::to_value(reduce(&request)).unwrap_or(Value::Null)),
        ),
        _ => None,
    }
}

/// Reads the request's answers; records what it lacks.
struct Oracle<'a> {
    request: &'a ReduceRequest,
    asks: Vec<Ask>,
}

impl Oracle<'_> {
    fn answer(&mut self, ask: Ask) -> Option<&Answer> {
        let request = self.request;
        let found = request.answers.iter().find(|answer| answer.ask == ask);
        if found.is_none() && !self.asks.contains(&ask) {
            self.asks.push(ask);
        }
        found
    }

    fn destination(&mut self, text: &str) -> Option<Destination> {
        self.answer(Ask::Destination { text: text.to_owned() }).and_then(|a| a.destination.clone())
    }

    fn typo_fixed(&mut self, text: &str) -> Option<TypoFix> {
        self.answer(Ask::TypoFixed { text: text.to_owned() }).and_then(|a| a.typo_fix.clone())
    }

    fn url(&mut self, text: &str) -> Option<Url> {
        self.answer(Ask::Url { text: text.to_owned() }).and_then(|a| a.url.clone())
    }

    fn keyword_url(&mut self, engine: &Value, query: &str) -> Option<Url> {
        self.answer(Ask::KeywordUrl { engine: engine.clone(), query: query.to_owned() })
            .and_then(|a| a.url.clone())
    }

    fn merge(
        &mut self,
        visible: &[Row],
        highlight: i64,
        incoming: &[Row],
        capacity: i64,
    ) -> Vec<Row> {
        let ask = Ask::Merge {
            visible: visible.to_vec(),
            highlight,
            incoming: incoming.to_vec(),
            capacity,
        };
        self.answer(ask).and_then(|a| a.rows.clone()).unwrap_or_else(|| visible.to_vec())
    }

    /// The texts of `url`; empty for no URL (`BrowserURLDisplay` answers "" for nil).
    fn info(&mut self, url: Option<&str>) -> UrlInfo {
        let Some(url) = url else { return UrlInfo::default() };
        let request = self.request;
        if let Some(info) = request.urls.iter().find(|info| info.url == url) {
            return info.clone();
        }
        let ask = Ask::UrlInfo { url: url.to_owned() };
        if !self.asks.contains(&ask) {
            self.asks.push(ask);
        }
        UrlInfo { url: url.to_owned(), ..UrlInfo::default() }
    }
}

// MARK: Swift text

/// `text.utf16.count`.
pub fn length(text: &str) -> i64 {
    text.encode_utf16().count() as i64
}

fn all(text: &str) -> Range {
    (0, length(text))
}

fn caret_at_end(text: &str) -> Range {
    (length(text), 0)
}

fn upper_bound(range: Range) -> i64 {
    range.0.saturating_add(range.1)
}

/// `OmnibarRules.clamped`: `selection` limited to a text of `length` UTF-16 units; a caret stays a caret.
pub fn clamped(selection: Range, length: i64) -> Range {
    if selection.0 == NOT_FOUND {
        return (length, 0);
    }
    let location = selection.0.max(0).min(length);
    (location, selection.1.max(0).min(length - location))
}

/// Swift `String ==`: canonical equivalence.
pub fn swift_eq(a: &str, b: &str) -> bool {
    a == b || a.nfc().eq(b.nfc())
}

/// Swift `lowercased()`: each scalar's lowercase mapping, no context.
pub fn lowercased(text: &str) -> String {
    text.chars().flat_map(char::to_lowercase).collect()
}

/// Swift `count`: grapheme clusters.
pub fn count(text: &str) -> usize {
    text.graphemes(true).count()
}

/// Swift `dropFirst(n)`.
pub fn drop_first(text: &str, n: usize) -> &str {
    match text.grapheme_indices(true).nth(n) {
        Some((index, _)) => &text[index..],
        None => "",
    }
}

/// Swift `prefix(n)`.
fn prefix(text: &str, n: usize) -> &str {
    match text.grapheme_indices(true).nth(n) {
        Some((index, _)) => &text[..index],
        None => text,
    }
}

/// Swift `dropLast()`.
fn drop_last(text: &str) -> &str {
    match text.grapheme_indices(true).next_back() {
        Some((index, _)) => &text[..index],
        None => "",
    }
}

/// Swift `hasPrefix`: character by character, each under canonical equivalence.
pub fn has_prefix(text: &str, prefix: &str) -> bool {
    let mut characters = text.graphemes(true);
    prefix.graphemes(true).all(|wanted| characters.next().is_some_and(|got| swift_eq(got, wanted)))
}

/// Swift `hasSuffix`.
fn has_suffix(text: &str, suffix: &str) -> bool {
    let mut characters = text.graphemes(true).rev();
    suffix
        .graphemes(true)
        .rev()
        .all(|wanted| characters.next().is_some_and(|got| swift_eq(got, wanted)))
}

/// The first scalar of a character, as Swift's `Character` properties read it.
fn first_scalar(character: &str) -> char {
    character.chars().next().unwrap_or('\0')
}

/// `CharacterSet.whitespaces`: general category Zs and tab.
pub fn is_whitespace_scalar(c: char) -> bool {
    matches!(
        c,
        '\t' | ' ' | '\u{a0}' | '\u{1680}' | '\u{2000}'
            ..='\u{200a}' | '\u{202f}' | '\u{205f}' | '\u{3000}'
    )
}

/// `CharacterSet.newlines`.
pub fn is_newline_scalar(c: char) -> bool {
    matches!(c, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `trimmingCharacters(in: .whitespaces)`.
pub fn trim_whitespace(text: &str) -> &str {
    text.trim_matches(is_whitespace_scalar)
}

/// `trimmingCharacters(in: .whitespacesAndNewlines)`.
fn trim_whitespace_and_newlines(text: &str) -> &str {
    text.trim_matches(|c| is_whitespace_scalar(c) || is_newline_scalar(c))
}

/// `NSString.range(of:)`: the UTF-16 offset of the first `needle` in `haystack`; never for an empty needle.
fn utf16_find(haystack: &[u16], needle: &[u16]) -> Option<i64> {
    if needle.is_empty() || needle.len() > haystack.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|window| window == needle).map(|index| index as i64)
}

/// `NSString.substring(with:)` for a clamped range.
fn utf16_substring(text: &str, range: Range) -> String {
    let units: Vec<u16> = text.encode_utf16().collect();
    let start = (range.0.max(0) as usize).min(units.len());
    let end = (upper_bound(range).max(0) as usize).clamp(start, units.len());
    String::from_utf16_lossy(&units[start..end])
}

fn scheme_is(url: &str, scheme: &str) -> bool {
    UrlParts::of(url).scheme.is_some_and(|s| s.eq_ignore_ascii_case(scheme))
}

// MARK: Rules (`OmnibarRules`, `OmnibarKeyword`)

/// `OmnibarRules.singleLine`: every line break becomes a space, so UTF-16 offsets stay.
pub fn single_line(text: &str) -> String {
    text.chars().map(|c| if is_newline_scalar(c) { ' ' } else { c }).collect()
}

/// The bare host `desiredTLDURL` wraps in `www.` and `.com`, and the rest of the text after it; nil when
/// the text is anything else (a scheme, a port, spaces, a host with a dot).
pub fn desired_tld_text(typed: &str) -> Option<String> {
    let text = trim_whitespace(typed);
    if text.is_empty()
        || text.graphemes(true).any(|c| first_scalar(c).is_whitespace())
        || text.contains(':')
    {
        return None;
    }
    let host_end = text
        .grapheme_indices(true)
        .find(|(_, c)| matches!(*c, "/" | "?" | "#"))
        .map_or(text.len(), |(index, _)| index);
    let mut host = lowercased(&text[..host_end]);
    if has_prefix(&host, "www.") {
        host = drop_first(&host, 4).to_owned();
    }
    let letters = host.graphemes(true).all(|c| {
        let scalar = first_scalar(c);
        scalar.is_alphabetic() || scalar.is_numeric() || c == "-"
    });
    if host.is_empty() || host.contains('.') || host.contains('@') || !letters {
        return None;
    }
    Some(format!("www.{host}.com{}", &text[host_end..]))
}

/// `OmnibarKeyword.match`: the keyword `text` starts, followed by a space, and the text after it.
pub fn keyword_match<'k>(text: &str, keywords: &'k [Keyword]) -> Option<(&'k Keyword, String)> {
    for keyword in keywords.iter().filter(|k| !k.keyword.is_empty()) {
        let prefix_text = format!("{} ", keyword.keyword);
        let n = count(&prefix_text);
        if count(text) >= n && swift_eq(&lowercased(prefix(text, n)), &lowercased(&prefix_text)) {
            return Some((keyword, drop_first(text, n).to_owned()));
        }
    }
    None
}

/// `OmnibarKeyword.exact`: the keyword `text` is exactly; a search engine's keyword also matches its
/// site as the field shows a completed address.
pub fn keyword_exact<'k>(text: &str, keywords: &[&'k Keyword]) -> Option<&'k Keyword> {
    let lowered = lowercased(text);
    if let Some(keyword) = keywords
        .iter()
        .find(|k| !k.keyword.is_empty() && swift_eq(&lowercased(&k.keyword), &lowered))
    {
        return Some(keyword);
    }
    let mut host = lowered;
    for prefix_text in ["https://", "http://", "www."] {
        if has_prefix(&host, prefix_text) {
            host = drop_first(&host, count(prefix_text)).to_owned();
        }
    }
    if has_suffix(&host, "/") {
        host = drop_last(&host).to_owned();
    }
    keywords
        .iter()
        .find(|k| {
            k.search_engine.is_some()
                && !k.keyword.is_empty()
                && swift_eq(&lowercased(&k.keyword), &host)
        })
        .copied()
}

// MARK: The step

/// How a selection change asks to show the full URL (Chromium `UnelisionGesture`).
#[derive(Clone, Copy, PartialEq, Eq)]
enum Unelision {
    Home,
    MouseRelease,
    Other,
}

/// One reducer step: the state being built and the effects it asks for.
struct Step<'a> {
    state: State,
    effects: Vec<Effect>,
    handled: bool,
    oracle: Oracle<'a>,
}

impl Step<'_> {
    fn handle(&mut self, input: Input) {
        match input {
            Input::FocusGained { source } => self.focus_gained(source),
            Input::FocusLost {} => self.focus_lost(),
            Input::FieldChanged { field, kind } => self.field_changed(field, kind),
            Input::Key { key } => self.key(key),
            Input::FieldMouseDown { click_count, button, word } => {
                self.field_mouse_down(click_count, button, word)
            }
            Input::FieldMouseDragged {} => {
                if let Some(mouse) = &mut self.state.mouse {
                    mouse.dragged = true;
                }
            }
            Input::FieldMouseUp {} => self.field_mouse_up(),
            Input::RowHover { row, pointer } => self.row_hover(row, pointer),
            Input::RowClick { row, disposition } => self.row_click(row, disposition),
            // At most 8 rows: the card never scrolls, the wheel is swallowed.
            Input::PopupScroll {} => {}
            Input::Suggestions { generation, rows } => self.suggestions_arrived(rows, generation),
            Input::MoreSuggestions { generation, rows, capacity } => {
                self.more_suggestions_arrived(&rows, generation, capacity);
            }
            Input::PageUrlChanged { url } => self.page_url_changed(url),
            Input::ShowFullUrlsChanged { full } => self.show_full_urls_changed(full),
            Input::SearchEngineChanged {} => {
                if self.state.is_editing() {
                    self.refresh_suggestions(true);
                }
            }
            Input::PasteAndGo { text } => self.paste_and_go(&text),
            Input::Dropped { text } => self.dropped(text),
        }
    }

    // MARK: Derived text

    /// The text the bar shows for `url` at rest: the compact URL, or the full one.
    fn steady_text(&mut self, url: Option<&str>) -> String {
        let info = self.oracle.info(url);
        if self.state.shows_full_urls { info.editing } else { info.display }
    }

    /// The full page URL (Chromium `url_for_editing_`).
    fn permanent_text(&mut self) -> String {
        let page = self.state.page_url.clone();
        self.oracle.info(page.as_deref()).editing
    }

    /// The steady-state page URL (Chromium `display_text_`).
    fn display_text(&mut self) -> String {
        let page = self.state.page_url.clone();
        self.steady_text(page.as_deref())
    }

    /// True when focusing may show the elided URL: it differs from the full one.
    fn can_elide(&mut self) -> bool {
        let permanent = self.permanent_text();
        !permanent.is_empty() && !swift_eq(&self.display_text(), &permanent)
    }

    /// `OmnibarRules.fillText`: text a row puts in the field when it is selected with the arrow keys.
    fn fill_text(&mut self, row: &Row) -> String {
        match row.kind {
            Kind::Search {} => row.title.clone(),
            Kind::Keyword {} | Kind::Answer {} => {
                row.content.clone().unwrap_or_else(|| row.title.clone())
            }
            Kind::Navigate {} | Kind::History {} | Kind::Bookmark {} | Kind::SwitchToTab {} => {
                self.oracle.info(Some(&row.url)).editing
            }
        }
    }

    /// Exactly what the field must contain.
    fn field_text(&mut self) -> String {
        match self.state.phase.clone() {
            Phase::Idle {} => match self.state.retained_text.clone() {
                Some(text) => text,
                None => self.display_text(),
            },
            Phase::Committing { display } => self.steady_text(display.as_deref()),
            Phase::Focused {} => {
                if self.state.elided {
                    self.display_text()
                } else {
                    self.permanent_text()
                }
            }
            Phase::Editing {} => match self.state.popup.arrowed() {
                Some(selected) => {
                    let row = self.state.popup.rows[selected].clone();
                    self.fill_text(&row)
                }
                None => {
                    format!("{}{}", self.state.edit.user_text, self.state.edit.inline_completion)
                }
            },
        }
    }

    /// What the user sees as their text: the arrowed row's text, else what they typed without the
    /// inline completion. Also what Enter sends in a keyword session (`keywordCommitText`).
    fn visible_user_text(&mut self) -> String {
        match self.state.popup.arrowed() {
            Some(selected) => {
                let row = self.state.popup.rows[selected].clone();
                self.fill_text(&row)
            }
            None => self.state.edit.user_text.clone(),
        }
    }

    /// `OmnibarRules.completionForms`: the compact display text and the full URL.
    fn completion_forms(&mut self, url: &str) -> Vec<String> {
        let info = self.oracle.info(Some(url));
        let full = if has_suffix(url, "/") && info.root {
            drop_last(url).to_owned()
        } else {
            url.to_owned()
        };
        [info.display, full].into_iter().filter(|form| !form.is_empty()).collect()
    }

    /// `OmnibarRules.inlineCompletion`: the suffix that completes `typed` to `row`'s URL, or nil.
    fn inline_completion(&mut self, row: &Row, typed: &str) -> Option<String> {
        let completes =
            matches!(row.kind, Kind::Navigate {} | Kind::History {} | Kind::Bookmark {});
        let last_is_space =
            typed.graphemes(true).next_back().is_some_and(|c| first_scalar(c).is_whitespace());
        if !row.inline_completable || !completes || typed.is_empty() || last_is_space {
            return None;
        }
        let lowered = lowercased(typed);
        let typed_count = count(typed);
        self.completion_forms(&row.url)
            .into_iter()
            .find(|form| has_prefix(&lowercased(form), &lowered) && count(form) > typed_count)
            .map(|form| drop_first(&form, typed_count).to_owned())
    }

    /// `OmnibarRules.isHTTPSUpgrade`: `url` is the https upgrade of scheme-less typed `text`.
    fn is_https_upgrade(&mut self, text: &str, url: &str) -> bool {
        let trimmed = trim_whitespace(text);
        if !scheme_is(url, "https") || trimmed.contains("://") {
            return false;
        }
        self.oracle.url(trimmed).as_deref() == Some(url)
    }

    // MARK: Focus

    fn focus_gained(&mut self, source: FocusSource) {
        match self.state.phase {
            Phase::Idle {} | Phase::Committing { .. } => self.begin_focus(source),
            Phase::Focused {} | Phase::Editing {} => {}
        }
    }

    /// Focus arrived: the URL all selected, or the text left behind when focus last moved away, all
    /// selected. Keyboard focus shows the full URL; a click or a programmatic focus keeps the
    /// steady-state text until the selection changes.
    fn begin_focus(&mut self, source: FocusSource) {
        let retained = self.state.retained_text.take().unwrap_or_default();
        let saved = self.state.saved_selection.take();
        self.state.popup = Popup::default();
        self.state.undo.clear();
        self.state.redo.clear();
        self.state.last_edit_kind = None;
        self.state.double_click_word = None;
        if retained.is_empty() {
            self.state.edit_has_paste = false;
            self.state.phase = Phase::Focused {};
            self.state.elided = source != (FocusSource::Keyboard {}) && self.can_elide();
            let text = self.field_text();
            self.state.edit = Edit { selection: all(&text), ..Edit::default() };
        } else {
            self.state.phase = Phase::Editing {};
            self.state.elided = false;
            // Chromium `OnFocus` restores the saved selection; a click and Cmd-L select all.
            let selection = if source == (FocusSource::Programmatic {}) {
                saved.map(|saved| clamped(saved, length(&retained)))
            } else {
                None
            };
            self.state.edit = Edit {
                selection: selection.unwrap_or_else(|| all(&retained)),
                user_text: retained,
                suppress_completion: true,
                ..Edit::default()
            };
        }
        // AppKit makes the field first responder before it forwards the press.
        if source == (FocusSource::Mouse {}) && self.state.mouse.is_none() {
            self.state.mouse = Some(Mouse {
                pressed: false,
                click_count: 0,
                button: MouseButton::Left {},
                select_all_on_release: true,
                word_at_press: None,
                dragged: false,
            });
        }
        self.effects.push(Effect::Began {});
    }

    fn focus_lost(&mut self) {
        let was_focused = self.state.has_focus();
        if self.state.keyword.is_some() {
            // The session's text means nothing without its keyword.
            self.leave_keyword(false);
            self.state.edit = Edit::default();
        }
        if self.state.is_editing() {
            // Chromium `OnBlur`: typed text that equals the permanent display text reverts to it.
            let text = self.visible_user_text();
            let display = self.display_text();
            self.state.retained_text = if text.is_empty() || swift_eq(&text, &display) {
                None
            } else {
                Some(text.clone())
            };
            self.state.saved_selection = self
                .state
                .retained_text
                .as_ref()
                .map(|_| clamped(self.state.edit.selection, length(&text)));
        }
        self.state.phase = Phase::Idle {};
        self.end_session();
        if was_focused {
            self.effects.push(Effect::Ended { reason: EndReason::Blur {} });
        }
    }

    /// Clears everything that lives only while the field has focus.
    fn end_session(&mut self) {
        self.state.edit = Edit::default();
        self.close_popup();
        self.state.elided = false;
        self.state.mouse = None;
        self.state.double_click_word = None;
        self.state.undo.clear();
        self.state.redo.clear();
        self.state.last_edit_kind = None;
    }

    // MARK: Page and commit

    fn page_url_changed(&mut self, url: Option<Url>) {
        if url == self.state.page_url {
            return;
        }
        let first = self.state.page_url.is_none();
        self.state.page_url = url.clone();
        match self.state.phase {
            // A navigation supersedes text left behind by an earlier blur; a tab's first address does not.
            Phase::Idle {} => {
                if !first {
                    self.state.retained_text = None;
                    self.state.saved_selection = None;
                }
            }
            // New permanent text while the user has not typed reverts to the display text, all selected.
            Phase::Focused {} => {
                self.state.elided = self.can_elide();
                let text = self.field_text();
                self.state.edit = Edit { selection: all(&text), ..Edit::default() };
                self.state.double_click_word = None;
            }
            // Never overwrite what the user typed; Escape reverts to the new URL.
            Phase::Editing {} => {}
            Phase::Committing { .. } => self.state.phase = Phase::Committing { display: url },
        }
    }

    /// The full-URL setting changed: a focused field that showed the elided URL shows the full one.
    fn show_full_urls_changed(&mut self, full: bool) {
        if self.state.shows_full_urls == full {
            return;
        }
        self.state.shows_full_urls = full;
        if self.state.is_focused() && self.state.elided && !self.can_elide() {
            self.state.elided = false;
            let text = self.field_text();
            self.state.edit = Edit { selection: all(&text), ..Edit::default() };
        }
    }

    fn paste_and_go(&mut self, text: &str) {
        // The view commits marked text first; never commit around the IME.
        if self.state.is_composing() {
            self.handled = false;
            return;
        }
        let line = single_line(text);
        let trimmed = trim_whitespace(&line);
        let destination = if trimmed.is_empty() { None } else { self.oracle.destination(trimmed) };
        let Some(destination) = destination else {
            self.effects.push(Effect::Beep {});
            return;
        };
        self.leave_keyword(false);
        self.commit(destination.url().clone(), Disposition::CurrentTab {});
    }

    /// Chromium `PerformDrop`: the dropped text replaces the box's text, all selected; it loads nothing.
    fn dropped(&mut self, cleaned: String) {
        if !self.state.has_focus() || self.state.is_composing() || cleaned.is_empty() {
            self.handled = false;
            return;
        }
        self.leave_keyword(false);
        self.state.phase = Phase::Editing {};
        self.state.elided = false;
        self.state.popup = Popup::default();
        self.state.edit = Edit {
            selection: all(&cleaned),
            user_text: cleaned,
            suppress_completion: true,
            ..Edit::default()
        };
        self.state.last_edit_kind = None;
        self.state.edit_has_paste = true;
        self.query();
    }

    /// Loads `url` and ends editing; the chrome returns focus to the page.
    fn commit(&mut self, url: Url, disposition: Disposition) {
        let here = disposition == (Disposition::CurrentTab {});
        if here {
            self.state.page_url = Some(url.clone());
        }
        self.state.phase = Phase::Committing { display: self.state.page_url.clone() };
        self.state.retained_text = None;
        self.state.saved_selection = None;
        self.state.edit_has_paste = false;
        self.end_session();
        self.effects.push(Effect::CancelQuery {});
        let reason =
            if here { EndReason::Commit { url } } else { EndReason::Open { url, disposition } };
        self.effects.push(Effect::Ended { reason });
    }

    /// Where Enter goes now, nil when the text resolves to nothing.
    fn commit_destination(&mut self) -> Option<Url> {
        match self.state.phase {
            Phase::Focused {} => {
                let text = self.permanent_text();
                if text.is_empty() {
                    None
                } else {
                    self.oracle.destination(&text).map(|d| d.url().clone())
                }
            }
            Phase::Editing {} => {
                let popup = &self.state.popup;
                if let Some(selected) = popup.selected
                    && popup.contains(selected)
                    && (selected > 0 || !popup.stale)
                {
                    return Some(popup.rows[selected as usize].url.clone());
                }
                let text = self.field_text();
                self.oracle.destination(&text).map(|d| d.url().clone())
            }
            Phase::Idle {} | Phase::Committing { .. } => None,
        }
    }

    // MARK: Suggestions

    /// Asks for rows for the typed text, or closes the popup when it is blank.
    fn query(&mut self) {
        if let Some(keyword) = self.state.keyword.clone() {
            return self.keyword_query(&keyword);
        }
        if trim_whitespace_and_newlines(&self.state.edit.user_text).is_empty() {
            self.close_popup();
            self.effects.push(Effect::CancelQuery {});
            return;
        }
        self.state.generation = self.state.generation.wrapping_add(1);
        self.effects.push(Effect::Query {
            generation: self.state.generation,
            text: self.state.edit.user_text.clone(),
        });
    }

    /// The visible rows no longer match the text: keep them on screen until fresh ones arrive, but
    /// Enter no longer picks them; the highlight returns to the default row unless `keep_selection`.
    fn refresh_suggestions(&mut self, keep_selection: bool) {
        let popup = &mut self.state.popup;
        if !popup.rows.is_empty() {
            popup.stale = true;
            if !keep_selection {
                popup.selected = Some(0);
                popup.hover = None;
                popup.source = HighlightSource::Keyboard {};
            }
        }
        self.query();
    }

    fn close_popup(&mut self) {
        self.state.popup = Popup::default();
    }

    // MARK: Editing

    fn field_changed(&mut self, field: Field, kind: Option<EditKind>) {
        let shown = self.field_text();
        let text_changed = !swift_eq(&field.text, &shown);
        let unchanged = !text_changed
            && field.selection == self.state.edit.selection
            && field.marked == self.state.edit.marked;
        if unchanged && self.state.has_focus() {
            return;
        }
        if !self.state.has_focus() {
            // The field editor outlived editing: only a real edit starts editing again.
            if !text_changed || kind.is_none() {
                return;
            }
            self.begin_focus(FocusSource::Programmatic {});
        }
        // A selection report never changes the text: AppKit reloaded the field editor (cx-d0d.87).
        if text_changed && kind.is_none() && field.marked.is_none() && !self.state.is_composing() {
            return;
        }
        let shown = self.field_text();
        if !swift_eq(&field.text, &shown)
            || kind.is_some()
            || field.marked != self.state.edit.marked && field.marked.is_some()
        {
            self.edit(field, kind.unwrap_or(EditKind::Insert {}));
        } else {
            self.selection_changed(&field);
        }
    }

    fn edit(&mut self, field: Field, kind: EditKind) {
        let was_composing = self.state.is_composing();
        // An edit is user input: nothing left to unelide or remember.
        if self.state.mouse.as_ref().is_some_and(|mouse| !mouse.pressed) {
            self.state.mouse = None;
        }
        self.state.double_click_word = None;
        self.edit_text(field, kind, was_composing);
        self.state.elided = false;
    }

    fn edit_text(&mut self, field: Field, kind: EditKind, was_composing: bool) {
        if let Some(marked) = field.marked {
            // IME composition: record it, never complete, never write.
            if !was_composing {
                self.push_undo();
            }
            self.state.last_edit_kind = None;
            self.state.phase = Phase::Editing {};
            let length = length(&field.text);
            self.state.edit = Edit {
                selection: clamped(field.selection, length),
                marked: Some(clamped(marked, length)),
                user_text: field.text,
                suppress_completion: true,
                ..Edit::default()
            };
            self.refresh_suggestions(false);
            return;
        }
        let paste = kind == (EditKind::Paste {});
        let text = if paste { single_line(&field.text) } else { field.text };
        if !was_composing && (Some(kind) != self.state.last_edit_kind || paste) {
            self.push_undo();
        }
        self.state.last_edit_kind = if paste { None } else { Some(kind) };
        let previous =
            format!("{}{}", self.state.edit.user_text, self.state.edit.inline_completion);
        let had_completion =
            !self.state.edit.inline_completion.is_empty() && self.state.is_editing();
        let selection = clamped(field.selection, length(&text));
        let at_end = selection == caret_at_end(&text);
        self.state.phase = Phase::Editing {};
        self.state.edit = Edit {
            user_text: text.clone(),
            selection,
            suppress_completion: kind != (EditKind::Insert {}) || !at_end,
            ..Edit::default()
        };
        if paste {
            self.state.edit_has_paste = true;
        } else if text.is_empty() {
            self.state.edit_has_paste = false;
        }
        // Typing the next characters of a shown completion keeps the rest of it on screen.
        let typed = count(&text);
        if had_completion
            && kind == (EditKind::Insert {})
            && at_end
            && !was_composing
            && count(&previous) > typed
            && has_prefix(&lowercased(&previous), &lowercased(&text))
        {
            self.state.edit.inline_completion = drop_first(&previous, typed).to_owned();
            self.state.edit.selection = self.state.completion_range();
        }
        if self.start_keyword_if_typed(&text, kind) {
            return;
        }
        self.refresh_suggestions(false);
    }

    /// Pushes the text as it is now onto the undo stack.
    fn push_undo(&mut self) {
        if !self.state.has_focus() {
            return;
        }
        let entry = self.current_undo_entry();
        if !self.state.undo.last().is_some_and(|last| last.same(&entry)) {
            self.state.undo.push(entry);
        }
        if self.state.undo.len() > UNDO_LIMIT {
            self.state.undo.remove(0);
        }
        self.state.redo.clear();
    }

    fn current_undo_entry(&mut self) -> UndoEntry {
        let untouched = self.state.is_focused();
        let text = if untouched { self.field_text() } else { self.visible_user_text() };
        UndoEntry { selection: clamped(self.state.edit.selection, length(&text)), text, untouched }
    }

    fn selection_changed(&mut self, field: &Field) {
        if field.selection == self.state.edit.selection && field.marked == self.state.edit.marked {
            return;
        }
        self.state.last_edit_kind = None;
        if self.state.is_focused() {
            let text = self.field_text();
            self.state.edit.selection = clamped(field.selection, length(&text));
            self.state.edit.marked = None;
            // A keystroke or caret move unelides; a press defers it to the release.
            if self.state.mouse.is_none() {
                self.unelide(Unelision::Other);
            }
            return;
        }
        let composition_ended = self.state.is_composing() && field.marked.is_none();
        self.state.edit.marked = field.marked;
        let mut requery = composition_ended;
        if self.state.popup.arrowed().is_some() {
            // Moving the caret in an arrowed row's text makes it the typed text.
            self.state.edit.user_text = self.field_text();
            self.state.edit.inline_completion.clear();
            self.state.edit.suppress_completion = true;
            requery = true;
        } else if !self.state.edit.inline_completion.is_empty()
            && field.selection != self.state.completion_range()
        {
            // Any caret move accepts the inline completion as typed text.
            let completion = std::mem::take(&mut self.state.edit.inline_completion);
            self.state.edit.user_text.push_str(&completion);
            self.state.edit.suppress_completion = true;
        }
        let text = self.field_text();
        self.state.edit.selection = clamped(field.selection, length(&text));
        if composition_ended {
            self.state.edit.suppress_completion = self.state.edit.selection != caret_at_end(&text);
        }
        if requery {
            self.refresh_suggestions(false);
        }
    }

    fn undo(&mut self, is_redo: bool) {
        if !self.state.has_focus() || self.state.is_composing() {
            self.handled = false;
            return;
        }
        let popped = if is_redo { self.state.redo.pop() } else { self.state.undo.pop() };
        let Some(entry) = popped else { return };
        let current = self.current_undo_entry();
        if is_redo {
            self.state.undo.push(current);
        } else {
            self.state.redo.push(current);
        }
        self.state.last_edit_kind = None;
        if entry.untouched {
            self.state.phase = Phase::Focused {};
            self.state.elided = self.can_elide() && swift_eq(&entry.text, &self.display_text());
            let text = self.field_text();
            self.state.edit =
                Edit { selection: clamped(entry.selection, length(&text)), ..Edit::default() };
            self.close_popup();
            self.effects.push(Effect::CancelQuery {});
        } else {
            self.state.phase = Phase::Editing {};
            self.state.edit = Edit {
                selection: clamped(entry.selection, length(&entry.text)),
                user_text: entry.text,
                suppress_completion: true,
                ..Edit::default()
            };
            self.refresh_suggestions(false);
        }
    }

    // MARK: Mouse in the field

    /// `OnMousePressed`: a press that focuses the field selects all on release; a right press selects
    /// all at once, because the macOS context menu opens on the press.
    fn field_mouse_down(&mut self, clicks: i64, button: MouseButton, word: Option<Range>) {
        // The field and then its field editor report the same press.
        if self.state.mouse.as_ref().is_some_and(|mouse| mouse.pressed) {
            return;
        }
        let focusing = !self.state.has_focus() || self.state.mouse.is_some();
        if clicks == 1 {
            self.state.double_click_word = None;
        }
        let mut mouse = Mouse {
            pressed: true,
            click_count: clicks,
            button,
            select_all_on_release: focusing,
            word_at_press: None,
            dragged: false,
        };
        if !focusing
            && button == (MouseButton::Left {})
            && clicks == 1
            && self.state.is_focused()
            && self.state.elided
            && self.is_all_selected()
        {
            mouse.word_at_press = word;
        }
        self.state.mouse = Some(mouse);
        if button == (MouseButton::Right {})
            && focusing
            && self.state.has_focus()
            && !self.state.is_composing()
        {
            self.accept_shown_text();
            let text = self.field_text();
            self.state.edit.selection = all(&text);
        }
    }

    /// `OnMouseReleased`: select all after a focusing click that did not drag; otherwise show the full
    /// URL, keeping what the click or drag selected.
    fn field_mouse_up(&mut self) {
        let Some(mouse) = self.state.mouse.take() else { return };
        if !self.state.has_focus() || self.state.is_composing() {
            return;
        }
        if mouse.select_all_on_release && (!mouse.dragged || self.state.edit.selection.1 == 0) {
            self.accept_shown_text();
            let text = self.field_text();
            self.state.edit.selection = all(&text);
            return;
        }
        if self.state.is_focused() && self.state.elided {
            // A double-click unelides at its press; a single click or drag at its release.
            let gesture =
                if mouse.click_count >= 2 { Unelision::Other } else { Unelision::MouseRelease };
            let offset = self.unelide(gesture);
            if let Some(offset) = offset
                && mouse.click_count == 1
                && let Some(word) = mouse.word_at_press
            {
                self.state.double_click_word = Some((word.0.saturating_add(offset), word.1));
            }
        } else if mouse.click_count == 2
            && let Some(word) = self.state.double_click_word
        {
            // crbug.com/40693090: the second press landed in the shifted text.
            let text = self.field_text();
            self.state.edit.selection = clamped(word, length(&text));
            self.state.double_click_word = None;
        }
    }

    // MARK: Selection keys

    /// Cmd-A: the field editor's select-all. Select-all never unelides.
    fn select_all(&mut self) {
        if !self.state.has_focus() || self.state.is_composing() {
            self.handled = false;
            return;
        }
        self.accept_shown_text();
        let text = self.field_text();
        self.state.edit.selection = all(&text);
        self.state.last_edit_kind = None;
    }

    /// Cmd-L while focused: leaves a keyword session, unelides and selects all.
    fn focus_location(&mut self) {
        if !self.state.has_focus() || self.state.is_composing() {
            self.handled = false;
            return;
        }
        self.leave_keyword(true);
        self.state.elided = false;
        self.accept_shown_text();
        let text = self.field_text();
        self.state.edit.selection = all(&text);
        self.state.last_edit_kind = None;
    }

    /// Home: unelide even from select-all and go to the start of the full URL; with nothing to
    /// unelide the field editor handles it.
    fn home(&mut self, extend: bool) {
        if !self.state.has_focus()
            || self.state.is_composing()
            || self.unelide(Unelision::Home).is_none()
        {
            self.handled = false;
            return;
        }
        self.state.edit.selection =
            if extend { (0, upper_bound(self.state.edit.selection)) } else { (0, 0) };
    }

    /// `UnapplySteadyStateElisions`: shows the full URL and maps the selection into it. Returns the
    /// offset of the elided text inside the full URL, or nil when nothing changed.
    fn unelide(&mut self, gesture: Unelision) -> Option<i64> {
        if !self.state.is_focused() || !self.state.elided {
            return None;
        }
        let shown = self.field_text();
        let selection = clamped(self.state.edit.selection, length(&shown));
        // "If everything is selected, the user likely does not intend to edit the URL."
        if self.is_all_selected() && gesture != Unelision::Home {
            return None;
        }
        self.state.elided = false;
        let full = self.permanent_text();
        let full_units: Vec<u16> = full.encode_utf16().collect();
        let full_length = full_units.len() as i64;
        let shown_units: Vec<u16> = shown.encode_utf16().collect();
        let mut found = utf16_find(&full_units, &shown_units);
        // "https://foobar" elides to "foobar/"; search without the slash.
        if found.is_none() && has_suffix(&shown, "/") {
            let trimmed: Vec<u16> = drop_last(&shown).encode_utf16().collect();
            found = utf16_find(&full_units, &trimmed);
        }
        let Some(offset) = found else {
            self.state.edit.selection = clamped(selection, full_length);
            return Some(0);
        };
        let mut start = selection.0;
        let mut end = upper_bound(selection);
        let selected = utf16_substring(&shown, selection);
        if selection.1 > 0
            && gesture == Unelision::MouseRelease
            && !self.classifies_as_search(&selected)
        {
            // A URL-like drag from the start keeps the scheme in the selection.
            if start != 0 {
                start += offset;
            }
            if end != 0 {
                end += offset;
            }
        } else {
            start += offset;
            end += offset;
        }
        self.state.edit.selection = clamped((start, end - start), full_length);
        Some(offset)
    }

    /// Chromium `IsSelectAll`.
    fn is_all_selected(&mut self) -> bool {
        let text = self.field_text();
        !text.is_empty() && clamped(self.state.edit.selection, length(&text)) == all(&text)
    }

    fn classifies_as_search(&mut self, text: &str) -> bool {
        matches!(self.oracle.destination(text), Some(Destination::Search { .. }))
    }

    /// Turns an inline completion or an arrowed row's text into typed text.
    fn accept_shown_text(&mut self) {
        if !self.state.is_editing() {
            return;
        }
        if self.state.popup.arrowed().is_some() {
            self.state.edit.user_text = self.field_text();
            self.state.edit.inline_completion.clear();
            self.state.edit.suppress_completion = true;
            self.refresh_suggestions(false);
        } else if !self.state.edit.inline_completion.is_empty() {
            let completion = std::mem::take(&mut self.state.edit.inline_completion);
            self.state.edit.user_text.push_str(&completion);
            self.state.edit.suppress_completion = true;
        }
    }

    // MARK: Rows

    /// The row Enter takes now: the keyboard selection, unless it is the default row of rows made for
    /// older text.
    fn chosen_row(&self) -> Option<Row> {
        let popup = &self.state.popup;
        let selected = popup.selected?;
        (self.state.is_editing() && popup.contains(selected) && (selected > 0 || !popup.stale))
            .then(|| popup.rows[selected as usize].clone())
    }

    /// The URL Enter loads when it is the typed text itself, else nil.
    fn typed_destination(&mut self) -> Option<Url> {
        if !self.state.is_editing() {
            return None;
        }
        if let Some(row) = self.chosen_row() {
            let typed =
                matches!(row.kind, Kind::Navigate {} | Kind::History {} | Kind::Bookmark {});
            return (self.state.popup.selected == Some(0) && typed).then_some(row.url);
        }
        let text = self.field_text();
        match self.oracle.destination(&text) {
            Some(Destination::Url { url }) => Some(url),
            _ => None,
        }
    }

    /// Where Enter goes when the typed text has a top-level-domain typo: only for the default row of
    /// text the user typed.
    fn typo_fixed_destination(&mut self) -> Option<TypoFix> {
        let state = &self.state;
        if !state.is_editing()
            || state.keyword.is_some()
            || state.edit_has_paste
            || !state.edit.inline_completion.is_empty()
        {
            return None;
        }
        if let Some(row) = self.chosen_row()
            && (self.state.popup.selected != Some(0)
                || !matches!(row.kind, Kind::Navigate {} | Kind::Search {}))
        {
            return None;
        }
        let text = self.state.edit.user_text.clone();
        self.oracle.typo_fixed(&text)
    }

    /// Phase B rows of the current query join the card by the merge rule.
    fn more_suggestions_arrived(&mut self, rows: &[Row], generation: u64, capacity: i64) {
        let state = &self.state;
        if generation != state.generation
            || !state.is_editing()
            || state.keyword.is_some()
            || state.popup.rows.is_empty()
            || state.popup.stale
        {
            return;
        }
        let highlight =
            state.popup.highlighted().unwrap_or(0).max(state.popup.selected.unwrap_or(0));
        let visible = state.popup.rows.clone();
        self.state.popup.rows = self.oracle.merge(&visible, highlight, rows, capacity);
    }

    /// Enter or a click on a Switch to Tab row reveals that tab; Shift loads the page here instead,
    /// and the other new-tab chords open it as any row does.
    fn switch_to_tab(&mut self, row: Row, key: String, disposition: Disposition) {
        match disposition {
            Disposition::CurrentTab {} => {
                self.leave_keyword(false);
                self.state.phase = Phase::Idle {};
                self.state.retained_text = None;
                self.end_session();
                self.effects.push(Effect::CancelQuery {});
                self.effects.push(Effect::Ended { reason: EndReason::SwitchToTab { key } });
            }
            Disposition::NewWindow {} => self.commit(row.url, Disposition::CurrentTab {}),
            Disposition::NewBackgroundTab {} | Disposition::NewForegroundTab {} => {
                self.commit(row.url, disposition)
            }
        }
    }

    // MARK: Keys

    fn key(&mut self, key: Key) {
        // A focus from a click whose press never came: keys end it.
        if self.state.mouse.as_ref().is_some_and(|mouse| !mouse.pressed) {
            self.state.mouse = None;
        }
        match key {
            Key::Up {} => self.move_highlight(-1, true),
            Key::Down {} => self.move_highlight(1, true),
            Key::Tab {} => {
                if !self.start_keyword_on_tab() {
                    self.move_highlight(1, false);
                }
            }
            Key::BackTab {} => self.move_highlight(-1, false),
            Key::Enter { disposition } => self.enter(disposition),
            Key::EnterAddingTld { disposition } => self.enter_adding_tld(disposition),
            Key::Escape {} => self.escape(),
            Key::SelectAll {} => self.select_all(),
            Key::FocusLocation {} => self.focus_location(),
            Key::Home { extend } => self.home(extend),
            Key::DeleteSuggestion {} => self.delete_suggestion(),
            Key::Undo {} => self.undo(false),
            Key::Redo {} => self.undo(true),
            Key::BackspaceAtStart {} => self.backspace_at_start(),
            Key::SearchWithDefaultEngine {} => self.search_with_default_engine(),
        }
    }

    /// Up/Down cycle through the rows, wrapping; Tab/Shift-Tab past either end are not handled.
    fn move_highlight(&mut self, delta: i64, wraps: bool) {
        if !self.state.is_popup_open() || self.state.is_composing() {
            self.handled = false;
            return;
        }
        let count = self.state.popup.rows.len() as i64;
        let next = self.state.popup.highlighted().unwrap_or(0) + delta;
        if wraps {
            self.select(((next % count) + count) % count);
            return;
        }
        if !self.state.popup.contains(next) {
            self.handled = false;
            return;
        }
        self.select(next);
    }

    /// The keyboard highlight moves to `row`; the field shows its text.
    fn select(&mut self, row: i64) {
        let popup = &mut self.state.popup;
        popup.selected = Some(row);
        popup.hover = None;
        popup.source = HighlightSource::Keyboard {};
        self.state.last_edit_kind = None;
        self.state.edit.selection = if row > 0 {
            caret_at_end(&self.field_text())
        } else if self.state.edit.inline_completion.is_empty() {
            caret_at_end(&self.state.edit.user_text)
        } else {
            self.state.completion_range()
        };
    }

    fn enter(&mut self, disposition: Disposition) {
        if !self.state.has_focus() || self.state.is_composing() {
            // No focus: the field editor outlived editing; IME: the input method commits.
            self.handled = false;
            return;
        }
        if self.state.keyword.is_some() {
            let text = self.visible_user_text();
            return self.commit_keyword(&text, disposition);
        }
        if let Some(row) = self.chosen_row()
            && row.kind == (Kind::SwitchToTab {})
            && let Some(key) = row.tab_key.clone()
        {
            return self.switch_to_tab(row, key, disposition);
        }
        if let Some(row) = self.chosen_row()
            && row.kind == (Kind::Answer {})
        {
            self.effects.push(Effect::CopyAnswer { text: row.content.unwrap_or(row.title) });
            return;
        }
        if let Some(fixed) = self.typo_fixed_destination() {
            self.effects.push(Effect::HostTypoFixed { typed_host: fixed.typed_host });
            self.effects.push(Effect::TypedNavigation { url: fixed.url.clone() });
            self.note_https_upgrade(&fixed.url, disposition);
            return self.commit(fixed.url, disposition);
        }
        let Some(destination) = self.commit_destination() else {
            self.effects.push(Effect::Beep {});
            return;
        };
        if let Some(typed) = self.typed_destination()
            && typed == destination
        {
            self.effects.push(Effect::TypedNavigation { url: typed.clone() });
            let text = self.field_text();
            if self.is_https_upgrade(&text, &typed) {
                self.note_https_upgrade(&typed, disposition);
            }
        }
        self.commit(destination, disposition);
    }

    /// A typed https upgrade loading in this tab may fall back to http.
    fn note_https_upgrade(&mut self, url: &str, disposition: Disposition) {
        if disposition == (Disposition::CurrentTab {}) && scheme_is(url, "https") {
            self.effects.push(Effect::TypedHttpsUpgrade { url: url.to_owned() });
        }
    }

    /// Control-Enter: the typed host without a dot gets `www.` and `.com`, keeping its path. Anything
    /// else, an arrowed row or a keyword session commits as Enter does.
    fn enter_adding_tld(&mut self, disposition: Disposition) {
        if !self.state.has_focus() || self.state.is_composing() {
            self.handled = false;
            return;
        }
        let arrowed = self.state.popup.selected.unwrap_or(0) > 0;
        let url = if self.state.keyword.is_none() && self.state.is_editing() && !arrowed {
            desired_tld_text(&self.state.edit.user_text).and_then(|text| self.oracle.url(&text))
        } else {
            None
        };
        let Some(url) = url else { return self.enter(disposition) };
        self.effects.push(Effect::TypedNavigation { url: url.clone() });
        self.note_https_upgrade(&url, disposition);
        self.commit(url, disposition);
    }

    /// Chromium `OnEscapeKeyPressed`, one step per press: an arrowed row reverts to the typed text;
    /// else an open card closes; else the text reverts to the page URL, and when the user had not
    /// typed, focus returns to the page in the same press.
    fn escape(&mut self) {
        if !self.state.has_focus() || self.state.is_composing() {
            self.handled = false;
            return;
        }
        if self.state.is_editing() && self.state.popup.arrowed().is_some() {
            self.select(0);
            return;
        }
        if self.state.is_popup_open() {
            self.close_popup();
            // Results of the query in flight must not reopen the card.
            self.state.generation = self.state.generation.wrapping_add(1);
            self.effects.push(Effect::CancelQuery {});
            return;
        }
        self.leave_keyword(false);
        let was_editing = self.state.is_editing();
        if was_editing {
            self.push_undo();
        }
        self.state.edit_has_paste = false;
        self.state.phase = Phase::Focused {};
        self.state.elided = self.can_elide();
        let text = self.field_text();
        self.state.edit = Edit { selection: all(&text), ..Edit::default() };
        self.state.last_edit_kind = None;
        self.close_popup();
        self.effects.push(Effect::CancelQuery {});
        if !was_editing {
            self.state.phase = Phase::Idle {};
            self.end_session();
            self.effects.push(Effect::Ended { reason: EndReason::Cancel {} });
        }
    }

    /// Shift-Delete: `TryDeletingPopupLine` on the keyboard-selected history row.
    fn delete_suggestion(&mut self) {
        let popup = &self.state.popup;
        let line = popup.selected.filter(|line| popup.contains(*line));
        let Some(line) = line.filter(|line| {
            self.state.is_popup_open()
                && !self.state.is_composing()
                && popup.rows[*line as usize].kind == (Kind::History {})
        }) else {
            self.handled = false;
            return;
        };
        let url = self.state.popup.rows.remove(line as usize).url;
        // The query in flight may still return the deleted row.
        self.state.generation = self.state.generation.wrapping_add(1);
        self.effects.push(Effect::CancelQuery {});
        self.effects.push(Effect::DeleteSuggestion { url });
        if line == 0 {
            self.state.edit.inline_completion.clear();
        }
        if self.state.popup.rows.is_empty() {
            self.close_popup();
            self.state.edit.selection = caret_at_end(&self.state.edit.user_text);
            return;
        }
        self.select(line.min(self.state.popup.rows.len() as i64 - 1));
    }

    // MARK: Results

    fn suggestions_arrived(&mut self, rows: Vec<Row>, generation: u64) {
        // Only the latest query counts.
        if generation != self.state.generation || !self.state.is_editing() {
            return;
        }
        if let Some(selected) = self.state.popup.arrowed() {
            // The user is arrowing through rows: keep their row, or the rows they look at when it is gone.
            let chosen = &self.state.popup.rows[selected].url;
            if let Some(index) = rows.iter().position(|row| &row.url == chosen)
                && index > 0
            {
                self.state.popup.rows = rows;
                self.state.popup.selected = Some(index as i64);
                self.state.popup.stale = false;
            }
            return;
        }
        let mut rows = rows;
        let text = self.state.edit.user_text.clone();
        let edit = &self.state.edit;
        let at_end = edit.selection == caret_at_end(&text)
            || (!edit.inline_completion.is_empty()
                && edit.selection == self.state.completion_range());
        let may_complete = !self.state.is_composing() && !edit.suppress_completion && at_end;
        self.state.edit.inline_completion.clear();
        if may_complete {
            let mut completed = None;
            for (index, row) in rows.iter().enumerate() {
                if let Some(completion) = self.inline_completion(row, &text) {
                    completed = Some((index, completion));
                    break;
                }
            }
            if let Some((index, completion)) = completed {
                // The completed row becomes the default match.
                let row = rows.remove(index);
                rows.insert(0, row);
                self.state.edit.inline_completion = completion;
                self.state.edit.selection = self.state.completion_range();
            } else {
                self.state.edit.selection = caret_at_end(&text);
            }
        }
        if rows.is_empty() {
            self.close_popup();
            return;
        }
        let popup = &mut self.state.popup;
        let was_open = !popup.rows.is_empty();
        popup.rows = rows;
        popup.selected = Some(0);
        popup.hover = None;
        popup.source = HighlightSource::Keyboard {};
        popup.stale = false;
        if !was_open {
            popup.pointer = None;
        }
    }

    // MARK: Mouse over rows

    /// Hover highlights a row only after the pointer actually moved.
    fn row_hover(&mut self, row: Option<i64>, pointer: Point) {
        if !self.state.is_popup_open() || self.state.popup.pointer == Some(pointer) {
            return;
        }
        let popup = &mut self.state.popup;
        let first = popup.pointer.is_none();
        popup.pointer = Some(pointer);
        if first {
            return;
        }
        // The card reports no row only once the pointer leaves it.
        match row.filter(|row| popup.contains(*row)) {
            Some(row) => {
                popup.hover = Some(row);
                popup.source = HighlightSource::Mouse {};
            }
            None => popup.hover = None,
        }
    }

    fn row_click(&mut self, row: i64, disposition: Disposition) {
        // The view commits marked text first; never commit around the IME.
        if !self.state.is_popup_open()
            || !self.state.popup.contains(row)
            || self.state.is_composing()
        {
            self.handled = false;
            return;
        }
        let chosen = self.state.popup.rows[row as usize].clone();
        if self.state.keyword.is_some() {
            let text = self.fill_text(&chosen);
            return self.commit_keyword(&text, disposition);
        }
        if chosen.kind == (Kind::SwitchToTab {})
            && let Some(key) = chosen.tab_key.clone()
        {
            return self.switch_to_tab(chosen, key, disposition);
        }
        if chosen.kind == (Kind::Answer {}) {
            self.effects.push(Effect::CopyAnswer { text: chosen.content.unwrap_or(chosen.title) });
            return;
        }
        self.commit(chosen.url, disposition);
    }

    // MARK: Keyword sessions

    /// Starts a session when an insert made the text "<keyword> ...". True when it did.
    fn start_keyword_if_typed(&mut self, text: &str, kind: EditKind) -> bool {
        if self.state.keyword.is_some()
            || kind != (EditKind::Insert {})
            || self.state.is_composing()
            || self.state.edit.selection != caret_at_end(text)
        {
            return false;
        }
        let Some((keyword, rest)) = keyword_match(text, &self.oracle.request.keywords) else {
            return false;
        };
        self.start_keyword(keyword.clone(), rest, KeywordEntry::Space {});
        true
    }

    /// Tab after the exact keyword ("Press Tab to search").
    fn start_keyword_on_tab(&mut self) -> bool {
        if self.state.keyword.is_some()
            || !self.state.is_editing()
            || self.state.is_composing()
            || self.state.popup.selected.unwrap_or(0) != 0
        {
            return false;
        }
        let request = self.oracle.request;
        let keywords: Vec<&Keyword> = request.keywords.iter().collect();
        let mut keyword = keyword_exact(&self.state.edit.user_text, &keywords);
        if keyword.is_none() {
            // A search engine's site its inline completion shows (`youtu` + `be.com`).
            let engines: Vec<&Keyword> =
                request.keywords.iter().filter(|k| k.search_engine.is_some()).collect();
            let text = self.field_text();
            keyword = keyword_exact(&text, &engines);
        }
        let Some(keyword) = keyword else { return false };
        self.start_keyword(keyword.clone(), String::new(), KeywordEntry::Tab {});
        true
    }

    fn start_keyword(&mut self, keyword: Keyword, text: String, entry: KeywordEntry) {
        let started = keyword.search_engine.is_none().then(|| keyword.extension_id.clone());
        self.state.keyword = Some(keyword);
        self.state.keyword_entry = entry;
        self.state.phase = Phase::Editing {};
        self.state.elided = false;
        self.state.edit = Edit {
            selection: caret_at_end(&text),
            user_text: text,
            suppress_completion: true,
            ..Edit::default()
        };
        self.state.undo.clear();
        self.state.redo.clear();
        self.state.last_edit_kind = None;
        self.close_popup();
        if let Some(extension_id) = started {
            self.effects.push(Effect::KeywordStarted { extension_id });
        }
        self.query();
    }

    /// Ends the session without Enter. `restore_text` puts back what Chromium's `ClearKeyword` does:
    /// the keyword alone right after a Tab entry with nothing typed; nothing after a shortcut entry;
    /// else the keyword and a space.
    fn leave_keyword(&mut self, restore_text: bool) {
        let Some(keyword) = self.state.keyword.take() else { return };
        if keyword.search_engine.is_none() {
            self.effects.push(Effect::KeywordEnded { extension_id: keyword.extension_id.clone() });
        }
        self.close_popup();
        self.state.generation = self.state.generation.wrapping_add(1);
        self.effects.push(Effect::CancelQuery {});
        if !restore_text {
            return;
        }
        let prefix_text = match self.state.keyword_entry {
            KeywordEntry::Tab {} if self.state.edit.user_text.is_empty() => keyword.keyword,
            KeywordEntry::Shortcut {} => String::new(),
            KeywordEntry::Tab {} | KeywordEntry::Space {} => format!("{} ", keyword.keyword),
        };
        let text = format!("{prefix_text}{}", self.state.edit.user_text);
        self.state.edit = Edit {
            user_text: text,
            selection: (length(&prefix_text), 0),
            suppress_completion: true,
            ..Edit::default()
        };
        self.query();
    }

    /// Opt-Cmd-F: an empty session of the default search engine.
    fn search_with_default_engine(&mut self) {
        if !self.state.has_focus() || self.state.is_composing() {
            self.handled = false;
            return;
        }
        let keyword = self.oracle.request.default_keyword.clone();
        if self.state.keyword.as_ref() == Some(&keyword) && self.state.edit.user_text.is_empty() {
            return;
        }
        self.leave_keyword(false);
        self.start_keyword(keyword, String::new(), KeywordEntry::Shortcut {});
    }

    /// Backspace at the start of a session's text leaves the session.
    fn backspace_at_start(&mut self) {
        if self.state.keyword.is_none()
            || !self.state.has_focus()
            || self.state.is_composing()
            || self.state.edit.selection != (0, 0)
        {
            self.handled = false;
            return;
        }
        self.leave_keyword(true);
    }

    /// The session's text changed: the extension gets it (also when empty).
    fn keyword_query(&mut self, keyword: &Keyword) {
        self.state.generation = self.state.generation.wrapping_add(1);
        // A search engine session has no rows: Enter searches with the engine.
        if keyword.search_engine.is_some() {
            self.close_popup();
            self.effects.push(Effect::CancelQuery {});
            return;
        }
        self.effects.push(Effect::KeywordInput {
            extension_id: keyword.extension_id.clone(),
            text: self.state.edit.user_text.clone(),
            generation: self.state.generation,
        });
    }

    /// Enter or a row click in a session: the extension gets `text`.
    fn commit_keyword(&mut self, text: &str, disposition: Disposition) {
        let Some(keyword) = self.state.keyword.clone() else { return };
        if let Some(engine) = &keyword.search_engine {
            // Enter in a search engine session searches there; with no text it opens the engine's site.
            self.state.keyword = None;
            let query = trim_whitespace(text);
            match self.oracle.keyword_url(engine, query) {
                Some(url) => self.commit(url, disposition),
                None => {
                    self.state.keyword = Some(keyword);
                    self.effects.push(Effect::Beep {});
                }
            }
            return;
        }
        self.state.keyword = None;
        self.state.phase = Phase::Committing { display: self.state.page_url.clone() };
        self.state.retained_text = None;
        self.end_session();
        self.effects.push(Effect::CancelQuery {});
        self.effects.push(Effect::Ended {
            reason: EndReason::Keyword {
                extension_id: keyword.extension_id,
                text: text.to_owned(),
                disposition,
            },
        });
    }
}
