//! Typing into web content: focus, caret and value writes.

#[allow(unused_imports)]
use super::*;

/// appended to the value. `None` when the element takes neither.
/// How long the app gets to report an element focused after the AX focus
/// write, before keys are posted to it.
pub(super) const FOCUS_WAIT: std::time::Duration = std::time::Duration::from_millis(400);

/// Whether typing into web content may fall back to a value write when the
/// focus guard cannot prove focus, read before the focus write without
/// moving anything (no scroll): in the person's app only where their caret
/// is not (checked in the input lock at the write), never text with control characters (Enter,
/// Tab: those are keys, and no keys are sent this way), and only a plain
/// text input ([`roles::web_value_gate_but_view`]): never a password field,
/// a rich editor, a text area, or a tiny or hidden proxy (a terminal's or a
/// code editor's input helper), whose value is not the content. A field out
/// of view is scrolled into view only when the fallback is taken.
pub(in crate::platform::macos) fn web_value_eligible(
    t: &Target,
    el: &Ax,
    text: &str,
) -> Result<roles::WebField, &'static str> {
    if text.chars().any(char::is_control) {
        return Err(
            "this web field could not be focused for keys in the background, and the text has Enter, Tab or other keys, which are never typed into its value; send the plain text, then press the keys with delivery foreground",
        );
    }
    let field =
        crate::reread::reread(crate::reread::REREAD_WAIT, || web_field(el, &t.window.frame))
            .ok_or(roles::WEB_FIELD_UNREAD)?;
    roles::web_value_gate_but_view(&field, roles::SecureField::Refuse)?;
    Ok(field)
}

