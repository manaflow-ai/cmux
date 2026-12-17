//! Value writes, menu picks, actions and selection.

#[allow(unused_imports)]
use super::*;

/// The CF value to write: a number when the element's value is one.
pub(super) fn value_for(el: &Ax, value: &str) -> DResult<Cf> {
    let current_is_number = el.attr("AXValue").ok().flatten().is_some_and(|v| v.is_number());
    let cf = if current_is_number {
        let n: f64 = match value.trim() {
            "true" | "on" => 1.0,
            "false" | "off" => 0.0,
            s => s.parse().map_err(|_| {
                DesktopError::Unsupported(format!("this element takes a number, not {value:?}"))
            })?,
        };
        Cf::number_f64(n)
    } else {
        Cf::string(value)
    };
    cf.ok_or_else(|| DesktopError::Failed("could not build the value".into()))
}

/// Whether a read value is the wanted one: as numbers (within 1e-6) only
/// when `numeric` (the element's value is a number), else the text exactly.
pub(super) fn same_value(read: &str, wanted: &str, numeric: bool) -> bool {
    readback::value_matches(read, wanted, numeric.then_some(1e-6))
}

pub(in crate::platform::macos) fn set_value(
    d: &MacDesktop,
    window_id: &str,
    element_id: &str,
    value: &str,
) -> DResult<ActionOutcome> {
    let t = d.target(window_id)?;
    let el = d.element(&t, element_id)?;
    let role = el.string("AXRole").unwrap_or_default();
    if !el.settable("AXValue")
        && matches!(role.as_str(), "AXPopUpButton" | "AXMenuButton" | "AXComboBox")
    {
        return choose_menu_item(d, &t, &el, element_id, value);
    }
    if !el.settable("AXValue")
        && let Some(out) = step_to(d, &el, value)?
    {
        return Ok(out);
    }
    if !el.settable("AXValue") {
        return Err(DesktopError::Unsupported(format!(
            "element {element_id}'s value cannot be set; use type_text or click"
        )));
    }
    // Web content, or an element whose walk up to its window did not end
    // there (it may be web content): only a plain text input whose value is
    // its content (a password field too: it is read back by its length),
    // never in the person's app. Every other rule refuses before a field
    // the page is scrolled past is scrolled into view.
    let web = in_web_area(&el) != roles::Web::Out;
    let mut scrolled = false;
    // What the web element is (a text input or a slider): whether the write
    // waits for it to hold its page's focus (roles::web_write_needs_page_focus).
    let mut web_kind = None;
    if web {
        if d.is_persons_app(&t) {
            return Err(DesktopError::Unsupported(
                "this web field is in the app the person is using; writing its value would change it under their caret. Use type_text with delivery foreground".into(),
            ));
        }
        let unsupported = |why: &str| DesktopError::Unsupported(why.into());
        let field =
            crate::reread::reread(crate::reread::REREAD_WAIT, || web_field(&el, &t.window.frame))
                .ok_or_else(|| unsupported(roles::WEB_FIELD_UNREAD))?;
        roles::web_value_gate_but_view(&field, roles::SecureField::Allow).map_err(unsupported)?;
        let (field, moved) = web_field_in_view(d, &t, &el, field, roles::SecureField::Allow);
        scrolled = moved;
        roles::web_value_gate(field.as_ref(), roles::SecureField::Allow).map_err(unsupported)?;
        web_kind = field.map(|f| f.kind);
    }
    let page_focus = web && roles::web_write_needs_page_focus(web_kind);
    // Safari (macOS 27.0.1) writes a text field's AXValue into whichever
    // field holds the page's focus, whichever one was addressed: the field
    // takes the focus first (inside its app, which is not the person's), and
    // the write is made only while it holds it.
    // Whether a focus write was made here: what a later "nothing written"
    // says.
    // The focus is moved without the app activating itself
    // ([`web_focus`]: never an AXFocused write in WebKit).
    let mut focus_written = false;
    if page_focus && !roles::holds_page_focus(el.try_bool("AXFocused").ok().flatten()) {
        let focus = web_focus(d, &t, &el)?;
        focus_written = focus.as_ref().is_some_and(|f| f.written);
        if !focus.is_some_and(|f| f.focused) {
            let mut out = ActionOutcome::delivered("ax_set_value");
            out.note = format!("{WEB_NOT_FOCUSED}{}", focus_note(focus_written));
            return Ok(out);
        }
    }
    let secure = roles::is_secure(&role, el.string("AXSubrole").as_deref());
    let new_count = value.encode_utf16().count() as f64;
    // Read before the write, once: whether the value is a number (then
    // numbers compare within 1e-6, else the text exactly) and what the
    // write sets, as value_for maps it ("on" -> 1).
    let numeric = matches!(el.try_number("AXValue"), Ok(Some(_)));
    let requested = roles::requested_value(numeric, value).unwrap_or_else(|| value.to_string());
    // The baseline: the value (or a secure field's length) now; unreadable,
    // no read-back. One that already reads the wanted value states no
    // change.
    let check = if secure {
        readback::Check::length(&el, new_count)
    } else {
        readback::Check::value(&el, readback::Wanted::from_request(requested.clone()), 1e-6)
    };
    // A native field not being edited is focused first, so the app's
    // end-of-editing handler can apply the value (roles::focus_before_value_write).
    let mut focused_for_edit = false;
    if roles::focus_before_value_write(
        &role,
        web,
        d.is_persons_app(&t),
        el.try_bool("AXFocused").ok().flatten(),
        el.actions().iter().any(|a| a == "AXConfirm"),
    ) && let Some(yes) = Cf::boolean(true)
    {
        let written = persons_caret_write(d, &t, &el, true, || el.set("AXFocused", &yes).is_ok())?;
        focused_for_edit = matches!(written, CaretWrite::Wrote { value: true, moved_onto: false });
    }
    // An error that does not say the write was refused may have come after
    // it applied: delivered, with the read-back still taken.
    let cf = value_for(&el, value)?;
    // A web slider is written as text (the number, checked above): a string
    // write is what WebKit hands to the slider's own input
    // (AccessibilitySlider::setValue), with its input and change events.
    let cf = match web_kind {
        Some(roles::WebKind::Range) => Cf::string(&requested)
            .ok_or_else(|| DesktopError::Failed("could not build the value".into()))?,
        _ => cf,
    };
    // Through the gate: in the person's app only where their caret is not;
    // web content only while the field holds its page's focus.
    let gated = persons_caret_write(d, &t, &el, false, || {
        (!page_focus || roles::holds_page_focus(el.try_bool("AXFocused").ok().flatten()))
            .then(|| el.set("AXValue", &cf).err())
    })?;
    let CaretWrite::Wrote { value: written, moved_onto } = gated else {
        return Err(DesktopError::Unsupported(format!(
            "{}{}",
            roles::CARET_ON_TARGET,
            focus_note(focus_written)
        )));
    };
    let Some(error) = written else {
        let mut out = ActionOutcome::delivered("ax_set_value");
        out.note = format!("{WEB_NOT_FOCUSED}{}", focus_note(focus_written));
        return Ok(out);
    };
    if let Some(e) = error
        && roles::write_not_applied(e)
    {
        return Err(ax_error(e, &format!("element {element_id}")));
    }
    let read = el.try_value_text().ok().flatten();
    let holds = error.is_none()
        && if secure {
            readback::secure_count(&el) == Some(new_count)
        } else {
            read.as_deref().is_some_and(|r| same_value(r, &requested, numeric))
        };
    // The page puts a value write into the field holding its focus: focus
    // that moved since the check may have taken the value elsewhere.
    let kept = (!page_focus || kept_page_focus(&el)) && !moved_onto;
    let mut out = if holds && kept {
        ActionOutcome::confirmed("ax_set_value")
    } else {
        ActionOutcome::delivered("ax_set_value")
    }
    .showing("value");
    // A field that lost focus may have taken nothing: no read-back claim.
    out.expect = if kept { d.keep_check(check) } else { None };
    if let Some(e) = error {
        out.note = format!(
            "the value write returned accessibility error {e}; it may have applied; nothing more was sent"
        );
    } else if moved_onto {
        out.note = CARET_MOVED_ONTO.into();
    } else if !kept {
        out.note = "the page's focus moved away from the field around the value write, so the value may have gone into another field; nothing more was sent".into();
    } else if secure && holds {
        out.note =
            "confirmed by length only: a password field shows only how many characters it holds"
                .into();
    } else if !secure && read.as_deref().is_some_and(|r| !same_value(r, &requested, numeric)) {
        out.note = "the element reads back a different value".into();
    } else if focused_for_edit {
        out.note = roles::FOCUSED_FOR_EDIT.into();
    }
    if scrolled {
        let sep = if out.note.is_empty() { "" } else { "; " };
        out.note =
            format!("{}{sep}the page was scrolled to bring the field into view first", out.note);
    }
    if let Some(frame) = el.frame() {
        out = out.at(roles::center(&frame));
    }
    Ok(out)
}

