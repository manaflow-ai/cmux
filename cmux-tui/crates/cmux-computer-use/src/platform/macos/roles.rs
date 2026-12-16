//! AX roles, actions <-> names (`AXShowMenu` -> `show_menu`); geometry.
//! Pure.

use crate::desktop::{Point, Rect};

/// `AXFooBar` -> `foo_bar`; no-`AX` names too.
pub fn snake(ax: &str) -> String {
    let name = ax.strip_prefix("AX").unwrap_or(ax);
    let mut out = String::with_capacity(name.len() + 4);
    let chars: Vec<char> = name.chars().collect();
    for (i, c) in chars.iter().enumerate() {
        if c.is_ascii_uppercase() {
            let prev_lower =
                i > 0 && (chars[i - 1].is_ascii_lowercase() || chars[i - 1].is_ascii_digit());
            let next_lower = chars.get(i + 1).is_some_and(char::is_ascii_lowercase);
            let prev_upper = i > 0 && chars[i - 1].is_ascii_uppercase();
            if i > 0 && (prev_lower || (prev_upper && next_lower)) && !out.ends_with('_') {
                out.push('_');
            }
            out.push(c.to_ascii_lowercase());
        } else if c.is_alphanumeric() {
            out.push(*c);
        } else if !out.is_empty() && !out.ends_with('_') {
            out.push('_');
        }
    }
    while out.ends_with('_') {
        out.pop();
    }
    out
}

/// `foo_bar` -> `AXFooBar`.
pub fn pascal_ax(plain: &str) -> String {
    let mut out = String::from("AX");
    for part in plain.split('_').filter(|p| !p.is_empty()) {
        let mut chars = part.chars();
        if let Some(first) = chars.next() {
            out.push(first.to_ascii_uppercase());
            out.extend(chars);
        }
    }
    out
}

/// Subroles more telling than their role.
const MEANINGFUL_SUBROLES: &[&str] = &[
    "AXSecureTextField",
    "AXSearchField",
    "AXCloseButton",
    "AXMinimizeButton",
    "AXZoomButton",
    "AXFullScreenButton",
    "AXToolbarButton",
    "AXTabButton",
    "AXSwitch",
    "AXToggle",
    "AXDialog",
    "AXSystemDialog",
    "AXFloatingWindow",
    "AXOutlineRow",
    "AXTableRow",
    "AXSortButton",
    "AXIncrementArrow",
    "AXDecrementArrow",
    "AXTextAttachment",
    "AXTextLink",
];

/// The plain role of an element.
pub fn role_name(role: &str, subrole: Option<&str>) -> String {
    if let Some(sub) = subrole.filter(|s| MEANINGFUL_SUBROLES.contains(s)) {
        return snake(sub);
    }
    match role {
        "" => "unknown".into(),
        "AXIncrementor" => "stepper".into(),
        "AXProgressIndicator" | "AXBusyIndicator" => "progress".into(),
        "AXStaticText" => "text".into(),
        "AXPopUpButton" => "popup_button".into(),
        "AXCheckBox" => "checkbox".into(),
        "AXRadioButton" => "radio".into(),
        other => snake(other),
    }
}

/// Roles whose value is text the person edits.
pub fn is_text_input(role: &str) -> bool {
    matches!(role, "AXTextField" | "AXTextArea" | "AXComboBox" | "AXSearchField")
}

/// Whether a press must change the value (checkbox, radio, switch,
/// disclosure, stepper, slider); buttons, menus, custom actions may not.
pub fn press_shows_value(role: &str, subrole: Option<&str>, action: &str) -> bool {
    let value_role = matches!(
        role,
        "AXCheckBox" | "AXRadioButton" | "AXDisclosureTriangle" | "AXIncrementor" | "AXSlider"
    ) || subrole == Some("AXSwitch");
    value_role && matches!(action, "AXPress" | "AXIncrement" | "AXDecrement")
}

/// The digit `title` is, when it is exactly one ASCII digit.
pub fn single_digit(title: &str) -> Option<char> {
    let mut chars = title.trim().chars();
    match (chars.next(), chars.next()) {
        (Some(c), None) if c.is_ascii_digit() => Some(c),
        _ => None,
    }
}

/// A radio button already on (1) stays on.
pub fn press_already_done(role: &str, action: &str, before: &str) -> bool {
    role == "AXRadioButton" && action == "AXPress" && before.trim() == "1"
}

/// Whether a click may place the caret via AX: not if `blocked`, not in a
/// row (it selects the row), not in the person's app (moves their caret).
pub fn caret_click_allowed(blocked: bool, in_row: bool, persons_app: bool) -> bool {
    !blocked && !in_row && !persons_app
}

/// Square slider: circular, value by angle.
pub fn looks_circular(frame: &Rect) -> bool {
    let ratio = frame.width / frame.height;
    (0.8..=1.25).contains(&ratio)
}

/// Slider match: 2% of range (tick marks snap).
pub fn slider_tolerance(min: f64, max: f64) -> f64 {
    ((max - min) * 0.02).max(f64::EPSILON)
}

/// How typed text reaches a text element in the background.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InsertRoute {
    /// Insert through accessibility (AXSelectedText), never followed by keys.
    Ax,
    /// Gated posted keys, read back: web ignores AX writes.
    Keys,
}

/// [`InsertRoute`]: keys for web or browser.
pub fn insert_route(in_web_content: bool, browser_app: bool) -> InsertRoute {
    if in_web_content || browser_app { InsertRoute::Keys } else { InsertRoute::Ax }
}

/// Id prefixes (any case); fields ignore AX writes.
pub const BROWSERS: &[&str] = &[
    "com.apple.Safari",
    "com.google.Chrome",
    "org.chromium.Chromium",
    "company.thebrowser.",
    "org.mozilla.",
    "com.microsoft.edgemac",
    "com.brave.Browser",
    "com.operasoftware.Opera",
    "com.vivaldi.Vivaldi",
    "com.kagi.kagimacOS",
    "app.zen-browser.",
    "com.duckduckgo.macos.browser",
];

/// Whether the app with `bundle_id` is a browser ([`BROWSERS`]).
pub fn is_browser(bundle_id: Option<&str>) -> bool {
    bundle_id.is_some_and(|id| {
        let id = id.to_ascii_lowercase();
        BROWSERS.iter().any(|p| id.starts_with(&p.to_ascii_lowercase()))
    })
}

/// Web engine, for background focus ([`web_focus_write`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WebEngine {
    /// Chromium (Chrome, Edge, Brave, Arc, Opera, Vivaldi, Chromium).
    Chromium,
    /// WebKit (Safari, apps with a web view) or not known.
    Other,
}

/// Chromium browsers by bundle id prefix (any case).
pub const CHROMIUM_BROWSERS: &[&str] = &[
    "com.google.Chrome",
    "org.chromium.Chromium",
    "com.microsoft.edgemac",
    "com.brave.Browser",
    "company.thebrowser.",
    "com.operasoftware.Opera",
    "com.vivaldi.Vivaldi",
];

/// [`WebEngine`] from the app's bundle id; an unknown app is `Other`.
pub fn web_engine(bundle_id: Option<&str>) -> WebEngine {
    let chromium = bundle_id.is_some_and(|id| {
        let id = id.to_ascii_lowercase();
        CHROMIUM_BROWSERS.iter().any(|p| id.starts_with(&p.to_ascii_lowercase()))
    });
    if chromium { WebEngine::Chromium } else { WebEngine::Other }
}

/// Chromium embedders building page AX trees only on request (id or
/// `.`-prefix, any case). cmux's CEF chats are empty to AX until
/// `AXManualAccessibility`/`AXEnhancedUserInterface` is set
/// (`CmuxApplication`, `CEFAccessibility`).
pub const CHROMIUM_EMBEDDERS: &[&str] = &["com.cmuxterm.app", "com.cmuxterm.app."];

/// In [`CHROMIUM_EMBEDDERS`]?
pub fn embeds_chromium(bundle_id: Option<&str>) -> bool {
    bundle_id.is_some_and(|id| {
        let id = id.to_ascii_lowercase();
        CHROMIUM_EMBEDDERS.iter().any(|p| {
            let p = p.to_ascii_lowercase();
            if p.ends_with('.') { id.starts_with(&p) } else { id == p }
        })
    })
}

/// Attribute an app needs to expose web content to AX. Chromium browsers:
/// `AXEnhancedUserInterface` (Chrome 157, macOS 26.6/27.0.1: page in 2 s;
/// refuses `AXManualAccessibility`). Embedders ([`embeds_chromium`]: cmux):
/// `AXManualAccessibility`, sparing screen readers. WebKit: none.
pub fn web_accessibility_attribute(bundle_id: Option<&str>) -> Option<&'static str> {
    if embeds_chromium(bundle_id) {
        return Some("AXManualAccessibility");
    }
    match web_engine(bundle_id) {
        WebEngine::Chromium => Some("AXEnhancedUserInterface"),
        WebEngine::Other => None,
    }
}

/// How a web field is given its page's focus in a background app.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WebFocusWrite {
    /// Chromium moves page focus, never activating (macOS 26.6/27.0.1:
    /// the person's app stayed front).
    Focused,
    /// End-of-text caret (`AXSelectedTextRange`) moves page focus. An
    /// `AXFocused` write makes Safari activate (27.0.1), stealing focus.
    Caret,
}

pub fn web_focus_write(engine: WebEngine) -> WebFocusWrite {
    match engine {
        WebEngine::Chromium => WebFocusWrite::Focused,
        WebEngine::Other => WebFocusWrite::Caret,
    }
}