/// Typing into web content whose focus the guard could not prove (the field
/// passed [`web_value_eligible`]): the text goes into the field's value at its
/// selection through accessibility (no keystrokes, so the page's key
/// handlers do not run), read back as exactly the value it should make. An
/// unreadable value or selection writes nothing.
pub(in crate::platform::macos) fn web_value_write(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    text: &str,
    field: &roles::WebField,
) -> DResult<ActionOutcome> {
    let nothing = |note: &str| {
        let mut out = ActionOutcome::delivered("ax_web_value");
        out.note = note.into();
        Ok(out)
    };
    if text.is_empty() {
        return nothing("no text to write");
    }
    // A field the page is scrolled past is scrolled into view (never in
    // the person's app), then held to the whole gate.
    let (field, scrolled) = web_field_in_view(d, t, el, field.clone(), roles::SecureField::Refuse);
    let Some(field) = field else {
        return Err(DesktopError::Unsupported(roles::WEB_FIELD_UNREAD.into()));
    };
    roles::web_value_gate(Some(&field), roles::SecureField::Refuse)
        .map_err(|why| DesktopError::Unsupported(why.into()))?;
    // Read, decided and written inside the app's input lock; the value
    // and selection are read again right before the write. A field that
    // changed or did not answer in between (nothing was written) is decided
    // again from fresh reads, for up to REREAD_WAIT.
    let started = std::time::Instant::now();
    let mut step = crate::reread::FIRST_STEP;
    let gated = loop {
        let gated = persons_caret_write(d, t, el, false, || -> Option<WebWrite> {
            let before = readback::Known::value(el)?;
            let range = el.try_selected_range().ok()??;
            let Some(new_value) =
                roles::insert_at(before.get(), text, range.location, range.length)
            else {
                return Some(WebWrite::OutOfRange);
            };
            let cf = Cf::string(&new_value)?;
            let check = readback::Check::value_from(
                el,
                &before,
                readback::Wanted::from_request(new_value.clone()),
                0.0,
            );
            // Changed since the first read: nothing written.
            let again = readback::Known::value(el)?;
            if again.get() != before.get() || el.try_selected_range().ok()?? != range {
                return Some(WebWrite::Changed);
            }
            // Safari writes a text field's AXValue into whichever field holds
            // the page's focus: only while this one does.
            if !roles::holds_page_focus(el.try_bool("AXFocused").ok()?) {
                return Some(WebWrite::NotFocused);
            }
            let error = el.set("AXValue", &cf).err();
            if error.is_none() {
                let caret = super::super::sys::CFRange {
                    location: range.location + text.encode_utf16().count() as isize,
                    length: 0,
                };
                let _ = el.set_selected_range(caret);
            }
            Some(WebWrite::Wrote {
                new_value,
                check,
                at: range.location,
                replaced: range.length,
                error,
            })
        })?;
        let unwritten = matches!(
            &gated,
            CaretWrite::Wrote { value: None | Some(WebWrite::Changed), moved_onto: false }
        );
        if !unwritten || started.elapsed() >= crate::reread::REREAD_WAIT {
            break gated;
        }
        std::thread::sleep(step);
        step = (step * 2).min(crate::reread::MAX_STEP);
    };
    let CaretWrite::Wrote { value: written, moved_onto } = gated else {
        return Err(DesktopError::Unsupported(roles::CARET_ON_TARGET.into()));
    };
    let Some(written) = written else {
        return nothing(
            "the web field's value or selection could not be read, so nothing was written and no keys were posted",
        );
    };
    let (new_value, check, at, replaced, error) = match written {
        WebWrite::Wrote { new_value, check, at, replaced, error } => {
            (new_value, check, at, replaced, error)
        }
        WebWrite::Changed => {
            return nothing(
                "the field kept changing while it was read for over a second (the page rewrites it), so nothing was written; take a screenshot to see what changes it",
            );
        }
        WebWrite::OutOfRange => {
            return nothing("the field's selection lies outside its value, so nothing was written");
        }
        WebWrite::NotFocused => return nothing(WEB_NOT_FOCUSED),
    };
    if let Some(e) = error
        && roles::write_not_applied(e)
    {
        return Err(ax_error(e, "the web field's value write"));
    }
    // The page puts a value write into the field holding its focus: focus
    // that moved since the check may have taken the text elsewhere.
    let kept = kept_page_focus(el) && !moved_onto;
    let read = el.try_value_text().ok().flatten();
    let shows = read.as_deref() == Some(new_value.as_str());
    let mut out = if error.is_none() && kept && shows {
        ActionOutcome::confirmed("ax_web_value")
    } else {
        ActionOutcome::delivered("ax_web_value")
    }
    .showing("text");
    out.note = match error {
        // The read-back (and the engine's) still tells whether it applied.
        Some(e) => format!(
            "the value write returned accessibility error {e}; it may have applied; nothing more was sent"
        ),
        None if moved_onto => CARET_MOVED_ONTO.into(),
        None if !kept => "the page's focus moved away from the field around the value write, so the text may have gone into another field; nothing more was sent".into(),
        None if shows => roles::web_value_note(at, replaced, field.limited, scrolled),
        None => "a value write was made, and the field did not read back the text right after it (the read-back after the settle decides); nothing more was sent".into(),
    };
    // A field that lost focus may have taken nothing: no read-back claim.
    if !kept {
        out.expect = d.keep_check(None);
        out = out.at(field.center);
        return Ok(out);
    }
    out.expect = d.keep_check(Some(check));
    out = out.at(field.center);
    Ok(out)
}

/// What the web value write came to (inside the input lock).
pub(super) enum WebWrite {
    /// The write was made; `error` when it returned one.
    Wrote {
        new_value: String,
        check: readback::Check,
        at: isize,
        replaced: isize,
        error: Option<super::super::sys::AXError>,
    },
    /// The value or selection changed between the reads: nothing written.
    Changed,
    /// The selection lies outside the value: nothing written.
    OutOfRange,
    /// The field did not hold the page's focus: nothing written.
    NotFocused,
}

/// The note when a web field does not hold its page's focus at the write.
pub(super) const WEB_NOT_FOCUSED: &str = "the web field did not hold its page's focus, and the page would put a value write into the field that does, so nothing was written";

/// How long a web field gets to come into view after AXScrollToVisible.
pub(super) const SCROLL_WAIT: std::time::Duration = std::time::Duration::from_millis(400);

