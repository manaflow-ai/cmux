//! Slider drags and Accessibility scrolling.

#[allow(unused_imports)]
use super::*;

/// The slider at `p`: the hit element, or the slider its knob belongs to.
pub(super) fn slider_at(app: &Ax, win: &Ax, p: Point) -> Option<Ax> {
    let hit = app.element_at(p.x, p.y)?;
    if !hit.element("AXWindow").is_some_and(|w| w.same(win))
        || !roles::native_route(in_web_area(&hit))
    {
        return None;
    }
    if hit.string("AXRole").as_deref() == Some("AXSlider") {
        return Some(hit);
    }
    hit.element("AXParent").filter(|p| p.string("AXRole").as_deref() == Some("AXSlider"))
}

/// A slider's value at a point along it: its fraction of the track times
/// the range (left to right, or bottom to top for a vertical slider).
pub(in crate::platform::macos) fn slider_value_at(
    frame: &Rect,
    min: f64,
    max: f64,
    p: Point,
) -> f64 {
    let fraction = if frame.width >= frame.height {
        (p.x - frame.x) / frame.width
    } else {
        (frame.y + frame.height - p.y) / frame.height
    };
    min + fraction.clamp(0.0, 1.0) * (max - min)
}

/// A left drag from a slider (its track or knob) sets the value under the
/// end point through accessibility, as the drag would (an AppKit slider
/// jumps to a pressed track point and follows the pointer); read back.
/// Posted drags do not reach a background AppKit slider on macOS 27.0.1.
pub(super) fn slider_drag(
    d: &MacDesktop,
    t: &Target,
    from: Point,
    to: Point,
) -> DResult<Option<ActionOutcome>> {
    let Ok((app, win)) = d.ax_window(t) else { return Ok(None) };
    let Some(slider) = slider_at(&app, &win, from) else { return Ok(None) };
    if !slider.settable("AXValue") {
        return Ok(None);
    }
    let (Some(min), Some(max), Some(frame)) =
        (slider.number("AXMinValue"), slider.number("AXMaxValue"), slider.frame())
    else {
        return Ok(None);
    };
    // A circular slider's value follows the angle, not a track: the events.
    if max <= min || frame.width < 2.0 || frame.height < 2.0 || roles::looks_circular(&frame) {
        return Ok(None);
    }
    let wanted = slider_value_at(&frame, min, max, to);
    let tolerance = roles::slider_tolerance(min, max);
    let check = readback::Check::value(
        &slider,
        readback::Wanted::from_request(format!("{wanted}")),
        tolerance,
    );
    let Some(cf) = Cf::number_f64(wanted) else { return Ok(None) };
    // Not in the person's app, not under another session's scope; from
    // here on a write was tried, so no drag is posted after it.
    let AxWrite::Done(taken) = gated(d, t, || slider.set("AXValue", &cf).is_ok())? else {
        return Ok(None);
    };
    let after = slider.number("AXValue");
    let mut out = if taken && after.is_some_and(|a| (a - wanted).abs() <= tolerance) {
        ActionOutcome::confirmed("ax_slider")
    } else {
        ActionOutcome::delivered("ax_slider")
    };
    out.expect = d.keep_check(check);
    Ok(Some(out.showing("value").at(to)))
}

/// Points per scroll line for a scroll done through the scroll bars.
pub(super) const LINE_POINTS: f64 = 16.0;

/// A scroll over an AppKit scroll area (not web content, whose page may
/// handle wheel events itself) moves its scroll bars through accessibility:
/// posted wheel events do not reach a background AppKit view on macOS
/// 27.0.1. The bar's value is a fraction of the scrollable distance (the
/// document's height less the visible height); read back.
pub(super) fn ax_scroll(
    d: &MacDesktop,
    t: &Target,
    at: Point,
    dx: f64,
    dy: f64,
) -> DResult<Option<ActionOutcome>> {
    Ok(ax_scroll_plan(d, t, at, dx, dy)
        .map(|plan| ax_scroll_run(d, t, at, plan))
        .transpose()?
        .flatten())
}

/// A scroll bar to move: the bar, its value before, and its destination.
pub(super) type ScrollPlan = Vec<(Ax, readback::Known<f64>, readback::ScrollDestination)>;

/// The bars an AX scroll would move; `None`: the events instead.
pub(super) fn ax_scroll_plan(
    d: &MacDesktop,
    t: &Target,
    at: Point,
    dx: f64,
    dy: f64,
) -> Option<ScrollPlan> {
    let (app, win) = d.ax_window(t).ok()?;
    let mut el = app.element_at(at.x, at.y)?;
    if !el.element("AXWindow").is_some_and(|w| w.same(&win))
        || !roles::native_route(in_web_area(&el))
    {
        return None;
    }
    let mut area = None;
    for _ in 0..12 {
        if el.string("AXRole").as_deref() == Some("AXScrollArea") {
            area = Some(el);
            break;
        }
        el = el.element("AXParent")?;
    }
    let area = area?;
    let visible = area.frame()?;
    let content = area
        .elements("AXChildren")
        .into_iter()
        .find(|c| !matches!(c.string("AXRole").as_deref(), Some("AXScrollBar") | None))?;
    let doc = content.frame()?;
    // Everything is read before anything is written: a view this cannot
    // scroll gets the events instead.
    let mut plan = Vec::new();
    for (bar_attr, lines, doc_len, vis_len) in [
        ("AXVerticalScrollBar", dy, doc.height, visible.height),
        ("AXHorizontalScrollBar", dx, doc.width, visible.width),
    ] {
        if lines == 0.0 {
            continue;
        }
        let bar = area.element(bar_attr)?;
        let span = doc_len - vis_len;
        if span <= 0.0 || !bar.settable("AXValue") {
            return None;
        }
        let before = readback::Known::number(&bar, "AXValue")?;
        let wanted = (before.get() + lines * LINE_POINTS / span).clamp(0.0, 1.0);
        plan.push((
            bar,
            before,
            readback::ScrollDestination { value: wanted, tolerance: 1.0 / span },
        ));
    }
    (!plan.is_empty()).then_some(plan)
}

/// Moves the planned bars, not in the person's app and not under another
/// session's scope (`None`: the events instead, nothing written).
pub(super) fn ax_scroll_run(
    d: &MacDesktop,
    t: &Target,
    at: Point,
    plan: ScrollPlan,
) -> DResult<Option<ActionOutcome>> {
    // From here on a write was tried: a failure is reported, no events.
    let written = gated(d, t, || {
        let mut failed = false;
        for (bar, before, wanted) in &plan {
            if (wanted.value - *before.get()).abs() < 1e-9 {
                continue;
            }
            if Cf::number_f64(wanted.value).is_none_or(|cf| bar.set("AXValue", &cf).is_err()) {
                failed = true;
            }
        }
        failed
    })?;
    let AxWrite::Done(failed) = written else { return Ok(None) };
    let check = readback::Check::scroll_planned(plan);
    let mut out = if !failed && check.states_change() && check.holds() == Some(true) {
        ActionOutcome::confirmed("ax_scroll_bar")
    } else {
        let mut out = ActionOutcome::delivered("ax_scroll_bar");
        if failed {
            out.note = "a scroll bar did not take its new position through accessibility; no scroll events were posted after it".into();
        }
        out
    };
    // At the end it scrolls toward, wanted == before: the read-back states no change.
    out.expect = d.keep_check(Some(check));
    Ok(Some(out.showing("scroll").at(at)))
}