/// WebKit ([`WebEngine::Other`]): its pending autocorrection would apply
/// at a later caret write.
pub fn settles_caret_after_keys(engine: WebEngine) -> bool {
    engine == WebEngine::Other
}

/// Caret writes (UTF-16 location, length) after keys in a WebKit field:
/// to the typing start, then back to `at` (selection once shown; `typed`:
/// UTF-16 length). Ends the last word's context so no correction lands
/// later, post-confirm.
pub fn settle_caret_writes(at: (isize, isize), typed: isize) -> Vec<(isize, isize)> {
    if typed <= 0 {
        return Vec::new();
    }
    let began = (at.0 - typed).max(0);
    vec![(began, 0), at]
}

/// Only text ending in a letter gets autocorrected (Safari, macOS 26.6).
pub fn may_be_autocorrected(text: &str) -> bool {
    text.chars().last().is_some_and(char::is_alphabetic)
}

/// Whether a window is WebKit's correction bubble for `field` (global
/// points): untitled, small, on screen, layer 0, `new`, near the field.
/// Safari 26.6: two (~97x49, 81x22) showed 0.3 s on while pending.
pub fn is_correction_bubble(
    title: &str,
    layer: i64,
    on_screen: bool,
    new: bool,
    frame: &Rect,
    field: &Rect,
) -> bool {
    // Within this many points of the field (the bubble sits on the word).
    const NEAR: f64 = 80.0;
    let near = Rect {
        x: field.x - NEAR,
        y: field.y - NEAR,
        width: field.width + 2.0 * NEAR,
        height: field.height + 2.0 * NEAR,
    };
    title.is_empty()
        && layer == 0
        && on_screen
        && new
        && frame.width >= 2.0
        && frame.height >= 2.0
        && frame.width <= BUBBLE_MAX.0
        && frame.height <= BUBBLE_MAX.1
        && frame.intersects(&near)
}

/// Max correction bubble size (pt); long suggestions stay well under.
pub const BUBBLE_MAX: (f64, f64) = (400.0, 80.0);

/// What the settle found about WebKit's autocorrection of the typed text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Autocorrection {
    /// No correction was offered while it was watched (or none can be).
    NoneOffered,
    /// One was offered and dismissed: the text stays as typed.
    Dismissed,
    /// One is still offered: the text may change at the next focus move.
    StillOffered,
}

/// From bubble seen, and still there after dismissal.
pub fn autocorrection(seen: bool, still_there: bool) -> Autocorrection {
    match (seen, still_there) {
        (false, _) => Autocorrection::NoneOffered,
        (true, false) => Autocorrection::Dismissed,
        (true, true) => Autocorrection::StillOffered,
    }
}

/// The note when WebKit still offers to correct the typed text.
pub const AUTOCORRECTION_PENDING: &str = "the browser is offering to autocorrect the last word typed and the offer could not be dismissed; the text reads back as typed now, but the browser may replace that word when focus moves to another field";

/// `AXFocusedUIElement` relative to the keys' field.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AppFocus {
    /// None named (background WebKit: its web view).
    Nothing,
    /// The field itself.
    Target,
    /// An element of the field's own web content (its web area).
    InPage,
    /// Outside the web content (address bar, inspector); keys go there.
    Outside,
}

/// [`web_keys_guard`] reads after focusing; `None` is unread.
#[derive(Clone, Debug, PartialEq)]
pub struct WebKeyFacts {
    /// The field's own AXFocused.
    pub own: Option<bool>,
    /// Where the app's focused element is.
    pub app_focus: Option<AppFocus>,
    /// Web areas between the field and its window (more than one: an iframe).
    pub web_areas: usize,
    /// Another web area (docked inspector, other web view).
    pub other_web_views: Option<bool>,
    /// No focused window; if so, a sheet/window keys reach?
    pub no_focused_window: bool,
    pub other_targets: bool,
}

/// Whether keys posted to a background app reach this web field (Safari,
/// Chrome, macOS 26.6/27.0.1: page gets keydown/beforeinput/input;
/// person's front app, key window, input source unchanged). Requires: app
/// names the field, its page or nothing; field has page focus, no iframe;
/// no other web view (inspectors name nothing), sheet or window.
/// Else the reason.
pub fn web_keys_guard(f: &WebKeyFacts) -> Result<(), &'static str> {
    if f.own != Some(true) {
        return Err("the field did not take its page's focus");
    }
    if f.web_areas > 1 {
        return Err("the field is in a frame inside the page, whose focus cannot be checked");
    }
    match f.other_web_views {
        Some(false) => {}
        Some(true) => {
            return Err(
                "the window shows another web view (a web inspector or a second page), which may hold the keyboard",
            );
        }
        None => return Err("the window's web views could not be read"),
    }
    match f.app_focus {
        Some(AppFocus::Nothing | AppFocus::Target | AppFocus::InPage) => {}
        Some(AppFocus::Outside) => {
            return Err(
                "the window's keyboard focus is outside the page (its address bar, a find bar or another field), so keys would go there",
            );
        }
        None => return Err("the app's focused element could not be read"),
    }
    if f.no_focused_window && f.other_targets {
        return Err("the app has a sheet or another window that keys could reach");
    }
    Ok(())
}

/// UTF-16 length: the end caret.
pub fn caret_at_end(value: &str) -> isize {
    value.encode_utf16().count() as isize
}

/// set_value's write per `value_for`: on a number, "true"/"on" is 1,
/// "false"/"off" 0, a number as is (as AX reads it); else `None` (refused).
pub fn requested_value(current_is_number: bool, value: &str) -> Option<String> {
    if !current_is_number {
        return Some(value.to_string());
    }
    let n: f64 = match value.trim() {
        "true" | "on" => 1.0,
        "false" | "off" => 0.0,
        s => s.parse().ok()?,
    };
    Some(if n.fract() == 0.0 && n.abs() < 1e15 { format!("{}", n as i64) } else { format!("{n}") })
}

/// From roles up to the window; `Unknown` (read failed, bound hit): callers
/// pick the safe side.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Web {
    In,
    Out,
    Unknown,
}

/// [`Web`] from the roles walked.
pub fn web_content(roles: Option<Vec<String>>) -> Web {
    match roles {
        None => Web::Unknown,
        Some(r) if r.iter().any(|r| r == "AXWebArea") => Web::In,
        // Not web only for a walk that reached the window or the app.
        Some(r) if r.last().is_some_and(|l| matches!(l.as_str(), "AXWindow" | "AXApplication")) => {
            Web::Out
        }
        Some(_) => Web::Unknown,
    }
}

/// Native AX routes (caret, drag, slider, scroll, insert) only when `Out`.
pub fn native_route(web: Web) -> bool {
    web == Web::Out
}

/// Web narrows the menu gate to pop-ups; unknown is not web, so the full
/// gate applies.
pub fn menu_gate_web(web: Web) -> bool {
    web == Web::In
}

/// Half a step (one short misses; one away isn't "already"), plus rounding.
pub fn step_tolerance(step: f64) -> f64 {
    step.abs() / 2.0 + 1e-9
}

/// The refusal when an element that may open a menu cannot be read.
pub const MENU_UNREAD_REFUSAL: &str = "this element's role or menu did not answer for over a second, so whether it opens a menu is unknown and nothing was done; take a screenshot and use another element";

/// What the focus guard reads after an AX focus write ([`focus_guard`]).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct FocusFacts {
    /// Focus: target/other, `None` unreported.
    pub app_names_target: Option<bool>,
    /// The target's own AXFocused before and after the write.
    pub own_before: Option<bool>,
    pub own_after: Option<bool>,
    /// The target is in web content, through this many web areas.
    pub in_web: bool,
    pub web_areas: usize,
    /// The web area's host view (the element just outside it) AXFocused.
    pub host_focused: Option<bool>,
    /// No window focused; if so, sheet or 2+ key windows?
    pub no_focused_window: bool,
    pub other_targets: bool,
}

/// May keys follow an AX focus write? App names target: yes; other: no.
/// None (background; Safari web field, 27.0.1): own focus false->true
/// (document focus may be an inspector's), in web the host view focused
/// and one web area (no iframe), no focused window: no sheet, one window.
pub fn focus_guard(f: &FocusFacts) -> bool {
    match f.app_names_target {
        Some(same) => same && f.web_areas <= 1,
        None => {
            f.own_before == Some(false)
                && f.own_after == Some(true)
                && f.web_areas <= 1
                && (!f.in_web || f.host_focused == Some(true))
                && !(f.no_focused_window && f.other_targets)
        }
    }
}

/// `before` with UTF-16 range replaced by `text`; `None` if out.
pub fn insert_at(before: &str, text: &str, location: isize, length: isize) -> Option<String> {
    let b: Vec<u16> = before.encode_utf16().collect();
    let (start, len) = (usize::try_from(location).ok()?, usize::try_from(length).ok()?);
    let end = start.checked_add(len)?;
    if end > b.len() {
        return None;
    }
    let mut out: Vec<u16> = b[..start].to_vec();
    out.extend(text.encode_utf16());
    out.extend(&b[end..]);
    String::from_utf16(&out).ok()
}

/// What the web value route reads of a field ([`web_value_gate`]).
#[derive(Clone, Debug, PartialEq)]
pub struct WebField {
    pub kind: WebKind,
    pub secure: bool,
    pub width: f64,
    pub height: f64,
    /// Its frame overlaps its window.
    pub on_screen: bool,
    pub hidden: bool,
    /// AXMaxLength, which writes ignore.
    pub limited: bool,
    pub center: Point,
}