/// Picks the item titled `value` of a pop-up or menu button. A pop-up that
/// lists its items while closed is set by pressing that item's element, so
/// the menu never opens (AppKit performs a menu item's press as
/// `performActionForItemAtIndex:`; Chromium as a `<select>` option's default
/// action). Otherwise, as `computerUse.menus` allows, the menu is opened,
/// the item pressed and the menu closed in this one call.
pub(super) fn choose_menu_item(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    element_id: &str,
    value: &str,
) -> DResult<ActionOutcome> {
    if let Some(out) = pick_closed(d, el, element_id, value)? {
        return Ok(out);
    }
    if roles::is_menu_bar(&el.string("AXRole").unwrap_or_default()) {
        return Err(DesktopError::Unsupported(menus::MENU_BAR_REFUSAL.into()));
    }
    if !d.menu_policy().opens() {
        return Err(DesktopError::Unsupported(menus::refused_by_setting(&format!(
            "element {element_id} lists no items while closed, and choosing one"
        ))));
    }
    d.pick_by_opening(t, el, element_id, value)
}

/// How long a closed pop-up gets to show a pressed item.
pub(super) const CLOSED_PICK_WAIT: std::time::Duration = std::time::Duration::from_millis(400);

/// The closed-menu pick: `None` when the pop-up shows no items while closed
/// (then it is opened); else the pick, with a note when the pop-up reads
/// back its old value.
pub(super) fn pick_closed(
    d: &MacDesktop,
    el: &Ax,
    element_id: &str,
    value: &str,
) -> DResult<Option<ActionOutcome>> {
    // Unreadable children: no pick here (the caller opens the menu).
    let Some(Some(menu)) = menu_of(el) else { return Ok(None) };
    // `items` snapshots the names source while deriving each item's denied
    // flag. Wait for the index first so the subsequent pick gate and those
    // flags observe the same readiness state.
    let names_ready = workspace::app_names_ready_soon();
    let items = super::super::menus::items(d, &menu);
    if items.is_empty() {
        return Ok(None);
    }
    let titles: Vec<String> = items.iter().map(|i| i.info.title.clone()).collect();
    let hidden: Vec<bool> = items.iter().map(|i| i.denied).collect();
    let mut items = items;
    // Items are checked against the app names: none is chosen while they
    // load (the protected apps always apply).
    let picked = super::super::menus::gated_pick(names_ready, &titles, &hidden, value)
        .map_err(|why| DesktopError::Unsupported(why.into()))?;
    let item = match picked {
        menus::Pick::Item(i) => {
            items[i].detail();
            &items[i]
        }
        menus::Pick::Hidden => {
            return Err(DesktopError::Unsupported(menus::denied_item_refusal(Some(value))));
        }
        menus::Pick::Missing(found) => {
            let shown: Vec<String> =
                items.iter().filter(|i| !i.denied).map(|i| i.info.title.clone()).collect();
            return Err(DesktopError::Unsupported(format!(
                "element {element_id}: {}",
                menus::not_found(value, &found, &shown).replace(" (it was closed again)", "")
            )));
        }
    };
    if item.info.disabled {
        return Err(DesktopError::Unsupported(format!(
            "the item {:?} is disabled",
            item.info.title
        )));
    }
    // The full check (LaunchServices names too) on the one item pressed.
    if let Some(reason) = d.opened_item_reason(&item.el) {
        return Err(DesktopError::Unsupported(menus::block_message(reason, Some(value))));
    }
    let title = item.info.title.clone();
    let before = el.value_text();
    // The baseline before the press (one already showing the item states no change).
    let check = readback::Check::title(el, &title);
    item.el.perform("AXPress").map_err(|e| ax_error(e, &format!("the item {title:?}")))?;
    // Some pop-ups show the item a little after the press.
    let mut after = el.value_text();
    super::super::menus::wait_for(CLOSED_PICK_WAIT, || {
        after = el.value_text();
        after != before
    });
    let confirmed = after.as_deref().is_some_and(|a| roles::same_title(a, &title));
    let mut out = if confirmed {
        ActionOutcome::confirmed("ax_menu_item")
    } else {
        ActionOutcome::delivered("ax_menu_item")
    };
    if after == before && !confirmed {
        out.note = "pressed the item; the pop-up reads back its old value".into();
    }
    out.expect = d.keep_check(check);
    out.menu = Some(menus::MenuReport::picked(&title, None));
    if let Some(frame) = el.frame() {
        out = out.at(roles::center(&frame));
    }
    Ok(Some(out))
}