/// `field` (read by [`web_field`]), scrolled into view first when the page
/// is scrolled past it and it passes every other rule of the gate
/// ([`roles::scroll_into_view_first`]). Never in the person's app (it would
/// scroll the page they are looking at): there the field is returned as it
/// is, and the gate refuses it for being out of view. The field as read
/// again (`None`: a read failed) and whether it was scrolled.
pub(super) fn web_field_in_view(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    field: roles::WebField,
    secure: roles::SecureField,
) -> (Option<roles::WebField>, bool) {
    if !roles::scroll_into_view_first(&field, secure) {
        return (Some(field), false);
    }
    // The person's app is read inside the lock, right before the scroll.
    let scrolled = ax_unprimed(t.window.pid, || {
        !d.is_persons_app(t) && el.perform("AXScrollToVisible").is_ok()
    });
    if !matches!(scrolled, Ok(true)) {
        return (Some(field), false);
    }
    let mut now = None;
    super::super::menus::wait_for(SCROLL_WAIT, || {
        now = web_field(el, &t.window.frame);
        now.as_ref().is_some_and(|f| f.on_screen)
    });
    (now, true)
}

/// Whether `el` still holds its page's focus ([`roles::kept_focus`]): its
/// own AXFocused, and its web area's focused element where readable.
pub(super) fn kept_page_focus(el: &Ax) -> bool {
    let own = el.try_bool("AXFocused").ok().flatten();
    let area = web_area_of(el)
        .and_then(|a| a.try_element("AXFocusedUIElement").ok().flatten())
        .map(|f| f.same(el));
    roles::kept_focus(own, area)
}

/// Where the person's caret is relative to `el` in `t`'s app, read
/// strictly ([`roles::Caret`]): the app's AXFocusedUIElement, and whether
/// it is `el`, an ancestor of it, or inside it. Called inside the input
/// lock right before a write.
pub(super) fn persons_caret(t: &Target, el: &Ax) -> roles::Caret {
    let Some(app) = Ax::application(t.window.pid) else { return roles::Caret::Unread };
    let Ok(Some(focused)) = app.try_element("AXFocusedUIElement") else {
        return roles::Caret::Unread;
    };
    let within = |inner: &Ax, outer: &Ax| -> Option<bool> {
        let mut current = inner.clone();
        for _ in 0..64 {
            if current.same(outer) {
                return Some(true);
            }
            match current.try_element("AXParent").ok()? {
                Some(parent) => current = parent,
                None => return Some(false),
            }
        }
        None
    };
    // The field's own focus counts too (a field can hold the caret while
    // the app names its window).
    match el.try_bool("AXFocused") {
        Ok(Some(true)) => return roles::Caret::OnTarget,
        Ok(_) => {}
        Err(_) => return roles::Caret::Unread,
    }
    if focused.same(el) {
        return roles::Caret::OnTarget;
    }
    // A focused window or application holds no caret; another container of
    // the field may hold it on the field.
    let Ok(Some(role)) = focused.try_string("AXRole") else { return roles::Caret::Unread };
    match (within(el, &focused), within(&focused, el)) {
        (Some(true), _) if !roles::container_holds_caret(&role) => roles::Caret::Elsewhere,
        (Some(true), _) | (_, Some(true)) => roles::Caret::OnTarget,
        (Some(false), Some(false)) => roles::Caret::Elsewhere,
        _ => roles::Caret::Unread,
    }
}

/// What a targeted write into a field came to under
/// [`persons_caret_write`].
pub(super) enum CaretWrite<T> {
    /// The write ran; `moved_onto` when, in the person's app, their caret
    /// was on the field right after it.
    Wrote { value: T, moved_onto: bool },
    /// In the person's app, their caret was on the field (or unreadable),
    /// or the write would move it there: nothing written.
    Refused,
}

/// The one gate every targeted write into a field (its value, selected
/// text, selection or focus) goes through: inside the app's input lock
/// (no other session's key-in-app scope open), and, when the app is the
/// person's (read inside the lock), only where their caret is not
/// ([`persons_caret`], fail closed). A write that moves the caret (`moves`:
/// a focus write) is never made in the person's app. After the write the
/// caret is read again: on the field now, `moved_onto` (#13742: targeted
/// writes into a field that is not where the person's caret is stay
/// allowed).
pub(super) fn persons_caret_write<T>(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    moves: bool,
    write: impl FnOnce() -> T,
) -> DResult<CaretWrite<T>> {
    ax_unprimed(t.window.pid, || {
        let persons = d.is_persons_app(t);
        if persons && (moves || !roles::caret_allows_write(persons_caret(t, el))) {
            return CaretWrite::Refused;
        }
        let value = write();
        // The app may have become the person's during the write.
        let moved_onto = d.is_persons_app(t) && persons_caret(t, el) != roles::Caret::Elsewhere;
        CaretWrite::Wrote { value, moved_onto }
    })
}