/// What a web text element is, for its value to be its content.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WebKind {
    /// A text field or search field with no children: an `<input>`.
    Plain,
    /// A text field with children: rich content (`role="textbox"`).
    Rich,
    /// `<textarea>` or contenteditable (alike).
    Area,
    /// `<input type="range">` (thumb child): set_value writes the number.
    Range,
    /// Anything else (a combobox, a group).
    Other,
}

/// From role and child count. Safari 27.0.1: `<input>` has none; a
/// `<textarea>` and one-paragraph contenteditable (ProseMirror, Quill,
/// CodeMirror 6) match: AXTextArea, one AXGroup. So no text area is plain.
pub fn web_kind(role: &str, kids: usize) -> WebKind {
    match role {
        "AXTextField" | "AXSearchField" if kids == 0 => WebKind::Plain,
        "AXTextField" | "AXSearchField" => WebKind::Rich,
        "AXTextArea" => WebKind::Area,
        "AXSlider" => WebKind::Range,
        _ => WebKind::Other,
    }
}

/// Typing would replace a password with its dots; set_value checks length.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SecureField {
    Refuse,
    Allow,
}

/// The refusal when a web field's facts cannot be read.
pub const WEB_FIELD_UNREAD: &str = "this web field's role, frame or state did not answer for over a second, so its value cannot be written safely and nothing was written; take a screenshot (the page may still be loading) or use another element";

/// Min field size (pt): terminal/editor input helpers are 1 pt or hidden
/// (WebKit pads 1x1 to 12x6); real fields are taller.
pub const WEB_FIELD_MIN: f64 = 10.0;

/// Value write gate: plain ([`web_kind`]), not tiny/offscreen/hidden, no
/// password unless `secure`; sliders only via set_value ([`SecureField::Allow`]).
pub fn web_value_gate(f: Option<&WebField>, secure: SecureField) -> Result<(), &'static str> {
    let Some(f) = f else { return Err(WEB_FIELD_UNREAD) };
    if f.secure && secure == SecureField::Refuse {
        return Err(
            "this is a password field; its value is never written this way, because what it shows is not its text. Use delivery foreground",
        );
    }
    match f.kind {
        WebKind::Plain => {}
        WebKind::Range if secure == SecureField::Allow => {}
        WebKind::Range => {
            return Err(
                "this web element is a slider; text is not typed into it. Set its number with set_value",
            );
        }
        WebKind::Rich => {
            return Err(
                "this web text field holds rich content (a rich editor), so its value is not written through accessibility; use delivery foreground",
            );
        }
        WebKind::Area => {
            return Err(
                "this is a web text area; a browser shows a native text area and a rich editor alike to accessibility, so its value is not written through accessibility, and the field could not be focused for keys in the background; use delivery foreground",
            );
        }
        WebKind::Other => {
            return Err(
                "this web element is not a plain text field (a combobox or another control), so its value is not written through accessibility; use delivery foreground",
            );
        }
    }
    if f.width < WEB_FIELD_MIN || f.height < WEB_FIELD_MIN || !f.on_screen || f.hidden {
        return Err(
            "this web field is tiny, off screen or hidden (an editor's input helper, whose value is not its content), so its value is not written this way; use delivery foreground",
        );
    }
    Ok(())
}

/// Scroll a field into view first if off screen is the only gate refusal
/// ([`web_value_gate_but_view`]); one placed off the page can't scroll.
pub fn scroll_into_view_first(f: &WebField, secure: SecureField) -> bool {
    !f.on_screen && web_value_gate_but_view(f, secure).is_ok()
}

/// Value writes need page focus (`Some(true)`): in Safari 27.0.1 an
/// `<input>` AXValue write lands in the focused field, reporting success.
pub fn holds_page_focus(focused: Option<bool>) -> bool {
    focused == Some(true)
}

/// Whether a set_value write must wait for the element to hold its page's
/// focus ([`holds_page_focus`]): text inputs only, as the page routes text
/// into the focused field. A slider's write sets the slider (WebKit's
/// AccessibilitySlider::setValue, Chromium's set-value) and takes no caret.
pub fn web_write_needs_page_focus(kind: Option<WebKind>) -> bool {
    kind != Some(WebKind::Range)
}

/// Refused argument or attribute: nothing was written. Other errors
/// may follow an applied write.
pub fn write_not_applied(e: super::sys::AXError) -> bool {
    matches!(
        e,
        super::sys::AX_ILLEGAL_ARGUMENT
            | super::sys::AX_ATTRIBUTE_UNSUPPORTED
            | super::sys::AX_ACTION_UNSUPPORTED
    )
}

/// Note for a web value write (`at`: UTF-16).
pub fn web_value_note(at: isize, replaced: isize, limited: bool, scrolled: bool) -> String {
    let what = match replaced {
        0 => String::new(),
        1 => ", replacing the 1 selected character,".into(),
        n => format!(", replacing the {n} selected characters,"),
    };
    // Safari (macOS 27.0.1) fires input, not change, here.
    let mut note = format!(
        "web content: the text was written into the field's value at position {at} (its selection then){what} through accessibility, with no keystrokes, so the page's key handlers did not run (its input event did)"
    );
    if limited {
        note.push_str("; the field has a length limit, which was not applied");
    }
    if scrolled {
        note.push_str("; the page was scrolled to bring the field into view first");
    }
    note
}

/// The gate minus being in view, which scrolling fixes.
pub fn web_value_gate_but_view(f: &WebField, secure: SecureField) -> Result<(), &'static str> {
    web_value_gate(Some(&WebField { on_screen: true, ..f.clone() }), secure)
}

/// Web typing after the focus write: keys if focus proven, else the
/// value route if eligible, else why not.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WebTyping {
    Keys,
    Value,
    Refuse(&'static str),
}

pub fn web_typing(focused: bool, eligible: Result<(), &'static str>) -> WebTyping {
    match (focused, eligible) {
        (true, _) => WebTyping::Keys,
        (false, Ok(())) => WebTyping::Value,
        (false, Err(why)) => WebTyping::Refuse(why),
    }
}

/// Person's caret vs a targeted write's field (#13742: off-caret writes
/// stay allowed).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Caret {
    /// The app's focused element is another element, unrelated to the field.
    Elsewhere,
    /// The focused element is the field, contains it, or lies inside it.
    OnTarget,
    /// The app's focused element could not be read.
    Unread,
}

/// One menu-bar walk step: `Some(true)` at the menu bar, `Some(false)` at
/// a window or the app, else `None` (a menu item's custom subview keeps
/// walking).
pub fn menu_bar_walk_step(role: &str) -> Option<bool> {
    match role {
        "AXMenuBar" => Some(true),
        "AXWindow" | "AXApplication" => Some(false),
        _ => None,
    }
}

/// Walk depth cap: Electron and web pages run past 20 (16 refused them).
pub const MENU_WALK_MAX: usize = 128;

/// In the menu bar? `role_at(n)`: `n`-th ancestor's role (0: itself).
/// `None`: unreadable role or past [`MENU_WALK_MAX`].
pub fn menu_bar_walk(mut role_at: impl FnMut(usize) -> Option<String>) -> Option<bool> {
    for depth in 0..MENU_WALK_MAX {
        let role = role_at(depth)?;
        if let Some(answer) = menu_bar_walk_step(&role) {
            return Some(answer);
        }
    }
    None
}

/// Refusal when the element's menu-bar place cannot be read.
pub const MENU_PLACE_UNREAD: &str = "whether this element is in the menu bar did not answer for over a second, so the menu checks cannot be applied and nothing was done; take a screenshot and use another element";

/// A focused container may hold the caret (web area, group, scroll area);
/// a window or app is focused when nothing is (macOS 27.0.1).
pub fn container_holds_caret(role: &str) -> bool {
    !matches!(role, "AXWindow" | "AXApplication")
}

/// Write only when the caret is elsewhere (unreadable fails closed).
pub fn caret_allows_write(caret: Caret) -> bool {
    caret == Caret::Elsewhere
}

/// Refusal: caret on the field.
pub const CARET_ON_TARGET: &str = "this field is where the person's caret is in the app they are using (or their focus could not be read), so its value is not written; use delivery foreground";

/// Focus kept after a write: own AXFocused true and the area's focused
/// element, if read, is the field.
pub fn kept_focus(own: Option<bool>, area_names_target: Option<bool>) -> bool {
    own == Some(true) && area_names_target != Some(false)
}

/// Press aiming, from two front-app readings.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Aiming {
    /// The target is the front app by both readings: name its window.
    Addressed,
    /// Another app is front: unaddressed (addressing would raise).
    Unaddressed,
    /// Readings disagree or unreadable: a press could open the Apple menu
    /// or raise. Nothing posted.
    Refuse,
}

/// [`Aiming`] from the active app's and the keyboard's pids.
pub fn press_aiming(active: Option<i32>, keyboard: Option<i32>, target: i32) -> Aiming {
    match (active, keyboard) {
        (Some(a), Some(k)) if a == target && k == target => Aiming::Addressed,
        (Some(a), Some(k)) if a != target && k != target => Aiming::Unaddressed,
        _ => Aiming::Refuse,
    }
}

/// The front pid both readings agree on (`None` fails closed).
pub fn agreed_front(active: Option<i32>, keyboard: Option<i32>) -> Option<i32> {
    match (active, keyboard) {
        (Some(a), Some(k)) if a == k => Some(a),
        _ => None,
    }
}

/// The refusal when the front app cannot be read consistently.
pub const FRONT_UNSURE: &str = "which app is in front read differently from the accessibility and workspace sides for over a second (a panel such as Spotlight may hold the keyboard), so the click was not posted; use an element_id, or close the panel";