pub(super) fn write_attribute(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    element_id: &str,
    attr: &str,
    value: bool,
) -> DResult<ActionOutcome> {
    if !el.settable(attr) {
        return Err(DesktopError::Unsupported(format!(
            "element {element_id} cannot change {}",
            roles::snake(attr)
        )));
    }
    let cf = Cf::boolean(value).ok_or_else(|| DesktopError::Failed("no boolean".into()))?;
    let check = readback::Check::flag(el, attr, value);
    // A focus write moves the caret: through the caret gate (never in the
    // person's app). Expanding or selecting writes no text or caret.
    let error = if attr == "AXFocused" {
        match persons_caret_write(d, t, el, true, || el.set(attr, &cf).err())? {
            CaretWrite::Wrote { value, .. } => value,
            CaretWrite::Refused => {
                return Err(DesktopError::Unsupported(
                    "this element is in the app the person is using; focusing it would move their caret. Use set_value or type_text with element_id, or a click with delivery foreground".into(),
                ));
            }
        }
    } else {
        el.set(attr, &cf).err() // caret-gate: not a field write (expanded, selected)
    };
    if let Some(e) = error
        && roles::write_not_applied(e)
    {
        return Err(ax_error(e, &format!("element {element_id}")));
    }
    let route = format!("ax_set_{}", roles::snake(attr));
    let mut out = if error.is_none() && el.bool(attr) == Some(value) {
        ActionOutcome::confirmed(&route)
    } else {
        ActionOutcome::delivered(&route)
    };
    if let Some(e) = error {
        out.note = format!("the write returned accessibility error {e}; it may have applied");
    }
    out.expect = d.keep_check(check);
    Ok(out.showing("value"))
}