/// What a result after a focus write adds: that the field was given focus
/// first (nothing when no focus write was made).
pub(super) fn focus_note(written: bool) -> &'static str {
    if written { "; the field was given focus in its page through accessibility first" } else { "" }
}

/// The note when the person's caret was on the field right after a write.
pub(super) const CARET_MOVED_ONTO: &str = "the person's caret was on the field right after the write (they may have moved to it), so the write may have changed text under their caret; nothing more was sent";

/// The nearest AXWebArea above `el`, if the walk finds one.
pub(super) fn web_area_of(el: &Ax) -> Option<Ax> {
    let mut current = el.try_element("AXParent").ok()??;
    for _ in 0..64 {
        let role = current.try_string("AXRole").ok()??;
        if role == "AXWebArea" {
            return Some(current);
        }
        if matches!(role.as_str(), "AXWindow" | "AXApplication") {
            return None;
        }
        current = current.try_element("AXParent").ok()??;
    }
    None
}

/// The facts the web value gate reads ([`roles::web_value_gate`]), read
/// strictly; `None` when a read failed.
pub(super) fn web_field(el: &Ax, window: &Rect) -> Option<roles::WebField> {
    let role = el.try_string("AXRole").ok()??;
    let subrole = el.try_string("AXSubrole").ok()?;
    let frame = el.frame()?;
    let kids = el.try_count("AXChildren").ok()?;
    let hidden = el.try_bool("AXHidden").ok()?.unwrap_or(false);
    // A length limit, where the web content exposes one (Safari on macOS 27.0.1 does not).
    let limited = matches!(el.try_number("AXMaxLength"), Ok(Some(n)) if n > 0.0);
    Some(roles::WebField {
        kind: roles::web_kind(&role, kids),
        secure: roles::is_secure(&role, subrole.as_deref()),
        width: frame.width,
        height: frame.height,
        on_screen: frame.intersects(window),
        hidden,
        limited,
        center: roles::center(&frame),
    })
}

/// The facts the focus guard reads before the focus write.
pub(super) struct FocusBefore {
    /// The target's own AXFocused.
    pub(super) own: Option<bool>,
}

impl FocusBefore {
    /// `None` when the target's focus cannot be read (no keys then).
    pub(super) fn read(el: &Ax) -> Option<FocusBefore> {
        Some(FocusBefore { own: el.try_bool("AXFocused").ok()? })
    }
}

/// The element just outside the web content `el` is in (the host view of
/// its web area), and how many web areas the walk passed (more than one:
/// an iframe or a nested web view). `None`: the walk failed.
pub(super) fn web_host(el: &Ax) -> Option<(Option<Ax>, usize)> {
    let mut areas = 0;
    let mut host = None;
    let mut current = el.clone();
    for _ in 0..64 {
        let role = current.try_string("AXRole").ok()??;
        if matches!(role.as_str(), "AXWindow" | "AXApplication") {
            return Some((host, areas));
        }
        let parent = current.try_element("AXParent").ok()??;
        if role == "AXWebArea" {
            areas += 1;
            host = Some(parent.clone());
        }
        current = parent;
    }
    None
}

/// Whether the app has a sheet open, or more than one standard window that
/// keys could reach (read strictly; `None`: unreadable).
pub(super) fn other_key_targets(app: &Ax) -> Option<bool> {
    let windows = app.try_elements("AXWindows").ok()?;
    let mut standard = 0;
    for w in &windows {
        if w.try_string("AXSubrole").ok()?.as_deref() == Some("AXStandardWindow")
            && w.try_bool("AXMinimized").ok()? != Some(true)
        {
            standard += 1;
        }
        for c in w.try_elements("AXChildren").ok()? {
            if c.try_string("AXRole").ok()?.as_deref() == Some("AXSheet") {
                return Some(true);
            }
        }
    }
    Some(standard > 1)
}