/// Command-A alone: Select All.
pub fn is_select_all(combo: &crate::keys::KeyCombo) -> bool {
    combo.modifiers == [crate::keys::Modifier::Meta]
        && matches!(combo.key, crate::keys::Key::Char('a' | 'A'))
}

pub fn is_secure(role: &str, subrole: Option<&str>) -> bool {
    subrole == Some("AXSecureTextField") || role == "AXSecureTextField"
}

/// Background type_text into a secure field sets its value (replaced, never
/// appended): typing the same password twice must not double it. Text with
/// newlines or tabs still goes as keys (a submit or a field change).
pub fn secure_text_is_set(
    role: &str,
    subrole: Option<&str>,
    has_keys: bool,
    background: bool,
) -> bool {
    background && !has_keys && is_secure(role, subrole)
}

/// What the tree shows for a secure field: how much it holds, never the text,
/// so an agent can tell a filled password field from an empty one.
pub fn secure_value(count: Option<f64>) -> String {
    match count {
        Some(n) if n >= 2.0 => format!("{} characters, hidden", n as u64),
        Some(n) if n >= 1.0 => "1 character, hidden".into(),
        _ => String::new(),
    }
}

/// Never in background: `AXRaise` covers the person's work (`AXShowMenu`:
/// [`crate::menus`]).
pub fn is_foreground_action(ax: &str) -> bool {
    ax == "AXRaise"
}

/// Their menus are the front app's: never opened in the background.
pub fn is_menu_bar(role: &str) -> bool {
    matches!(role, "AXMenuBarItem" | "AXMenuExtra")
}

pub fn open_action(available: &[String]) -> Option<&'static str> {
    ["AXPress", "AXShowMenu"].into_iter().find(|a| available.iter().any(|x| x == a))
}

/// Whether activating `role` opens a menu that grabs pointer and keys. In
/// web content only a `<select>` pop-up does; ARIA menus are DOM.
pub fn opens_menu(role: &str, in_web: bool, has_menu: bool) -> bool {
    if in_web {
        return role == "AXPopUpButton" && has_menu;
    }
    matches!(
        role,
        "AXPopUpButton" | "AXMenuButton" | "AXComboBox" | "AXMenuBarItem" | "AXMenuExtra"
    )
}

/// Pop-up opening keys; combo boxes type them.
pub fn key_opens_menu(key: &crate::keys::Key) -> bool {
    use crate::keys::Key;
    matches!(key, Key::Space | Key::Return | Key::Up | Key::Down) || *key == Key::Char(' ')
}

/// Text whose typing opens a focused pop-up (a space or a newline).
pub fn text_opens_menu(text: &str) -> bool {
    text.contains([' ', '\n', '\r'])
}

/// Menu opener refusal, with an alternative.
pub fn menu_refusal(role: &str) -> String {
    let name = role_name(role, None);
    let instead = match role {
        "AXPopUpButton" | "AXMenuButton" => {
            "use set_value with the title of the item to choose (a pop-up that lists its items while closed is set without opening the menu)"
        }
        "AXComboBox" => "use set_value or type_text with element_id to change its text",
        _ => "use perform_action on the item you want if the tree shows it",
    };
    format!(
        "this {name} opens a menu, and Computer Use is set not to open menus in the background (Settings > Computer Use > Menus, computerUse.menus is \"refuse\"); {instead}, or click it with delivery foreground"
    )
}

/// Context menu refusal.
pub const CONTEXT_MENU_REFUSAL: &str = "a right click, control-click or show_menu opens a context menu, and Computer Use is set not to open menus in the background (computerUse.menus is \"refuse\"); use perform_action with the element's own actions (get_ui_tree lists them), or click with delivery foreground";

/// Menu item match for a pop-up `set_value`.
pub fn same_title(a: &str, b: &str) -> bool {
    a.trim().eq_ignore_ascii_case(b.trim())
}

/// Plain action name; custom actions keep their name part.
pub fn action_name(ax: &str) -> String {
    if let Some(rest) = ax.strip_prefix("Name:") {
        let name = rest.split('\n').next().unwrap_or(rest);
        return name.to_string();
    }
    snake(ax)
}

/// Attribute-write actions: attribute and value written.
pub fn attribute_action(plain: &str) -> Option<(&'static str, bool)> {
    Some(match plain {
        "expand" => ("AXExpanded", true),
        "collapse" => ("AXExpanded", false),
        "select" => ("AXSelected", true),
        "focus" => ("AXFocused", true),
        _ => return None,
    })
}

/// Match by exact AX name, plain name or custom action name.
pub fn resolve_action<'a>(requested: &str, available: &'a [String]) -> Option<&'a String> {
    let wanted = requested.trim();
    available.iter().find(|ax| {
        ax.as_str() == wanted
            || action_name(ax) == wanted
            || action_name(ax).eq_ignore_ascii_case(wanted)
            || pascal_ax(wanted) == ax.as_str()
    })
}

pub fn center(r: &Rect) -> Point {
    Point { x: r.x + r.width / 2.0, y: r.y + r.height / 2.0 }
}

/// Point in rect, edges in, half-point slack for pixel rounding.
pub fn contains(r: &Rect, p: Point) -> bool {
    const SLACK: f64 = 0.5;
    p.x >= r.x - SLACK
        && p.y >= r.y - SLACK
        && p.x <= r.x + r.width + SLACK
        && p.y <= r.y + r.height + SLACK
}

/// Clamps a point into a rect (after `contains` passed with slack).
pub fn clamp_into(r: &Rect, p: Point) -> Point {
    Point {
        x: p.x.clamp(r.x, r.x + (r.width - 1.0).max(0.0)),
        y: p.y.clamp(r.y, r.y + (r.height - 1.0).max(0.0)),
    }
}

/// Roles a click presses. Excludes menu openers, text inputs (caret)
/// and containers.
const PRESS_ROLES: &[&str] = &[
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXLink",
    "AXDisclosureTriangle",
    "AXSwitch",
    "AXToggle",
    "AXMenuItem",
    "AXTab",
];

pub fn is_press_role(role: &str) -> bool {
    PRESS_ROLES.contains(&role)
}

/// A label or picture inside a control: the click is the control's.
pub fn is_label_role(role: &str) -> bool {
    matches!(role, "AXStaticText" | "AXImage")
}

/// How a plain background click on the element the point hits is done.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HitClick {
    /// Refused: the element is a menu item the deny list blocks.
    Refuse,
    /// AXPress on it.
    Press,
    /// Select its row (a list, table or outline row with no press).
    Select,
    /// Post the mouse events (text, canvas, web content, anything else).
    Events,
}

/// A text field in an unselected row is the row: a click selects it
/// first (Finder file names).
pub fn hit_click(role: &str, has_press: bool, in_unselected_row: bool, blocked: bool) -> HitClick {
    if blocked {
        HitClick::Refuse
    } else if has_press && is_press_role(role) {
        HitClick::Press
    } else if !has_press && in_unselected_row {
        HitClick::Select
    } else {
        HitClick::Events
    }
}

/// The hit's window must be on screen and hold the element (hit tests
/// can return a sibling window's element where windows overlap).
pub fn hit_usable(on_screen: bool, in_target_window: bool) -> bool {
    on_screen && in_target_window
}

/// Fall back to a click only if the press was refused outright; a timeout
/// or "cannot complete" may follow a press that ran (acting twice).
pub fn press_error_falls_back(code: i32) -> bool {
    matches!(code, -25201 | -25205 | -25206)
}

/// `PROC_FLAG_PA_SUSP` (<sys/proc_info.h>): the kernel suspended the process
/// for resource starvation.
pub const PROC_FLAG_PA_SUSP: u32 = 0x1000;

/// Whether a process's `pbi_flags` say the kernel suspended it (pure).
pub fn paused_by_kernel(pbi_flags: u32) -> bool {
    pbi_flags & PROC_FLAG_PA_SUSP != 0
}

/// Why a paused app answers no accessibility call (pure). On swap
/// exhaustion macOS suspends the biggest app whose pcontrol is suspend (every
/// AppKit app) and logs "memorystatus: suspending NAME [PID] due to swap
/// exhaustion"; the task stays suspended until something resumes it, so
/// every AX message times out with cannot complete (-25204) while `sample`
/// shows an idle main thread (2026-12-12: NIGHTLY and NEXT DEV both).
pub fn paused_app_message(pid: i32) -> String {
    format!(
        "the app (pid {pid}) is paused by macOS for swap exhaustion (memorystatus), so it answers no accessibility call; free memory, then resume it with Resume in the \"out of application memory\" dialog or, as root, proc_clear_vmpressure({pid})"
    )
}

/// Why a window of `pid` was not found when the app did not answer
/// accessibility within `seconds` (pure): a slow app, not a missing window.
/// `priority` is its scheduler priority; at or below
/// [`BACKGROUND_PRIORITY_MAX`] macOS runs it in the background band (App Nap:
/// launched with `open -g` and never activated), which a busy Mac starves.
pub fn unanswered_windows_message(
    pid: i32,
    id: u32,
    seconds: f32,
    priority: Option<i32>,
) -> String {
    let why = match priority {
        // retry-prompt-ok: bringing the app to the front takes focus from what the person is doing, so the
        // caller chooses it; the call does not activate apps on its own
        Some(p) if p <= BACKGROUND_PRIORITY_MAX => format!(
            "macOS runs it at background priority {p} (App Nap: it was launched in the background and never activated) and this Mac is too busy to schedule it; bring it to the front once (launch_app, or click it), then retry"
        ),
        // retry-prompt-ok: the call already waited `seconds` for it; waiting longer or moving on is the caller's
        // call, and a hung app may never answer
        _ => "it is busy or hung; retry when it answers".to_string(),
    };
    format!(
        "the app (pid {pid}) did not answer accessibility within {seconds} s, so window {id} could not be read: {why}"
    )
}