pub(in crate::platform::macos) fn perform_action(
    d: &MacDesktop,
    window_id: &str,
    element_id: &str,
    action: &str,
) -> DResult<ActionOutcome> {
    let t = d.target(window_id)?;
    let el = d.element(&t, element_id)?;
    d.refuse_submenu_open(&el)?;
    let available = el.actions();
    let Some(ax_action) = roles::resolve_action(action, &available) else {
        if let Some((attr, value)) = roles::attribute_action(action.trim()) {
            d.refuse_denied_item(&el)?;
            // Expanding a pop-up or combo box opens its menu or list.
            if attr == "AXExpanded" && value && d.menu_gate(&el)?.is_some() {
                return d.open_menu_of(&t, &el, element_id);
            }
            if attr == "AXFocused" && !roles::native_route(in_web_area(&el)) {
                return Err(DesktopError::Unsupported(
                    "this element is web content, where an accessibility focus write may be ignored; click it instead".into(),
                ));
            }
            if attr == "AXFocused" && d.is_persons_app(&t) {
                return Err(DesktopError::Unsupported(
                    "this element is in the app the person is using; focusing it would move their caret. Use set_value or type_text with element_id, or a click with delivery foreground".into(),
                ));
            }
            return write_attribute(d, &t, &el, element_id, attr, value);
        }
        let offered: Vec<String> = available
            .iter()
            .filter(|a| !roles::is_foreground_action(a))
            .map(|a| roles::action_name(a))
            .collect();
        return Err(DesktopError::Unsupported(format!(
            "element {element_id} has no {action:?} action; it offers: {}",
            if offered.is_empty() { "none".into() } else { offered.join(", ") }
        )));
    };
    d.refuse_denied_item(&el)?;
    if ax_action == "AXShowMenu" {
        if roles::is_menu_bar(&el.string("AXRole").unwrap_or_default()) {
            return Err(DesktopError::Unsupported(menus::MENU_BAR_REFUSAL.into()));
        }
        d.context_menu_allowed()?;
        d.refuse_left_open_in_persons_app(&t)?;
        return d.open_and_list(&t, &el, "AXShowMenu");
    }
    if roles::is_foreground_action(ax_action) {
        return Err(DesktopError::Unsupported(
            "raise brings the window in front of the person's work; use a click or key with delivery foreground".into(),
        ));
    }
    // A press (or pick) on a pop-up opens its menu.
    if matches!(ax_action.as_str(), "AXPress" | "AXPick") && d.menu_gate(&el)?.is_some() {
        d.refuse_left_open_in_persons_app(&t)?;
        return d.open_and_list(&t, &el, ax_action);
    }
    d.check_menu_item(&t, &el, Delivery::Background)?;
    let before = readback::Known::value(&el);
    let effects = press_effects(&el, ax_action);
    el.perform(ax_action).map_err(|e| ax_error(e, &format!("element {element_id}")))?;
    let route = if ax_action.starts_with("Name:") {
        "ax_custom_action".into()
    } else {
        route_name(ax_action)
    };
    Ok(outcome_after(d, &route, ax_action, before, &el, effects))
}

