//! Text insertion through Accessibility.

#[allow(unused_imports)]
use super::*;

/// Inserts text through Accessibility: at the caret (AXSelectedText), or
pub(super) fn ax_insert(
    d: &MacDesktop,
    t: &Target,
    el: &Ax,
    text: &str,
) -> DResult<Option<ActionOutcome>> {
    let role = el.string("AXRole").unwrap_or_default();
    if !roles::is_text_input(&role) {
        return Ok(None);
    }
    let secure = roles::is_secure(&role, el.string("AXSubrole").as_deref());
    // The baseline, strictly: unreadable before anything is written, keys
    // are posted instead (nothing was inserted).
    let (Some(known), Some(caret_known)) = (readback::Known::value(el), readback::Known::range(el))
    else {
        return Ok(None);
    };
    let before = known.get().clone();
    let caret = *caret_known.get();
    // A secure field hides its value; its length reads back the typing.
    let typed = text.encode_utf16().count() as f64;
    let length_check =
        || readback::secure_count(el).and_then(|n| readback::Check::length(el, n + typed));
    let Some(cf) = Cf::string(text) else { return Ok(None) };
    if el.settable("AXSelectedText") {
        let check = if secure {
            length_check()
        } else {
            readback::Check::text_from(el, &known, text, &caret_known)
        };
        let gated = persons_caret_write(d, t, el, false, || el.set("AXSelectedText", &cf))?;
        let CaretWrite::Wrote { value: written, moved_onto } = gated else {
            return Err(DesktopError::Unsupported(roles::CARET_ON_TARGET.into()));
        };
        if moved_onto {
            let mut out = ActionOutcome::delivered("ax_insert_text");
            out.note = CARET_MOVED_ONTO.into();
            return Ok(Some(out.showing("text")));
        }
        // A write that timed out or could not complete may still apply:
        // nothing is posted after it (keys could type it twice).
        if let Err(code) = written
            && !roles::press_error_falls_back(code)
        {
            let mut out = ActionOutcome::delivered("ax_insert_text");
            out.note = "the app did not answer the accessibility write in time; it may have applied it, so no keys were posted after it".into();
            out.expect = d.keep_check(check);
            return Ok(Some(out.showing("text")));
        }
        if written.is_ok() {
            // Taken: no keys after it, ever (a slow app shows the text
            // later; posting keys would type it twice). Wait, bounded, for
            // the value to change before deciding.
            let shows = |after: &str| match caret {
                Some(at) => readback::typed_at(&before, after, text, at),
                None => readback::typed_shows(&before, after, text),
            };
            let mut after = el.try_value_text().ok().flatten();
            if !secure {
                super::super::menus::wait_for(INSERT_WAIT, || {
                    after = el.try_value_text().ok().flatten();
                    after.as_deref().is_some_and(|a| a != before)
                });
            }
            let applied = !secure && after.as_deref().is_some_and(&shows);
            let mut out = if applied {
                ActionOutcome::confirmed("ax_insert_text")
            } else {
                ActionOutcome::delivered("ax_insert_text")
            };
            if !secure && after.as_deref() == Some(before.as_str()) {
                let app = el
                    .pid()
                    .and_then(workspace::app_for_pid)
                    .map(|a| a.name)
                    .unwrap_or_else(|| "the app".into());
                out.note = format!(
                    "{app} accepted the accessibility write but did not apply it within {} ms; no keys were posted after it",
                    INSERT_WAIT.as_millis()
                );
            }
            out.expect = d.keep_check(check);
            return Ok(Some(out.showing("text")));
        }
    }
    if !el.settable("AXValue") {
        return Ok(None);
    }
    // The whole value is replaced through the gate (in the person's app
    // only where their caret is not); the value is read again right before
    // the write, and a change writes nothing. A field that changed (an app
    // reformatting it, a page script) or did not answer is read afresh and
    // the write decided again, for up to REREAD_WAIT: nothing was written
    // or posted before it.
    let started = std::time::Instant::now();
    let mut step = crate::reread::FIRST_STEP;
    let (mut known, mut before) = (known, before);
    let (wanted, check, error, moved_onto) = loop {
        let wanted = format!("{before}{text}");
        let Some(value) = Cf::string(&wanted) else { return Ok(None) };
        let check = if secure {
            length_check()
        } else {
            Some(readback::Check::value_from(
                el,
                &known,
                readback::Wanted::from_request(wanted.clone()),
                0.0,
            ))
        };
        let gated = persons_caret_write(d, t, el, false, || match readback::Known::value(el) {
            None => Fallback::Unread,
            Some(again) if again.get() != &before => Fallback::Changed,
            Some(_) => Fallback::Wrote(el.set("AXValue", &value).err()),
        })?;
        let CaretWrite::Wrote { value: written, moved_onto } = gated else {
            return Err(DesktopError::Unsupported(roles::CARET_ON_TARGET.into()));
        };
        let unwritten = match written {
            Fallback::Wrote(error) => break (wanted, check, error, moved_onto),
            Fallback::Changed => {
                "the field kept changing while it was read for over a second (the app or page rewrites it), so nothing was written and no keys were posted; take a screenshot to see what changes it"
            }
            Fallback::Unread => {
                "the field's value did not answer right before the write for over a second, so nothing was written and no keys were posted; take a screenshot of the field, or use set_value"
            }
        };
        let fresh = if moved_onto || started.elapsed() >= crate::reread::REREAD_WAIT {
            None
        } else {
            std::thread::sleep(step);
            step = (step * 2).min(crate::reread::MAX_STEP);
            readback::Known::value(el)
        };
        let Some(fresh) = fresh else {
            let mut out = ActionOutcome::delivered("ax_set_value");
            out.note = unwritten.into();
            return Ok(Some(out));
        };
        before = fresh.get().clone();
        known = fresh;
    };
    if moved_onto {
        let mut out = ActionOutcome::delivered("ax_set_value").showing("text");
        out.note = CARET_MOVED_ONTO.into();
        return Ok(Some(out));
    }
    // An error that does not say the write was refused may have come after
    // it applied: delivered, never keys after it.
    if let Some(e) = error
        && roles::write_not_applied(e)
    {
        return Err(ax_error(e, "setting the value"));
    }
    let reads_back = error.is_none()
        && !secure
        && el.try_value_text().ok().flatten().as_deref() == Some(wanted.as_str());
    let mut out = if reads_back {
        ActionOutcome::confirmed("ax_set_value")
    } else {
        ActionOutcome::delivered("ax_set_value")
    }
    .showing("text");
    out.expect = d.keep_check(check);
    out.note = match error {
        Some(e) => format!(
            "the value write returned accessibility error {e}; it may have applied; no keys were posted after it"
        ),
        None => "appended to the field's value".into(),
    };
    Ok(Some(out))
}

/// What ax_insert's AXValue fallback came to inside the lock.
pub(super) enum Fallback {
    /// The value could not be read again: nothing written.
    Unread,
    /// The value changed since it was read: nothing written.
    Changed,
    /// Written; the error, if the write returned one.
    Wrote(Option<super::super::sys::AXError>),
}