/// Whether focus is on the target within [`FOCUS_WAIT`], by
/// [`roles::focus_guard`]: the app naming the target; or, when the app
/// names no focused element, the target's own focus turned false to true by
/// the write, its web host view focused (web content), no iframe, and no
/// sheet or second window that could have the keys. Then the host's focus
/// must hold for a moment before keys are posted. Every read is strict.
pub(super) fn wait_focused(d: &MacDesktop, t: &Target, el: &Ax, before: &FocusBefore) -> bool {
    let Ok((app, _)) = d.ax_window(t) else { return false };
    let host = match web_host(el) {
        Some(h) => h,
        None => return false,
    };
    let in_web = host.1 > 0;
    let read = || -> Option<roles::FocusFacts> {
        let app_focus = app.try_element("AXFocusedUIElement").ok()?;
        let focused_window = app.try_element("AXFocusedWindow").ok()?;
        Some(roles::FocusFacts {
            app_names_target: app_focus.as_ref().map(|f| f.same(el)),
            own_before: before.own,
            own_after: el.try_bool("AXFocused").ok()?,
            in_web,
            web_areas: host.1,
            host_focused: match &host.0 {
                Some(h) => h.try_bool("AXFocused").ok()?,
                None => None,
            },
            no_focused_window: focused_window.is_none(),
            other_targets: if focused_window.is_none() { other_key_targets(&app)? } else { false },
        })
    };
    let ok = || read().is_some_and(|f| roles::focus_guard(&f));
    if !(ok() || super::super::menus::wait_for(FOCUS_WAIT, ok)) {
        return false;
    }
    // Settled: the host view (web content) keeps its focus over two reads.
    match &host.0 {
        Some(h) if in_web => {
            let focused = || h.try_bool("AXFocused").ok().flatten() == Some(true);
            let mut streak = 0;
            super::super::menus::wait_for(FOCUS_SETTLE, || {
                streak = if focused() { streak + 1 } else { 0 };
                streak >= 2
            })
        }
        _ => true,
    }
}

/// Asks a Chromium app (a browser, or an app that embeds Chromium pages:
/// cmux's agent chats) to show its pages to accessibility
/// ([`roles::web_accessibility_attribute`]), once per process, and waits
/// (at most [`WEB_TREE_WAIT`]) for `win`'s web content to appear. It
/// changes no focus, window or front app: it is what a screen reader asks.
pub(in crate::platform::macos) fn show_web_content(t: &Target, win: &Ax) {
    static DONE: std::sync::OnceLock<std::sync::Mutex<std::collections::HashSet<i32>>> =
        std::sync::OnceLock::new();
    let pid = t.window.pid;
    let Some(attr) = roles::web_accessibility_attribute(app_bundle(t).as_deref()) else {
        return;
    };
    {
        let mut done = DONE.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner());
        if !done.insert(pid) {
            return;
        }
    }
    let (Some(app), Some(yes)) = (Ax::application(pid), Cf::boolean(true)) else { return };
    // Chromium answers "cannot complete" and turns it on all the same.
    let _ = app.set(attr, &yes); // caret-gate: not a field write (the app attribute a screen reader sets)
    super::super::menus::wait_for(WEB_TREE_WAIT, || has_web_content(win));
}

/// Whether `t`'s app draws its pages with Chromium, which paints (and
/// builds the page tree of) no window hidden under its other windows.
pub(in crate::platform::macos) fn chromium(t: &Target) -> bool {
    roles::web_accessibility_attribute(app_bundle(t).as_deref()).is_some()
}