/// The menu items of `pid`'s menu bar whose key equivalent is `combo`, in
/// AppKit's order (depth-first, menu order), with whether each is enabled
/// and blocked. With `stop_at_enabled` (a background chord, pressed or
/// refused at its first enabled match) the walk ends there; otherwise (a
/// foreground chord, which may be posted and is then routed by AppKit at key
/// time) it collects every match within the bounds. The bool is
/// false when the walk did not see everything: its bounds (6 levels, 2000
/// items) or any read error; a match whose title or place cannot be read
/// counts as blocked. Every submenu is walked, Services included: a Services
/// item on the chord is then one more match, held to the same rule.
pub(super) fn shortcut_matches(
    d: &MacDesktop,
    pid: i32,
    combo: &KeyCombo,
    stop_at_enabled: bool,
) -> (Vec<(Ax, roles::ShortcutMatch)>, bool) {
    let Some(app) = Ax::application(pid) else { return (Vec::new(), false) };
    // No menu bar (an agent app, a helper) is an empty search; one that
    // cannot be read is an incomplete one.
    let bar = match app.attr("AXMenuBar") {
        Ok(Some(v)) => match Ax::from_cf(v) {
            Some(bar) => bar,
            None => return (Vec::new(), false),
        },
        Ok(None) => return (Vec::new(), true),
        Err(_) => return (Vec::new(), false),
    };
    let mut found = Vec::new();
    let mut complete = true;
    let mut seen = 0usize;
    // Attributes through attr(): Ok(None) when absent or unsupported, Err when
    // the read failed (which makes the walk incomplete).
    let children = |node: &Ax, complete: &mut bool| -> Vec<Ax> {
        match node.attr("AXChildren") {
            Ok(Some(list)) => list.items().into_iter().filter_map(Ax::from_cf).collect(),
            Ok(None) => Vec::new(),
            Err(_) => {
                *complete = false;
                Vec::new()
            }
        }
    };
    let text = |node: &Ax, name: &str| -> Result<Option<String>, ()> {
        node.attr(name).map(|v| v.and_then(|v| v.as_string())).map_err(|_| ())
    };
    let number = |node: &Ax, name: &str| -> Result<Option<i64>, ()> {
        node.attr(name).map(|v| v.and_then(|v| v.as_f64()).map(|v| v as i64)).map_err(|_| ())
    };
    let mut stack: Vec<(Ax, usize)> =
        children(&bar, &mut complete).into_iter().rev().map(|c| (c, 0)).collect();
    while let Some((node, depth)) = stack.pop() {
        seen += 1;
        if seen > 2000 {
            return (found, false);
        }
        let Ok(role) = text(&node, "AXRole") else {
            complete = false;
            continue;
        };
        if role.as_deref() == Some("AXMenuItem") {
            let (Ok(cmd_char), Ok(virtual_key), Ok(glyph), Ok(mods)) = (
                text(&node, "AXMenuItemCmdChar"),
                number(&node, "AXMenuItemCmdVirtualKey"),
                number(&node, "AXMenuItemCmdGlyph"),
                number(&node, "AXMenuItemCmdModifiers"),
            ) else {
                complete = false;
                continue;
            };
            let key = keymap::menu_item_key(cmd_char.as_deref(), virtual_key, glyph);
            // While something is denied, a key equivalent this walk cannot
            // place could be the chord, unless its Option, Control and
            // Command already rule it out; and a key with no modifiers
            // reported cannot be compared at all. Either makes the walk
            // incomplete.
            if d.denies_any() && !key.is_empty() {
                match mods {
                    Some(m) if key.unplaceable && keymap::menu_mods_match(combo, m) => {
                        complete = false;
                    }
                    None => complete = false,
                    Some(_) => {}
                }
            }
            if !key.is_empty() && keymap::menu_item_matches(combo, &key, mods.unwrap_or(0)) {
                let (m, read_all) = shortcut_match_of(d, &node);
                complete &= read_all;
                let enabled = m.enabled;
                found.push((node.clone(), m));
                if stop_at_enabled && enabled {
                    return (found, complete);
                }
            }
        }
        let kids = children(&node, &mut complete);
        if depth >= 6 {
            // Too deep (a bookmark folder): skip it, keep going, and say so.
            complete &= kids.is_empty();
            continue;
        }
        for child in kids.into_iter().rev() {
            stack.push((child, depth + 1));
        }
    }
    (found, complete)
}