/// The highest scheduler priority of macOS's background band (darwinbg, App
/// Nap): such a thread runs only when nothing else wants the CPU.
pub const BACKGROUND_PRIORITY_MAX: i32 = 4;

/// Why a disabled background menu item must not be made available (pure):
/// in a launch list (Services, Open With, Share, Recent Items, Quick
/// Actions) or unplaced; under an open command (Open Recent); titled open
/// or reveal (`open_titles`, best effort); Command-O or Command-Down key
/// equivalent (any language); or title or key unreadable (fail closed).
pub fn prime_block(
    title: Option<&str>,
    ancestors: Option<&[String]>,
    opens_by_key: Option<bool>,
    launch_titles: &[String],
    open_titles: &[String],
) -> Option<&'static str> {
    const LAUNCH: &str = "this menu item is in a launch list (Services, Open With, Share, Recent Items or Quick Actions) or an open command's submenu; it is disabled while its app is in the background and is never made available there, so nothing was pressed. Use delivery foreground if it is allowed";
    const OPENS: &str = "this menu item opens or reveals documents or apps, which can start another app (a denied one too), or its title or key could not be read; it is disabled while its app is in the background and is never made available there, so nothing was pressed. Use delivery foreground if it is allowed";
    let is_open = |t: &str| {
        let key = submenu_title_key(t);
        open_titles.iter().any(|o| key == *o || key.starts_with(&format!("{o} ")))
    };
    const PLACE: &str = "this menu item's place in the menus could not be read (a submenu deeper than the walk, or a menu that did not answer), so it is not known whether it is a launch or open command; it is disabled while its app is in the background and is never made available there, so nothing was pressed. Use delivery foreground if it is allowed";
    let Some(ancestors) = ancestors else { return Some(PLACE) };
    if ancestors.iter().any(|t| launch_titles.contains(&submenu_title_key(t)) || is_open(t)) {
        return Some(LAUNCH);
    }
    let (Some(title), Some(opens_by_key)) = (title, opens_by_key) else { return Some(OPENS) };
    if opens_by_key || is_open(title) {
        return Some(OPENS);
    }
    None
}

/// One parent of a menu item, as read (for [`menu_place`]).
pub struct MenuNode {
    /// None: the role could not be read.
    pub role: Option<String>,
    /// Err: the title could not be read.
    pub title: Result<Option<String>, ()>,
}

/// How far up a menu item's place is walked.
pub const MENU_PLACE_DEPTH: usize = 10;

/// Titles above a menu item up to the menu bar (pure). None if unreadable,
/// ended elsewhere, past [`MENU_PLACE_DEPTH`] or no longer `live`.
pub fn menu_place(
    parents: impl Iterator<Item = MenuNode>,
    live: &dyn Fn() -> bool,
) -> Option<Vec<String>> {
    let mut titles = Vec::new();
    for node in parents.take(MENU_PLACE_DEPTH) {
        if !live() {
            return None;
        }
        match node.role.as_deref()? {
            "AXMenuItem" | "AXMenuBarItem" => titles.push(node.title.ok()?.unwrap_or_default()),
            "AXMenuBar" => return Some(titles),
            "AXApplication" => return None,
            _ => {}
        }
    }
    None
}

/// Command-O or Command-Down, Command alone.
pub fn is_open_key_equivalent(key: &super::keymap::MenuItemKey, menu_mods: i64) -> bool {
    use super::keymap::{MENU_CONTROL, MENU_NO_COMMAND, MENU_OPTION, MENU_SHIFT};
    if menu_mods & (MENU_SHIFT | MENU_OPTION | MENU_CONTROL | MENU_NO_COMMAND) != 0 {
        return false;
    }
    key.printable.is_some_and(|c| c.eq_ignore_ascii_case(&'o')) || key.codes.contains(&125)
}

/// Same title inside the scope (pure). Validation retitles (Undo X);
/// changed or unreadable is not pressed.
pub fn same_item(before: Option<&str>, now: Option<&str>) -> Result<(), &'static str> {
    match (before, now) {
        (Some(b), Some(n)) if b == n => Ok(()),
        _ => Err(
            "the menu item changed while it was being made available (its title is not the one checked), so nothing was pressed; read the menu again",
        ),
    }
}

/// Refusal: a retitle reaches a denied app.
pub const REFUSE_RETITLED_BLOCKED: &str = "the menu item changed its title while it was being made available, and the new title would reach an app on the Computer Use deny list, so nothing was pressed";

/// Refusal for a disallowed retitle; Unknown/Unplaced keep theirs.
fn retitle_refusal(check: ItemCheck) -> &'static str {
    match check {
        ItemCheck::Unknown => crate::menus::APP_NAMES_LOADING,
        ItemCheck::Unplaced => crate::menus::UNREADABLE_ITEM_REFUSAL,
        _ => REFUSE_RETITLED_BLOCKED,
    }
}

/// [`same_item`] for items retitled on validation (TextEdit's "Make Rich
/// Text"): a readable new title passes if `check` allows; unreadable
/// is refused. Pure.
pub fn same_or_allowed(
    before: Option<&str>,
    now: Option<&str>,
    check: impl FnOnce(&str) -> ItemCheck,
) -> Result<(), &'static str> {
    match (before, now) {
        (Some(b), Some(n)) if b == n => Ok(()),
        (Some(_), Some(n)) => match check(n) {
            ItemCheck::Allowed => Ok(()),
            other => Err(retitle_refusal(other)),
        },
        _ => same_item(before, now),
    }
}

/// A key-equivalent match re-read after validation: a new readable title
/// goes through `check`; a retitle never unblocks. Unreadable is blocked,
/// saying so. Pure.
pub fn retitled_match(
    m0: &ShortcutMatch,
    now: Option<&str>,
    check: impl FnOnce(&str) -> ItemCheck,
) -> ShortcutMatch {
    let mut m = m0.clone();
    match now {
        Some(n) if n == m0.title => {}
        Some(n) => {
            let c = check(n);
            m.title = n.to_string();
            if c != ItemCheck::Allowed {
                m.blocked = true;
                m.unknown = m0.unknown || c == ItemCheck::Unknown;
                m.unplaced = m0.unplaced || c == ItemCheck::Unplaced;
            }
        }
        None => {
            m.blocked = true;
            m.unplaced = true;
        }
    }
    m
}

/// In a key-in-app scope only the item's own press acts (pure); no press
/// read, nothing.
pub fn primed_click(scope_open: bool, has_press: bool) -> Result<(), &'static str> {
    if scope_open && !has_press {
        return Err(
            "the menu item's press action could not be read while it was being made available, so nothing was pressed",
        );
    }
    Ok(())
}

/// Press allowed in a key-in-app scope (pure): scope live, target still
/// the app's focused window, item not [`prime_block`]ed.
pub fn primed_press(
    live: bool,
    focus_on_target: bool,
    never_primed: bool,
) -> Result<(), &'static str> {
    if !live {
        return Err(
            "the target app came to the front, the call was stopped or the app did not answer in time while its menu item was being made available, so nothing was pressed",
        );
    }
    if !focus_on_target {
        return Err(
            "the target window stopped being its app's key window before the menu item was pressed (another window of the app took it), so nothing was pressed",
        );
    }
    if never_primed {
        return Err(
            "the menu item is a launch-list or open command (Services, Open With, Open...), which is never run from a background app's menu: nothing was pressed",
        );
    }
    Ok(())
}