/// Waits (at most [`UNCOVER_WAIT`]) for a window just uncovered to paint
/// its page and show it to accessibility, then one more frame for the paint.
pub(in crate::platform::macos) fn wait_web_content(win: &Ax) {
    if super::super::menus::wait_for(UNCOVER_WAIT, || has_web_content(win)) {
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
}

/// How long an uncovered Chromium window gets to paint (about 1.5 s live).
pub(super) const UNCOVER_WAIT: std::time::Duration = std::time::Duration::from_millis(3000);

/// Whether `win` holds a web area with content (bounded walk).
pub(super) fn has_web_content(win: &Ax) -> bool {
    let mut queue = std::collections::VecDeque::from([win.clone()]);
    let mut seen = 0usize;
    while let Some(node) = queue.pop_front() {
        seen += 1;
        if seen > OTHER_WEB_VIEWS_WALK {
            return false;
        }
        if node.try_string("AXRole").ok().flatten().as_deref() == Some("AXWebArea") {
            if node.try_count("AXChildren").unwrap_or(0) > 0 {
                return true;
            }
            continue;
        }
        queue.extend(node.try_elements("AXChildren").unwrap_or_default());
    }
    false
}

/// How long a Chromium window gets to show its page after
/// [`show_web_content`] turned it on (about 1 s live).
pub(super) const WEB_TREE_WAIT: std::time::Duration = std::time::Duration::from_millis(2500);

/// How a web field was given its page's focus in a background app.
pub(super) struct WebFocus {
    /// A focus or caret write was made (taken or not).
    pub(super) written: bool,
    /// The field held its page's focus afterwards.
    pub(super) focused: bool,
}

/// Gives a web field of a background app its page's focus without the app
/// activating itself ([`roles::web_focus_write`]): Chromium takes an
/// `AXFocused` write; elsewhere (WebKit) a caret at the end of the field's
/// text moves the page's focus. Through the caret gate (never in the
/// person's app). A field already focused is left as it is (its caret
/// too). `None`: the field's focus or text could not be read.
pub(super) fn web_focus(d: &MacDesktop, t: &Target, el: &Ax) -> DResult<Option<WebFocus>> {
    let Ok(own) = el.try_bool("AXFocused") else { return Ok(None) };
    let held = || roles::holds_page_focus(el.try_bool("AXFocused").ok().flatten());
    if own == Some(true) {
        return Ok(Some(WebFocus { written: false, focused: true }));
    }
    let how = roles::web_focus_write(roles::web_engine(app_bundle(t).as_deref()));
    // The caret goes after the field's text, read strictly. Chromium takes
    // the AXFocused write first, then the caret too: a rich editor
    // (ProseMirror, Lexical) gets a selection of its own that way, and its
    // beforeinput events (live, Chrome 157: without the caret Lexical
    // dropped the keys once the address bar had held the keyboard).
    let Ok(text) = el.try_value_text() else { return Ok(None) };
    let at = super::super::sys::CFRange {
        location: roles::caret_at_end(&text.unwrap_or_default()),
        length: 0,
    };
    let wrote = match persons_caret_write(d, t, el, true, || match how {
        roles::WebFocusWrite::Focused => {
            let focused = Cf::boolean(true).is_some_and(|yes| el.set("AXFocused", &yes).is_ok());
            if focused {
                let _ = el.set_selected_range(at);
            }
            focused
        }
        roles::WebFocusWrite::Caret => el.set_selected_range(at).is_ok(),
    })? {
        CaretWrite::Wrote { value, .. } => value,
        CaretWrite::Refused => {
            return Ok(Some(WebFocus { written: false, focused: false }));
        }
    };
    let focused = wrote && (held() || super::super::menus::wait_for(FOCUS_WAIT, held));
    Ok(Some(WebFocus { written: true, focused }))
}

/// Where `t`'s app's focused element is relative to `el` and its web area
/// `area` (read strictly; `None`: unread).
pub(super) fn app_focus_of(app: &Ax, el: &Ax, area: Option<&Ax>) -> Option<roles::AppFocus> {
    let Some(focused) = app.try_element("AXFocusedUIElement").ok()? else {
        return Some(roles::AppFocus::Nothing);
    };
    if focused.same(el) {
        return Some(roles::AppFocus::Target);
    }
    let Some(area) = area else { return Some(roles::AppFocus::Outside) };
    let mut current = focused;
    for _ in 0..64 {
        if current.same(area) {
            return Some(roles::AppFocus::InPage);
        }
        match current.try_element("AXParent").ok()? {
            Some(parent) => current = parent,
            None => return Some(roles::AppFocus::Outside),
        }
    }
    None
}

/// Whether `win` holds a web area other than `area` and the ones inside it
/// (read strictly, bounded; `None`: unread or too large to walk).
pub(super) fn other_web_views(win: &Ax, area: &Ax) -> Option<bool> {
    let mut queue = std::collections::VecDeque::from([win.clone()]);
    let mut seen = 0usize;
    while let Some(node) = queue.pop_front() {
        seen += 1;
        if seen > OTHER_WEB_VIEWS_WALK {
            return None;
        }
        if node.try_string("AXRole").ok()?.as_deref() == Some("AXWebArea") {
            if !node.same(area) {
                return Some(true);
            }
            // The page's own frames are its business: not walked.
            continue;
        }
        queue.extend(node.try_elements("AXChildren").ok()?);
    }
    Some(false)
}

/// The most elements [`other_web_views`] reads (outside web content: a
/// browser window's chrome has a few hundred).
pub(super) const OTHER_WEB_VIEWS_WALK: usize = 4000;

/// The web keys guard's facts for `el` ([`roles::web_keys_guard`]).
pub(super) fn web_key_facts(d: &MacDesktop, t: &Target, el: &Ax) -> Option<roles::WebKeyFacts> {
    let (app, win) = d.ax_window(t).ok()?;
    let (_, areas) = web_host(el)?;
    let area = web_area_of(el);
    let focused_window = app.try_element("AXFocusedWindow").ok()?;
    Some(roles::WebKeyFacts {
        own: el.try_bool("AXFocused").ok()?,
        app_focus: app_focus_of(&app, el, area.as_ref()),
        web_areas: areas,
        other_web_views: area.as_ref().and_then(|a| other_web_views(&win, a)),
        no_focused_window: focused_window.is_none(),
        other_targets: if focused_window.is_none() { other_key_targets(&app)? } else { false },
    })
}

/// Gives a background app's web field its page's focus ([`web_focus`]) and
/// decides whether keys posted to the app reach it
/// ([`roles::web_keys_guard`], read until it holds over two reads, at most
/// [`FOCUS_WAIT`] plus [`FOCUS_SETTLE`]). `Ok(Ok(written))` keys may go;
/// `Ok(Err((why, written)))` they may not; `written`: a focus or caret
/// write was made.
pub(super) fn web_keys_ready(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
) -> DResult<Result<bool, (String, bool)>> {
    let Some(focus) = web_focus(d, t, el)? else {
        return Ok(Err((roles::WEB_FIELD_UNREAD.into(), false)));
    };
    if !focus.focused {
        return Ok(Err(("the field did not take its page's focus".into(), focus.written)));
    }
    let check = || match web_key_facts(d, t, el) {
        Some(f) => roles::web_keys_guard(&f).map_err(String::from),
        None => Err("the field's page or window could not be read".to_string()),
    };
    let mut last = check();
    if last.is_err() {
        super::super::menus::wait_for(FOCUS_WAIT, || {
            last = check();
            last.is_ok()
        });
    }
    if let Err(why) = last {
        return Ok(Err((why, focus.written)));
    }
    // Settled: the guard holds over two reads in a row.
    let mut streak = 0;
    let settled = super::super::menus::wait_for(FOCUS_SETTLE, || {
        last = check();
        streak = if last.is_ok() { streak + 1 } else { 0 };
        streak >= 2
    });
    match (settled, last) {
        (true, _) => Ok(Ok(focus.written)),
        (false, Err(why)) => Ok(Err((why, focus.written))),
        (false, Ok(())) => Ok(Err(("the field's focus did not hold".into(), focus.written))),
    }
}

/// After keys typed into a WebKit page: once the field's value shows the
/// text, the caret goes to where the typing began and back where it was
/// ([`roles::settle_caret_writes`]), through the caret gate, the second
/// write only once the first reads back. WebKit offers an autocorrection
/// for the last word typed about 0.3 s after the keys (when its spell check
/// returns) and accepts it at the next focus move into another field.
/// Live, Safari on macOS 26.6 (U.S. layout, fresh misspellings): "Hello
/// from wierd" read back exactly and the call said confirmed; the next
/// call's caret write into the search box made it "Hello from weird". A
/// caret written back where it was dismissed nothing; moving it off the
/// typed text and back ends the typing context, which prevents most offers
/// (10/12) but not one already on its way. So when the text can be
/// corrected ([`roles::may_be_autocorrected`]) the field is watched for
/// WebKit's correction bubble (small untitled windows of the app at the
/// field, [`roles::is_correction_bubble`]) for [`OFFER_WAIT`]; a bubble is
/// dismissed by the same caret move, and one that stays is reported
/// ([`roles::Autocorrection::StillOffered`]). Nothing is written when the
/// caret can't be read; the read-back after the settle still decides.
pub(super) fn settle_web_caret(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    typed: &str,
    before: &std::collections::HashSet<u32>,
) -> DResult<roles::Autocorrection> {
    // Keys posted to a process are handled a moment later: the value must
    // show the typed text, or stop changing over three reads, before the
    // caret is read.
    let mut last = None;
    let mut steady = 0;
    super::super::menus::wait_for(KEYS_SETTLE, || {
        let now = el.try_value_text().ok().flatten();
        if now.as_deref().is_some_and(|v| v.contains(typed)) {
            return true;
        }
        steady = if now == last { steady + 1 } else { 0 };
        last = now;
        steady >= 3
    });
    let Ok(Some(at)) = el.try_selected_range() else {
        return Ok(roles::Autocorrection::NoneOffered);
    };
    let typed_len = typed.encode_utf16().count() as isize;
    // The text is already typed: a caret write refused here (another
    // session's menu scope holds the app) must not turn the call into an
    // error that says nothing was sent, or a retry types it twice.
    if !caret_off_and_back(d, t, el, at, typed_len).unwrap_or(false) {
        return Ok(roles::Autocorrection::NoneOffered);
    }
    if !roles::may_be_autocorrected(typed) {
        return Ok(roles::Autocorrection::NoneOffered);
    }
    let Some(field) = el.frame() else { return Ok(roles::Autocorrection::NoneOffered) };
    let bubble = || {
        super::super::cgwindows::all().into_iter().any(|w| {
            w.pid == t.window.pid
                && roles::is_correction_bubble(
                    &w.title,
                    w.layer,
                    w.on_screen,
                    !before.contains(&w.id),
                    &w.frame,
                    &field,
                )
        })
    };
    if !(bubble() || super::super::menus::wait_for(OFFER_WAIT, bubble)) {
        return Ok(roles::Autocorrection::NoneOffered);
    }
    // Offered: the caret off the typed text and back dismisses it.
    // A refused write leaves the bubble up, and the wait below reports it.
    let _ = caret_off_and_back(d, t, el, at, typed_len).unwrap_or(false);
    let gone = super::super::menus::wait_for(BUBBLE_GONE_WAIT, || !bubble());
    Ok(roles::autocorrection(true, !gone))
}

/// The caret to where the typing began and back to `at`, the second write
/// only once the first reads back (WebKit takes two writes in one moment
/// as no move). Whether the writes were made.
pub(super) fn caret_off_and_back(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    at: super::super::sys::CFRange,
    typed_len: isize,
) -> DResult<bool> {
    let writes = roles::settle_caret_writes((at.location, at.length), typed_len);
    let wrote = persons_caret_write(d, t, el, true, || {
        writes.iter().all(|&(location, length)| {
            let range = super::super::sys::CFRange { location, length };
            el.set_selected_range(range).is_ok()
                && super::super::menus::wait_for(CARET_READ_WAIT, || {
                    el.try_selected_range().ok().flatten() == Some(range)
                })
        })
    })?;
    Ok(matches!(wrote, CaretWrite::Wrote { value: true, .. }))
}

/// The windows of `pid` now (ids): the baseline a correction bubble is new
/// against.
pub(super) fn app_window_ids(pid: i32) -> std::collections::HashSet<u32> {
    super::super::cgwindows::all().into_iter().filter(|w| w.pid == pid).map(|w| w.id).collect()
}

/// How long the field is watched for WebKit's correction bubble after the
/// keys (live: it appeared 0.25-0.45 s after the text showed).
pub(super) const OFFER_WAIT: std::time::Duration = std::time::Duration::from_millis(900);

/// How long a dismissed correction bubble gets to go away.
pub(super) const BUBBLE_GONE_WAIT: std::time::Duration = std::time::Duration::from_millis(400);

/// How long a caret write gets to read back before the next one.
pub(super) const CARET_READ_WAIT: std::time::Duration = std::time::Duration::from_millis(150);

/// How long typed keys get to show in a web field's value before its caret
/// is written again.
pub(super) const KEYS_SETTLE: std::time::Duration = std::time::Duration::from_millis(400);

/// How long the web host view gets to hold its focus before keys go.
pub(super) const FOCUS_SETTLE: std::time::Duration = std::time::Duration::from_millis(200);

/// How long an accepted AX insert gets to show in the field's value before
/// the outcome is decided (never followed by keys).
pub(super) const INSERT_WAIT: std::time::Duration = std::time::Duration::from_millis(600);

/// The bundle id of `t`'s app.
pub(super) fn app_bundle(t: &Target) -> Option<String> {
    workspace::app_for_pid(t.window.pid).and_then(|a| a.bundle_id)
}