/// One shortcut match read from its menu item: enabled, title, and its
/// check against the deny list and the protected apps. The bool is false
/// when a read failed (the walk is then incomplete).
pub(super) fn shortcut_match_of(d: &MacDesktop, node: &Ax) -> (roles::ShortcutMatch, bool) {
    let mut read_all = true;
    let enabled = match node.attr("AXEnabled") {
        Ok(v) => v.and_then(|v| v.as_bool()) != Some(false),
        Err(_) => {
            // Unknown: it may run at key time.
            read_all = false;
            true
        }
    };
    let title = node.attr("AXTitle").map(|v| v.and_then(|v| v.as_string()));
    let (title, blocked, checked, unknown, unplaced) = match title {
        Ok(t) => {
            let t = t.unwrap_or_default();
            let check = d.menu_item_check_titled(node, &t);
            let unknown = check == roles::ItemCheck::Unknown;
            let unplaced = check == roles::ItemCheck::Unplaced;
            (t, check != roles::ItemCheck::Allowed, true, unknown, unplaced)
        }
        // A title that cannot be read cannot be checked: blocked while
        // something is denied, and never pressed; with nothing denied the key
        // is posted, as Codex does (a posted chord leaves no menu under the
        // person's keys).
        Err(_) => {
            read_all = false;
            (String::new(), d.denies_any(), false, false, false)
        }
    };
    (roles::ShortcutMatch { title, enabled, blocked, checked, unknown, unplaced }, read_all)
}

/// Whether the row and its table both report exclusive selection.
pub(in crate::platform::macos) fn only_selected(row: &Ax) -> bool {
    let Some(table) = row.try_element("AXParent").ok().flatten() else { return false };
    readback::only_selected(row, &table) == Some(true)
}

/// Selects `row` alone, as a plain click does: the table's AXSelectedRows set
/// to just this row when it can be set, else the row's AXSelected (which in a
/// multi-select table may add to the selection).
pub(super) fn select_only(row: &Ax) -> bool {
    // Web content (or unknown): its rows may ignore AX selection writes;
    // the click's events select it instead.
    if !roles::native_route(in_web_area(row)) {
        return false;
    }
    let table = row.element("AXParent").filter(|p| {
        matches!(p.string("AXRole").as_deref(), Some("AXTable" | "AXOutline" | "AXList"))
    });
    if let Some(table) = table
        && table.settable("AXSelectedRows")
        && let Some(rows) = Cf::array(&[row.ptr()])
        && table.set("AXSelectedRows", &rows).is_ok()
    {
        return true;
    }
    Cf::boolean(true).is_some_and(|yes| row.set("AXSelected", &yes).is_ok())
}