/// Chunks of about `n` chars, never splitting a perceived character
/// (combining marks, ZWJ, emoji modifiers, tags, flags). Pure; not full
/// UAX #29.
pub fn text_chunks(text: &str, n: usize) -> Vec<String> {
    let extends = |c: char| {
        matches!(c as u32,
            0x0300..=0x036F | 0x1AB0..=0x1AFF | 0x1DC0..=0x1DFF | 0x20D0..=0x20FF
            | 0xFE00..=0xFE0F | 0xFE20..=0xFE2F | 0x200D | 0x1F3FB..=0x1F3FF
            | 0xE0020..=0xE007F | 0xE0100..=0xE01EF)
            || unicode_category_mark(c)
    };
    let regional = |c: char| (0x1F1E6..=0x1F1FF).contains(&(c as u32));
    let chars: Vec<char> = text.chars().collect();
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut count = 0usize;
    let mut ri_run = 0usize;
    for (i, &c) in chars.iter().enumerate() {
        let prev = i.checked_sub(1).map(|j| chars[j]);
        let joins = extends(c) || prev == Some('\u{200D}') || (regional(c) && ri_run % 2 == 1);
        if count >= n.max(1) && !joins {
            out.push(std::mem::take(&mut cur));
            count = 0;
        }
        ri_run = if regional(c) { ri_run + 1 } else { 0 };
        cur.push(c);
        count += 1;
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// Common script marks beyond those ranges (Indic, Hangul, Thai, Arabic).
fn unicode_category_mark(c: char) -> bool {
    matches!(c as u32,
        0x0483..=0x0489 | 0x0591..=0x05BD | 0x0610..=0x061A | 0x064B..=0x065F | 0x0670
        | 0x06D6..=0x06DC | 0x0900..=0x0903 | 0x093A..=0x094F | 0x0951..=0x0957
        | 0x0962..=0x0963 | 0x0981..=0x0983 | 0x09BC..=0x09D7 | 0x0E31 | 0x0E34..=0x0E3A
        | 0x0E47..=0x0E4E | 0x1160..=0x11FF | 0x302A..=0x302F | 0x3099..=0x309A)
}

/// The refusal when typing stopped part way because the app became primed.
pub fn partial_typing_refusal(sent: usize, total: usize, why: &str) -> String {
    if sent == 0 {
        why.to_string()
    } else {
        format!("{why} (the first {sent} of {total} characters were typed before it)")
    }
}

/// A pid-routed mouse event's window number (field 51) and top-left
/// point; AppKit drops one without both.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PidMouseStamp {
    pub window_number: i64,
    pub local: Option<Point>,
}

pub fn pid_mouse_stamp(window: u32, at: Point, origin: Option<Point>) -> PidMouseStamp {
    PidMouseStamp {
        window_number: i64::from(window),
        local: origin.map(|o| Point { x: at.x - o.x, y: at.y - o.y }),
    }
}

/// Drag points after `from` through `to`.
pub fn drag_path(from: Point, to: Point) -> Vec<Point> {
    let distance = ((to.x - from.x).powi(2) + (to.y - from.y).powi(2)).sqrt();
    let steps = ((distance / 8.0).ceil() as usize).clamp(4, 60);
    (1..=steps)
        .map(|i| {
            let t = i as f64 / steps as f64;
            Point { x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t }
        })
        .collect()
}

/// Pixels per point of a captured image of a `points`-wide area.
pub fn scale_of(pixels: usize, points: f64) -> f64 {
    if points <= 0.0 { 1.0 } else { pixels as f64 / points }
}

/// CG positive wheel scrolls up, so `dy > 0` is negative; fractions
/// round to a line.
pub fn wheel_deltas(dx: f64, dy: f64) -> (i32, i32) {
    let lines = |v: f64| -> i32 {
        if v == 0.0 || !v.is_finite() {
            0
        } else {
            let r = v.abs().ceil().min(10_000.0) as i32;
            if v > 0.0 { r } else { -r }
        }
    };
    (-lines(dy), -lines(dx))
}

/// Element ids: `<generation>.<index>`.
pub fn element_id(generation: u64, index: usize) -> String {
    format!("{generation}.{index}")
}

pub fn parse_element_id(id: &str) -> Option<(u64, usize)> {
    let (g, i) = id.trim().split_once('.')?;
    Some((g.parse().ok()?, i.parse().ok()?))
}

/// Target from units ("12") or percent of range ("25%").
pub fn step_target(value: &str, min: f64, max: f64) -> Option<f64> {
    let text = value.trim();
    let target = if let Some(percent) = text.strip_suffix('%') {
        let p: f64 = percent.trim().parse().ok()?;
        min + (max - min) * p / 100.0
    } else {
        text.parse().ok()?
    };
    target.is_finite().then(|| target.clamp(min.min(max), max.max(min)))
}

/// Within one step: 2% of the range.
pub fn step_reached(read: f64, target: f64, min: f64, max: f64) -> bool {
    (read - target).abs() <= ((max - min).abs() * 0.02).max(f64::EPSILON)
}

/// Menu item place for the deny list; structural, any language.
#[derive(Clone, Debug, Default)]
pub struct MenuItemContext<'a> {
    /// The item's title.
    pub title: &'a str,
    /// Top index: 0 Apple menu, 1 app menu (Services).
    pub top_index: Option<usize>,
    /// Menu nesting: 1 in a bar menu, 2+ in submenus.
    pub depth: usize,
    /// The titles of the items in the same menu (the item's own included).
    pub siblings: &'a [String],
    /// Precomputed launch-list verdict, else from `siblings`.
    pub launch: Option<bool>,
}

/// Title as app name, minus trailing "…"/"..." and " (…)"; true when
/// that suffix was a version ("Xcode (16.4)").
pub fn menu_app_name(title: &str) -> (&str, bool) {
    let mut t = title.trim();
    t = t.strip_suffix('\u{2026}').or_else(|| t.strip_suffix("...")).unwrap_or(t).trim_end();
    if t.ends_with(')')
        && let Some(i) = t.rfind(" (")
    {
        let inner = &t[i + 2..t.len() - 1];
        let version = !inner.is_empty() && inner.chars().all(|c| c.is_ascii_digit() || c == '.');
        return (t[..i].trim_end(), version);
    }
    (t, false)
}

/// Whole title, then cut at each "…", "...", ", ", " (", " – " (longest first).
pub fn menu_name_candidates(title: &str) -> Vec<&str> {
    let t = title.trim();
    let mut out = vec![menu_app_name(t).0];
    for sep in ["\u{2026}", "...", ", ", " (", " \u{2013} ", " - "] {
        if let Some(i) = t.find(sep) {
            let head = menu_app_name(&t[..i]).0;
            if !head.is_empty() && !out.contains(&head) {
                out.push(head);
            }
        }
    }
    out
}

/// What a key does while a menu this desktop left open shows in its app.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpenMenuKey {
    /// Escape: close the menu (through accessibility).
    Close,
    /// A bare arrow: it only moves the highlight.
    Post,
    /// Anything else could run or type-select an item, a hidden one too.
    Refuse,
}

pub fn key_with_open_menu(combo: &crate::keys::KeyCombo) -> OpenMenuKey {
    use crate::keys::Key;
    if !combo.modifiers.is_empty() {
        return OpenMenuKey::Refuse;
    }
    match combo.key {
        Key::Escape => OpenMenuKey::Close,
        Key::Up | Key::Down | Key::Left | Key::Right => OpenMenuKey::Post,
        _ => OpenMenuKey::Refuse,
    }
}

/// Key as [`super::workspace::launch_submenu_titles`] keeps it.
pub fn submenu_title_key(title: &str) -> String {
    let t = title.replace('\u{a0}', " ");
    let t = t.trim();
    let t = t.strip_suffix('\u{2026}').or_else(|| t.strip_suffix("...")).unwrap_or(t);
    t.trim().to_lowercase()
}

/// Whether a desktop-opened menu's item has a launch submenu above it
/// (Services, Share, Open With..., any language); unreadable (`None`) counts.
pub fn in_opened_launch_list(path: Option<&[String]>, launch_titles: &[String]) -> bool {
    match path {
        None => true,
        Some(path) => path.iter().any(|p| launch_titles.contains(&submenu_title_key(p))),
    }
}

/// Launch list: under the Apple or app menu, or most items name apps.
pub fn is_launch_list(
    ctx: &MenuItemContext,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> bool {
    if ctx.depth < 2 {
        return false;
    }
    if matches!(ctx.top_index, Some(0 | 1)) {
        return true;
    }
    if let Some(launch) = ctx.launch {
        return launch;
    }
    siblings_name_apps(ctx.siblings, resolve)
}

/// Launch list by its titles; unknown titles count whenever anything is
/// denied (fail closed). Pure.
pub fn launch_by_items(
    titles: Option<&[String]>,
    denies_any: bool,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> bool {
    match titles {
        Some(t) => siblings_name_apps(t, resolve),
        None => denies_any,
    }
}

/// Most items name installed apps; once per menu.
pub fn siblings_name_apps(
    siblings: &[String],
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> bool {
    let named: Vec<&String> = siblings.iter().filter(|t| !t.trim().is_empty()).collect();
    let apps = named
        .iter()
        .filter(|t| resolve(menu_app_name(t).0).is_some_and(|ids| !ids.is_empty()))
        .count();
    named.len() >= 2 && apps * 2 >= named.len()
}

/// Whether the deny list blocks a menu item; `resolve` maps a display name
/// to installed bundle ids. Any menu: blocked if a named app is denied or
/// protected. In a launch list while anything is denied, an item naming no
/// app, only a version, a document or a service is blocked too.
pub fn menu_item_blocked(
    guard: &dyn crate::desktop::MenuGuard,
    ctx: &MenuItemContext,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> bool {
    menu_item_check(guard, ctx, resolve) != ItemCheck::Allowed
}

/// What [`menu_item_blocked`] decided, and why.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ItemCheck {
    Allowed,
    /// It reaches a denied or protected app.
    Blocked,
    /// Names still loading: blocked, refusal says so.
    Unknown,
    /// Place unreadable while something is denied: blocked.
    Unplaced,
}

/// [`menu_item_blocked`], telling a real block from a name not resolved yet.
pub fn menu_item_check(
    guard: &dyn crate::desktop::MenuGuard,
    ctx: &MenuItemContext,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> ItemCheck {
    let (name, version) = menu_app_name(ctx.title);
    if name.is_empty() {
        return ItemCheck::Allowed;
    }
    // Check every leading part ("System Settings…, 1 update").
    for candidate in menu_name_candidates(ctx.title) {
        if guard.app_blocked("", candidate) {
            return ItemCheck::Blocked;
        }
        match resolve(candidate) {
            // Unresolved: fail closed (protected apps apply).
            None => return ItemCheck::Unknown,
            Some(ids) if ids.iter().any(|id| guard.app_blocked(id, candidate)) => {
                return ItemCheck::Blocked;
            }
            Some(_) => {}
        }
    }
    let ids = resolve(name).unwrap_or_default();
    if guard.denies_any()
        && is_launch_list(ctx, resolve)
        && (ids.is_empty() || version || ids.len() > 1)
    {
        ItemCheck::Blocked
    } else {
        ItemCheck::Allowed
    }
}

/// A chord blocked only by unresolved names says they are loading, not
/// "the deny list". Pure.
pub fn loading_instead(why: &str, blocked_unknown: bool) -> Option<&'static str> {
    (why == REFUSE_BLOCKED && blocked_unknown).then_some(crate::menus::APP_NAMES_LOADING)
}

/// A submenu opener would open a menu over the screen.
pub fn submenu_refusal(role: &str, has_submenu: bool) -> Option<&'static str> {
    (role == "AXMenuItem" && has_submenu).then_some(
        "this menu item opens a submenu; press one of the submenu's items (they are in the tree under it)",
    )
}

/// A key-equivalent match found while searching the menus in AppKit's order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShortcutMatch {
    pub title: String,
    pub enabled: bool,
    pub blocked: bool,
    /// Title read and checked. Unchecked: blocked while anything is denied,
    /// else the key is posted unpressed, as Codex does.
    pub checked: bool,
    /// Blocked only while app names load.
    pub unknown: bool,
    /// It is blocked because an item above it could not be read.
    pub unplaced: bool,
}

/// What a shortcut does, given its matches in menu order (depth-first).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ShortcutPick {
    /// Press the match at this index.
    Press(usize),
    /// The first enabled match is blocked: AppKit would run it, so nothing runs.
    Blocked(String),
    /// Only disabled matches.
    Disabled(String),
    /// No match.
    None,
}

/// AppKit runs the first enabled match; if blocked, refuse (no fallback).
pub fn pick_shortcut(matches: &[ShortcutMatch]) -> ShortcutPick {
    if let Some((i, m)) = matches.iter().enumerate().find(|(_, m)| m.enabled) {
        return if m.blocked {
            ShortcutPick::Blocked(m.title.clone())
        } else {
            ShortcutPick::Press(i)
        };
    }
    match matches.first() {
        Some(m) => ShortcutPick::Disabled(m.title.clone()),
        None => ShortcutPick::None,
    }
}

/// NSKeyEquivalent values (default and localized) in `pbs -dump` that are
/// key equivalents; a key may read \Uf704.
pub fn service_equivalents(dump: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = dump;
    while let Some(i) = rest.find("NSKeyEquivalent") {
        rest = &rest[i + "NSKeyEquivalent".len()..];
        let after = rest.trim_start();
        let Some(after) = after.strip_prefix('=') else { continue };
        let after = after.trim_start();
        // Only a dictionary value: "{ ... }".
        let Some(body_start) = after.strip_prefix('{') else { continue };
        let (values, consumed) = dump_dict_values(body_start);
        for value in values {
            if is_key_equivalent(&value) && !out.contains(&value) {
                out.push(value);
            }
        }
        rest = &body_start[consumed..];
    }
    out
}

/// One old-style plist dict body's values (quoted strings whole) and
/// bytes used through "}".
fn dump_dict_values(body: &str) -> (Vec<String>, usize) {
    let mut values = Vec::new();
    let mut in_value = false;
    // An unquoted value's text, trimmed when stored.
    let mut bare = String::new();
    // A quoted value, verbatim (spaces, \t and \r are keys).
    let mut quoted: Option<String> = None;
    let mut chars = body.char_indices();
    let take = |bare: &mut String, quoted: &mut Option<String>, values: &mut Vec<String>| {
        match quoted.take() {
            Some(q) => values.push(q),
            None if !bare.trim().is_empty() => values.push(bare.trim().to_string()),
            None => {}
        }
        bare.clear();
    };
    while let Some((i, c)) = chars.next() {
        match c {
            '"' => {
                let mut q = String::new();
                while let Some((_, ch)) = chars.next() {
                    match ch {
                        '\\' => match chars.next().map(|(_, e)| e) {
                            Some('"') => q.push('"'),
                            Some('\\') => q.push('\\'),
                            Some('n') => q.push('\n'),
                            Some('t') => q.push('\t'),
                            Some('a') => q.push('\u{7}'),
                            Some('b') => q.push('\u{8}'),
                            Some('f') => q.push('\u{c}'),
                            Some('r') => q.push('\r'),
                            Some('v') => q.push('\u{b}'),
                            Some('U') => {
                                let hex: String = chars.clone().take(4).map(|(_, h)| h).collect();
                                match u32::from_str_radix(&hex, 16).ok().and_then(char::from_u32) {
                                    Some(x) if hex.len() == 4 => {
                                        q.push(x);
                                        for _ in 0..4 {
                                            chars.next();
                                        }
                                    }
                                    _ => q.push('U'),
                                }
                            }
                            Some(d @ '0'..='7') => {
                                let mut n = d.to_digit(8).unwrap_or(0);
                                for _ in 0..2 {
                                    match chars.clone().next() {
                                        Some((_, o @ '0'..='7')) => {
                                            n = n * 8 + o.to_digit(8).unwrap_or(0);
                                            chars.next();
                                        }
                                        _ => break,
                                    }
                                }
                                if let Some(x) = char::from_u32(n) {
                                    q.push(x);
                                }
                            }
                            Some(other) => q.push(other),
                            None => {}
                        },
                        '"' => break,
                        other => q.push(other),
                    }
                }
                if in_value {
                    quoted = Some(q);
                }
            }
            '=' => {
                in_value = true;
                bare.clear();
                quoted = None;
            }
            ';' => {
                if in_value {
                    take(&mut bare, &mut quoted, &mut values);
                }
                in_value = false;
                bare.clear();
            }
            '}' => {
                // A last entry may have no trailing ";".
                if in_value {
                    take(&mut bare, &mut quoted, &mut values);
                }
                return (values, i + 1);
            }
            other => {
                if quoted.is_none() {
                    bare.push(other);
                }
            }
        }
    }
    (values, body.len())
}

/// Marks plus one key; all marks: the last is the key.
pub fn is_key_equivalent(value: &str) -> bool {
    let keys = value.chars().filter(|c| !matches!(c, '$' | '^' | '~' | '@')).count();
    // Lone "@" is the "@" key with Command.
    keys == 1 || (keys == 0 && !value.is_empty())
}

/// Target is key, or the only standard window with no other unminimized key window.
pub fn keys_reach_target(
    is_key: bool,
    standard_windows: usize,
    target_is_standard: bool,
    other_key_window: bool,
) -> bool {
    is_key || (standard_windows <= 1 && target_is_standard && !other_key_window)
}

/// Focused inline editor (Finder rename field, edited table cell), drawn
/// as a small window over its window. Finder, macOS 27.0: no focused
/// window, main is Finder's, windows list the AXTextField (own CG window),
/// keys go to it.
#[derive(Clone, Debug, PartialEq)]
pub struct OverlayEditor {
    /// The focused element's role.
    pub role: String,
    /// Whether its AXWindow names a window other than the target.
    pub in_other_window: bool,
    /// Its frame (global points), if it could be read.
    pub frame: Option<Rect>,
}

/// Keys for `target` go to an inline editor over it: no focused window,
/// main is the target, the focused text input is in no other window and
/// lies inside its frame. A focused sheet, alert or other window never
/// passes.
pub fn keys_reach_overlay_editor(
    focused_window_present: bool,
    main_is_target: bool,
    editor: Option<&OverlayEditor>,
    target: &Rect,
) -> bool {
    let Some(editor) = editor else { return false };
    !focused_window_present
        && main_is_target
        && is_text_input(&editor.role)
        && !editor.in_other_window
        && editor.frame.as_ref().is_some_and(|f| rect_within(f, target))
}

/// `inner` inside `outer` (1 pt slack) and smaller (an editor).
pub fn rect_within(inner: &Rect, outer: &Rect) -> bool {
    const SLACK: f64 = 1.0;
    inner.width > 0.0
        && inner.height > 0.0
        && inner.x >= outer.x - SLACK
        && inner.y >= outer.y - SLACK
        && inner.x + inner.width <= outer.x + outer.width + SLACK
        && inner.y + inner.height <= outer.y + outer.height + SLACK
        && inner.width * inner.height < outer.width * outer.height
}

/// Where keys go for an id naming an [`OverlayEditor`].
pub fn overlay_editor_window_hint(id: u32, role: &str, over: Option<u32>) -> String {
    // "AXTextField" -> "text field".
    let mut what = String::new();
    for c in role.strip_prefix("AX").unwrap_or(role).chars() {
        if c.is_uppercase() && !what.is_empty() {
            what.push(' ');
        }
        what.extend(c.to_lowercase());
    }
    match over {
        Some(over) => format!(
            "window {id} is an inline editor (a {what} the app draws over window {over}), not a window of its own; it has the app's keyboard focus, so type_text or press_key with window_id {over} type into it (Return applies it, Escape cancels it)"
        ),
        None => format!(
            "window {id} is an inline editor (a {what} the app draws over one of its windows), not a window of its own; type_text or press_key on the window it lies over type into it"
        ),
    }
}

/// Whether set_value focuses a native text field first: an unedited
/// AppKit field takes AXValue but skips its end-of-editing handler, so
/// e.g. Finder's Get Info name never applies, even via AXConfirm (macOS
/// 27.0). Not for web content or the person's app; only unfocused fields
/// offering AXConfirm.
pub fn focus_before_value_write(
    role: &str,
    web: bool,
    persons_app: bool,
    focused: Option<bool>,
    has_confirm: bool,
) -> bool {
    !web && !persons_app && role == "AXTextField" && focused == Some(false) && has_confirm
}

/// The note when set_value focused the field first.
pub const FOCUSED_FOR_EDIT: &str = "the field was given focus first, so it is being edited with the value; an app that applies a field only when editing ends (a name in a Get Info window, a setting) applies it on perform_action confirm on the field, or press_key Tab";

/// One step of stepping a value toward `target`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Step {
    /// Keep stepping from `next`.
    Continue,
    /// The value did not move: the end of the range.
    AtEnd,
    /// Overshot; `back`: previous value was nearer.
    Passed { back: bool },
    /// The step moved away from the target.
    Away,
}