/// The element, or its nearest row or cell ancestor (at most 4 up), whose
/// AXSelected can be set: what a click selects in a list, table or outline.
pub(super) fn selectable(el: &Ax) -> Option<Ax> {
    let mut current = Some(el.clone());
    for _ in 0..5 {
        let node = current?;
        let role = node.string("AXRole").unwrap_or_default();
        if matches!(role.as_str(), "AXRow" | "AXCell" | "AXOutlineRow")
            && node.settable("AXSelected")
        {
            return Some(node);
        }
        if matches!(role.as_str(), "AXWindow" | "AXTable" | "AXOutline" | "AXList") {
            return None;
        }
        current = node.element("AXParent");
    }
    None
}

/// A slider, stepper or level whose AXValue is read-only but which takes
/// AXIncrement / AXDecrement (System Settings' volume and brightness): step
/// toward `value` until the next step would pass it. Values may be given as
/// the element's own number or as a percentage of its range ("25%"). None
/// when the element cannot step or the value is not a number.
/// How far a stepped value must move to count as moved (also the
/// read-back's tolerance, so the two agree).
pub(super) const STEP_EPSILON: f64 = 1e-9;

pub(super) fn step_to(d: &MacDesktop, el: &Ax, value: &str) -> DResult<Option<ActionOutcome>> {
    let actions = el.actions();
    if !(actions.iter().any(|a| a == "AXIncrement") && actions.iter().any(|a| a == "AXDecrement")) {
        return Ok(None);
    }
    let number = |name: &str| el.attr(name).ok().flatten().and_then(|v| v.as_f64());
    let (Some(min), Some(max), Some(start)) =
        (number("AXMinValue"), number("AXMaxValue"), number("AXValue"))
    else {
        return Ok(None);
    };
    let Some(target) = roles::step_target(value, min, max) else { return Ok(None) };
    let start_known = readback::Known::value(el);
    let mut step = 0.0_f64;
    let mut current = start;
    let mut capped = true;
    let mut failed = None;
    for moves in 0..200 {
        let going_up = target > current;
        let action = if going_up { "AXIncrement" } else { "AXDecrement" };
        if (target - current).abs() < f64::EPSILON {
            capped = false;
            break;
        }
        // A failed step after others (or one that may have applied) is
        // reported, not an error: the value may already have moved.
        if let Err(e) = el.perform(action) {
            if moves == 0 && roles::write_not_applied(e) {
                return Err(ax_error(e, "step the value"));
            }
            failed = Some(e);
            break;
        }
        let Some(next) = number("AXValue") else { break };
        // One step: the first move's size.
        if step == 0.0 {
            step = (next - current).abs();
        }
        match roles::step_outcome(current, next, target, going_up) {
            roles::Step::Continue => current = next,
            roles::Step::AtEnd => {
                capped = false;
                break;
            }
            roles::Step::Away => {
                return Err(DesktopError::Unsupported(format!(
                    "stepping this element moved its value away from {target} ({current} to {next}); set it with a click or a drag instead"
                )));
            }
            roles::Step::Passed { back } => {
                if back {
                    let back = if going_up { "AXDecrement" } else { "AXIncrement" };
                    failed = el.perform(back).err();
                }
                capped = false;
                break;
            }
        }
    }
    let read = number("AXValue").unwrap_or(current);
    // One tolerance for "moved" and for the read-back's change: a stepper
    // that never moved states no change and is never confirmed.
    let moved = (read - start).abs() > STEP_EPSILON;
    let mut out =
        if failed.is_none() && roles::step_confirmed(capped, read, target, min, max) && moved {
            ActionOutcome::confirmed("ax_step")
        } else {
            ActionOutcome::delivered("ax_step")
        };
    // Read again after the settle: the value it was stepped to.
    // The asked target, within one step (a stepper moves in fixed steps).
    if let Some(known) = start_known.as_ref() {
        let check = readback::Check::value_from(
            el,
            known,
            readback::Wanted::from_request(format!("{target}")),
            roles::step_tolerance(step),
        );
        out.expect = d.keep_check(Some(check));
    }
    out = out.showing("value");
    out.note = match failed {
        Some(e) => format!(
            "a step returned accessibility error {e} after the value moved from {start} to {read} (asked {target}); it may have applied"
        ),
        None => format!(
            "stepped from {start} to {read} (asked {target}); the element moves in fixed steps"
        ),
    };
    if let Some(frame) = el.frame() {
        out = out.at(roles::center(&frame));
    }
    Ok(Some(out))
}