pub fn step_outcome(current: f64, next: f64, target: f64, going_up: bool) -> Step {
    if (next - current).abs() < f64::EPSILON {
        return Step::AtEnd;
    }
    if (next > current) != going_up {
        return Step::Away;
    }
    let passed = if going_up { next > target } else { next < target };
    if passed {
        return Step::Passed { back: (next - target).abs() > (current - target).abs() };
    }
    Step::Continue
}

/// Stepping ended uncapped within one step of the target.
pub fn step_confirmed(capped: bool, read: f64, target: f64, min: f64, max: f64) -> bool {
    !capped && step_reached(read, target, min, max)
}

/// One node kept by [`breadth_first`] and its parent's slot.
pub struct BfsSlot<N> {
    pub node: N,
    pub parent: Option<usize>,
}

/// BFS within `budget` nodes, `max_depth`; `visit` returns children or
/// None (prune). The bool: the walk was cut short.
pub fn breadth_first<N>(
    root: N,
    budget: usize,
    max_depth: usize,
    mut visit: impl FnMut(&N, usize) -> Option<Vec<N>>,
) -> (Vec<BfsSlot<N>>, bool) {
    let mut slots: Vec<BfsSlot<N>> = Vec::new();
    let mut truncated = false;
    let mut queue = std::collections::VecDeque::new();
    queue.push_back((root, None::<usize>, 0usize));
    while let Some((node, parent, depth)) = queue.pop_front() {
        if slots.len() >= budget {
            truncated = true;
            break;
        }
        let Some(children) = visit(&node, depth) else { continue };
        let slot = slots.len();
        slots.push(BfsSlot { node, parent });
        if children.is_empty() {
            continue;
        }
        if depth + 1 >= max_depth {
            truncated = true;
            continue;
        }
        for child in children {
            queue.push_back((child, Some(slot), depth + 1));
        }
    }
    (slots, truncated)
}

/// How much of the ANSI key codes in keymap.rs a keyboard layout keeps.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Layout {
    /// Every character key (U.S., ABC and their variants).
    Ansi,
    /// Letters and unshifted digits only (British Shift-3 is £).
    LettersDigits,
    /// Unknown, or letters elsewhere (German, French, Dvorak).
    Other,
}

/// No ID: U.S. only on a default install (no enabled sources);
/// else unknown (fails closed).
pub fn layout_of(input_source_id: Option<&str>, enabled_sources_recorded: bool) -> Layout {
    match input_source_id {
        None if !enabled_sources_recorded => Layout::Ansi,
        None => Layout::Other,
        Some(
            "com.apple.keylayout.US"
            | "com.apple.keylayout.ABC"
            | "com.apple.keylayout.USExtended"
            | "com.apple.keylayout.USInternational-PC"
            | "com.apple.keylayout.Australian"
            | "com.apple.keylayout.Canadian",
        ) => Layout::Ansi,
        Some(
            "com.apple.keylayout.British"
            | "com.apple.keylayout.British-PC"
            | "com.apple.keylayout.Irish"
            | "com.apple.keylayout.IrishExtended",
        ) => Layout::LettersDigits,
        Some(_) => Layout::Other,
    }
}

/// An `AppleSelectedInputSources`/`AppleEnabledInputSources` entry.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct InputSourceEntry {
    pub kind: Option<String>,
    pub layout_name: Option<String>,
}

/// Layout ID when HIToolbox lacks `AppleCurrentKeyboardLayoutInputSourceID`
/// (written only after a switch): the one selected layout, else the one
/// enabled. None (fails closed) on any input method or several layouts. A
/// name unlike its ID's last part (`U.S.` vs `US`) fails in `layout_of`.
pub fn layout_id_from_sources(
    selected: &[InputSourceEntry],
    enabled: &[InputSourceEntry],
) -> Option<String> {
    let layout = |e: &InputSourceEntry| e.kind.as_deref() == Some("Keyboard Layout");
    // Emoji & Symbols and other palettes do not type keys.
    let method =
        |e: &InputSourceEntry| !layout(e) && e.kind.as_deref() != Some("Non Keyboard Input Method");
    if selected.iter().chain(enabled).any(method) {
        return None;
    }
    let list = if selected.iter().any(layout) { selected } else { enabled };
    let mut layouts = list.iter().filter(|e| layout(e));
    let only = layouts.next()?;
    if layouts.next().is_some() {
        return None;
    }
    let name = only.layout_name.as_deref()?;
    let id = match name {
        "U.S." => "US",
        other => other,
    };
    Some(format!("com.apple.keylayout.{id}"))
}

/// Arrows, F-keys, Return etc. match every layout; letters and unshifted
/// digits need ANSI positions; the rest the full ANSI layout.
pub fn layout_places(key: &crate::keys::Key, shift: bool, layout: Layout) -> bool {
    use crate::keys::Key;
    match key {
        Key::Char(c) if c.is_ascii_alphabetic() => layout != Layout::Other,
        Key::Char(c) if c.is_ascii_digit() => {
            layout == Layout::Ansi || (layout == Layout::LettersDigits && !shift)
        }
        Key::Char(_) => layout == Layout::Ansi,
        _ => true,
    }
}

/// Action for a Cmd/Ctrl/Option or F-key chord after menu search.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChordAction {
    /// Press the matched menu item (its index) through AX; no key is posted.
    PressItem(usize),
    /// Post the chord as key events.
    Post,
    /// Refuse, with why.
    Refuse(&'static str),
}

/// Inputs to the chord decision, one tested place; layout and Services
/// facts are read only if `needs_key_checks`.
#[derive(Clone, Debug)]
pub struct ChordFacts<'a> {
    /// Menu order; background stops at the first enabled one.
    pub matches: &'a [ShortcutMatch],
    /// The menu search saw every item (no AX error, no branch cut).
    pub complete: bool,
    pub background: bool,
    pub denies_any: bool,
    /// `layout_places` holds for the key.
    pub layout_known: bool,
    /// Whether the chord is a registered Services shortcut.
    pub is_service: ServiceCheck,
}

pub const REFUSE_TOO_DEEP: &str = "this app's menus could not all be read to check this shortcut against the Computer Use deny list; use the app's menu items in the tree";
pub const REFUSE_LAYOUT: &str = "this shortcut cannot be checked against the Computer Use deny list on this keyboard layout; use the app's menu items in the tree";
pub const REFUSE_SERVICES_UNREAD: &str = "the Services shortcuts (`pbs -dump`) could not be read within 7 s, so this chord, which a Service might take, was not posted; use the app's menu items in the tree";
pub const REFUSE_SERVICE: &str = "this shortcut runs a Service, which can hand the selection to an app on the Computer Use deny list; use the app's menu items in the tree";
pub const REFUSE_BLOCKED: &str =
    "the menu item for this shortcut would reach an app on the Computer Use deny list";

/// AppKit tries the key view's performKeyEquivalent, then the menus
/// (first enabled item, revalidated at key time), then Services;
/// posted chords keep Shift (press_keys). Held to the deny list:
/// - Foreground: post when nothing is blocked and, if anything is denied,
///   the walk was complete, the key is placed and no Service has it.
/// - Else, first enabled match unblocked: press it via AX (always in the
///   background: its key view skips key equivalents); no Service runs.
/// - First enabled match blocked, or only disabled ones and one blocked:
///   refuse, even with nothing denied (protected apps).
/// - Otherwise post (same checks while anything is denied).
///
/// With nothing denied an incomplete walk posts; refusing would block
/// unmatched chords in deep-menu apps.
pub fn decide_chord(f: &ChordFacts) -> ChordAction {
    let any_blocked = f.matches.iter().any(|m| m.blocked);
    let checks_pass = |f: &ChordFacts| {
        !f.denies_any || (f.complete && f.layout_known && f.is_service == ServiceCheck::NoMatch)
    };
    if !f.background && !any_blocked && checks_pass(f) {
        return ChordAction::Post;
    }
    match pick_shortcut(f.matches) {
        ShortcutPick::Press(i) if !f.matches[i].checked => return ChordAction::Post,
        ShortcutPick::Press(i) => return ChordAction::PressItem(i),
        ShortcutPick::Blocked(_) => return ChordAction::Refuse(REFUSE_BLOCKED),
        ShortcutPick::Disabled(_) | ShortcutPick::None => {}
    }
    if any_blocked {
        return ChordAction::Refuse(REFUSE_BLOCKED);
    }
    if !f.denies_any {
        return ChordAction::Post;
    }
    if !f.complete {
        return ChordAction::Refuse(REFUSE_TOO_DEEP);
    }
    if !f.layout_known {
        return ChordAction::Refuse(REFUSE_LAYOUT);
    }
    match f.is_service {
        ServiceCheck::Unread => ChordAction::Refuse(REFUSE_SERVICES_UNREAD),
        ServiceCheck::Match => ChordAction::Refuse(REFUSE_SERVICE),
        ServiceCheck::NoMatch => ChordAction::Post,
    }
}

/// Matches exist, none blocked or enabled (no key window disables all).
pub fn needs_menu_validation(matches: &[ShortcutMatch]) -> bool {
    !matches.is_empty() && !matches.iter().any(|m| m.blocked || m.enabled)
}

/// Something denied, nothing blocked, and foreground or no enabled
/// match: the chords posted if the checks pass.
pub fn needs_key_checks(matches: &[ShortcutMatch], denies_any: bool, background: bool) -> bool {
    denies_any
        && !matches.iter().any(|m| m.blocked)
        && (!background || !matches.iter().any(|m| m.enabled))
}

/// Whether a chord is a Services shortcut.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ServiceCheck {
    NoMatch,
    Match,
    /// The Services shortcuts have not been read.
    Unread,
}
