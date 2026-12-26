//! The acting half of [`Engine`]: window geometry, pointer targets, the
//! agent cursor glide, `click`, `screenshot`, paced typing, `wait` and the
//! call's settle mode. Moved out of engine.rs unchanged.

use super::*;

impl Engine {
    pub(super) fn geometry_for(&self, ctx: &CallContext, window: &Window) -> Geometry {
        lock(&self.seen)
            .get(&(ctx.session.clone(), format!("w:{}", window.id)))
            .map(|(g, _)| *g)
            .unwrap_or(Geometry {
                width: window.frame.width as u32,
                height: window.frame.height as u32,
                points_per_pixel: 1.0,
                points_per_pixel_y: 1.0,
                origin: Point { x: window.frame.x, y: window.frame.y },
            })
    }

    /// How the agent's pixels of `window` map to the desktop: its latest
    /// screenshot of the window, at the window's origin now (a window that
    /// moved since is still hit where the agent saw it). Refused when the
    /// session has no screenshot of the window (a retry, a worker restart, an
    /// ended session: a guessed scale is twice off on a Retina display), or
    /// when the window's size changed since (the pixels no longer say where).
    pub(super) fn pixel_geometry(
        &self,
        ctx: &CallContext,
        window: &Window,
    ) -> Result<Geometry, ToolOutput> {
        let stored = lock(&self.seen)
            .get(&(ctx.session.clone(), format!("w:{}", window.id)))
            .map(|(g, _)| *g);
        let Some(g) = stored else {
            return Err(ToolOutput::error(
                "no_screenshot",
                format!(
                    "x and y are pixels of your latest screenshot of window {}, and there is none in this session (after a retry or a restart, or it ended). Take a screenshot of this window first, or pass element_id.",
                    window.id
                ),
            ));
        };
        let (w, h) = (g.width as f64 * g.points_per_pixel, g.height as f64 * g.points_per_pixel_y);
        if (w - window.frame.width).abs() > 2.0 || (h - window.frame.height).abs() > 2.0 {
            return Err(ToolOutput::error(
                "window_resized",
                format!(
                    "window {} is {}x{} points now and was {}x{} in your latest screenshot of it, so its pixels no longer say where to act. Take a new screenshot of it first, or pass element_id.",
                    window.id,
                    window.frame.width.round(),
                    window.frame.height.round(),
                    w.round(),
                    h.round()
                ),
            ));
        }
        Ok(Geometry { origin: Point { x: window.frame.x, y: window.frame.y }, ..g })
    }

    pub(super) fn pointer_target(
        &self,
        ctx: &CallContext,
        window: &Window,
        args: &Value,
    ) -> Result<PointerTarget, ToolOutput> {
        if let Some(element) = args_str(args, "element_id") {
            return Ok(PointerTarget::Element {
                window_id: window.id.clone(),
                element_id: element.to_string(),
            });
        }
        // Only an entirely omitted point means scroll at the window center.
        // A partial or malformed coordinate pair must never select a fallback.
        let point = if args.get("x").is_none() && args.get("y").is_none() {
            center(&window.frame)
        } else {
            let x = need_f64(args, "x")?;
            let y = need_f64(args, "y")?;
            let g = self.pixel_geometry(ctx, window)?;
            window_pixel_point(&g, window, x, y)?
        };
        Ok(PointerTarget::Point { window_id: window.id.clone(), point })
    }

    pub(super) fn glide(&self, ctx: &CallContext, at: Point) {
        self.cursor.show(CursorEvent::Move {
            session: ctx.session.clone(),
            label: ctx.label.clone(),
            at,
        });
    }

    pub(super) fn outcome(
        &self,
        ctx: &CallContext,
        out: crate::desktop::ActionOutcome,
    ) -> ToolOutput {
        if let Some(at) = out.cursor_at {
            self.glide(ctx, at);
        }
        ToolOutput::ok(serde_json::to_value(&out).unwrap_or(Value::Null))
    }

    pub(super) fn click(
        &self,
        config: &PolicyConfig,
        ctx: &CallContext,
        args: &Value,
    ) -> Result<(ToolOutput, Option<TargetApp>), ToolOutput> {
        let button = parse_button(args)?;
        let delivery = parse_delivery(args)?;
        let count = args.get("count").and_then(Value::as_u64).unwrap_or(1).clamp(1, 3) as u8;
        let modifiers: Vec<String> = args
            .get("modifiers")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(str::to_string).collect())
            .unwrap_or_default();
        let modifiers = KeyCombo::parse_modifiers(&modifiers)
            .map_err(|e| ToolOutput::error("invalid_arguments", e))?;
        let (window, target) = self.pointer_window(ctx, args, "click")?;
        if args_str(args, "menu_item").is_some() && !self.desktop.picks_menu_items() {
            return Err(ToolOutput::error(
                "unsupported",
                "menu_item is not supported on this platform yet; click to open the menu, then press its item",
            ));
        }
        let app = self.act_on(config, ctx, &window, delivery, true)?;
        self.sync_preview_window(ctx, &window, &app);
        let target = match target {
            Some(t) => t,
            None => self.pointer_target(ctx, &window, args)?,
        };
        let point = match &target {
            PointerTarget::Point { point, .. } if args_str(args, "window_id").is_some() => {
                Some(*point)
            }
            _ => None,
        };
        let guarded = self.guard(ctx, "click", &window, args, point)?;
        if let Some(done) = guarded.done {
            return Ok((done, Some(app)));
        }
        let target = match (guarded.element, target) {
            (Some(element_id), PointerTarget::Element { window_id, .. }) => {
                PointerTarget::Element { window_id, element_id }
            }
            (_, target) => target,
        };
        if let PointerTarget::Point { point, .. } = &target {
            self.glide(ctx, *point);
        }
        let out = self
            .hands()?
            .click(
                &target,
                &ClickSpec {
                    button,
                    count,
                    modifiers,
                    delivery,
                    gap: if self.settle_mode(args) == SettleMode::Anthropic {
                        ANTHROPIC_CLICK_GAP
                    } else {
                        Duration::ZERO
                    },
                    menu_item: args_str(args, "menu_item").map(str::to_string),
                },
            )
            .map_err(|e| ToolOutput::desktop(&e))?;
        let at = out.cursor_at.or(match &target {
            PointerTarget::Point { point, .. } => Some(*point),
            PointerTarget::Element { .. } => None,
        });
        if let Some(at) = at {
            self.cursor.show(CursorEvent::Click {
                session: ctx.session.clone(),
                label: ctx.label.clone(),
                at,
                button: format!("{button:?}").to_lowercase(),
                count,
            });
        }
        Ok((ToolOutput::ok(serde_json::to_value(&out).unwrap_or(Value::Null)), Some(app)))
    }

    pub(super) fn screenshot(
        &self,
        config: &PolicyConfig,
        ctx: &CallContext,
        args: &Value,
    ) -> Result<(ToolOutput, Option<TargetApp>), ToolOutput> {
        self.capture_for(config, ctx, args, true, Check::Authorize)
    }

    /// Types `text` the way Anthropic's reference tool does: in groups of
    /// [`ANTHROPIC_TYPING_GROUP`] characters, [`ANTHROPIC_TYPING_DELAY`]
    /// between keys. Every character goes to `element` (when one was given),
    /// so each passes the same route, focus guard and caret gate: none lands
    /// in another field that happens to have focus. A refusal partway says
    /// how many characters went into the element first. The result is
    /// confirmed only when every character was.
    pub(super) fn type_paced(
        &self,
        window_id: &str,
        element: Option<&str>,
        text: &str,
        delivery: Delivery,
    ) -> Result<crate::desktop::ActionOutcome, ToolOutput> {
        let chars: Vec<char> = text.chars().collect();
        let mut last = crate::desktop::ActionOutcome::default();
        let mut sent = 0usize;
        let mut all_confirmed = true;
        for group in chars.chunks(ANTHROPIC_TYPING_GROUP) {
            for (i, c) in group.iter().enumerate() {
                if i > 0 {
                    (self.sleep)(ANTHROPIC_TYPING_DELAY);
                }
                // Checkpoint: the person's Stop ends the typing between two keys.
                stop::checkpoint(sent > 0).map_err(|e| ToolOutput::desktop(&e))?;
                last = match self.desktop.type_text(window_id, element, &c.to_string(), delivery) {
                    Ok(out) => out,
                    Err(e @ DesktopError::Stopped { .. }) => {
                        return Err(ToolOutput::desktop(&e.after(sent)));
                    }
                    Err(e) if sent > 0 => {
                        let mut out = ToolOutput::desktop(&e);
                        set_key(&mut out.body, "typed_before_refusal", Value::from(sent as u64));
                        let error = Value::from(format!(
                            "{}; {sent} of {} characters were typed {} before this, and none after",
                            out.body.get("error").and_then(Value::as_str).unwrap_or("refused"),
                            chars.len(),
                            if element.is_some() { "into the element" } else { "at the caret" }
                        ));
                        set_key(&mut out.body, "error", error);
                        return Err(out);
                    }
                    Err(e) => return Err(ToolOutput::desktop(&e)),
                };
                sent += 1;
                all_confirmed &= last.evidence == "confirmed";
            }
        }
        // One character's read-back cannot confirm the whole text.
        if !all_confirmed && chars.len() > 1 {
            last.evidence = "delivered".into();
            last.expect = None;
            if last.note.is_empty() {
                last.note = format!(
                    "typed {} characters one by one; not every one was confirmed",
                    chars.len()
                );
            }
        }
        Ok(last)
    }

    /// `wait`: sleeps `ms` (default [`WAIT_DEFAULT`], at most [`WAIT_MAX`];
    /// `duration` in seconds is read too, as Anthropic's tool takes it), then
    /// returns the window's state, or a display screenshot without a window.
    pub(super) fn wait(
        &self,
        config: &PolicyConfig,
        ctx: &CallContext,
        args: &Value,
    ) -> Result<(ToolOutput, Option<TargetApp>), ToolOutput> {
        let wanted = match (args_f64(args, "ms"), args_f64(args, "duration")) {
            (Some(ms), _) => ms,
            (None, Some(seconds)) => seconds * 1000.0,
            (None, None) => WAIT_DEFAULT.as_millis() as f64,
        };
        if wanted < 0.0 {
            return Err(ToolOutput::error("invalid_arguments", "the wait cannot be negative"));
        }
        if wanted > WAIT_MAX.as_millis() as f64 {
            return Err(ToolOutput::error(
                "invalid_arguments",
                format!("a wait is at most {} s", WAIT_MAX.as_secs()),
            ));
        }
        let waited = Duration::from_millis(wanted.round() as u64);
        let target = match args_str(args, "window_id") {
            Some(id) => {
                let window = self.window(id)?;
                let app = self.app_of(&window);
                self.authorize(config, ctx, Access::Observe, Some(&app), false)?;
                Some((id.to_string(), app))
            }
            None => {
                self.authorize(config, ctx, Access::Observe, None, false)?;
                None
            }
        };
        self.pause(waited)?;
        let mut out = ToolOutput::ok(json!({"waited_ms": waited.as_millis() as u64}));
        match target {
            Some((id, app)) => {
                self.attach_state(ctx, &id, &app, &mut out, SettleMode::Openai, false, None);
                Ok((out, Some(app)))
            }
            None => {
                let (shot, _) = self.capture_for(
                    config,
                    ctx,
                    &json!({"force": true}),
                    false,
                    Check::Authorize,
                )?;
                set_key(&mut out.body, "state", shot.body);
                out.png_base64 = shot.png_base64;
                Ok((out, None))
            }
        }
    }

    /// The call's `settle` argument, else the setting.
    pub(super) fn settle_mode(&self, args: &Value) -> SettleMode {
        args_str(args, "settle").and_then(SettleMode::parse).unwrap_or(self.config().settle)
    }
}

/// Screenshot coordinates are half-open: the right and bottom edges are outside.
pub(super) fn screenshot_pixel_point(
    g: &Geometry,
    x: f64,
    y: f64,
    code: &'static str,
) -> Result<Point, ToolOutput> {
    if !(x >= 0.0 && y >= 0.0 && x < f64::from(g.width) && y < f64::from(g.height)) {
        return Err(ToolOutput::error(
            code,
            format!(
                "Point is outside the latest {}x{} screenshot. Take a new screenshot and use its pixels.",
                g.width, g.height
            ),
        ));
    }
    Ok(g.to_global(x, y))
}

pub(super) fn window_pixel_point(
    g: &Geometry,
    window: &Window,
    x: f64,
    y: f64,
) -> Result<Point, ToolOutput> {
    let p = screenshot_pixel_point(g, x, y, "point_outside_window")?;
    // The captured extent and the current window may differ by the resize
    // tolerance. Never dispatch to a point outside the current window.
    if !contains(&window.frame, p) {
        return Err(ToolOutput::error(
            "point_outside_window",
            "Point is outside the current window. Take a new screenshot of it.",
        ));
    }
    Ok(p)
}

/// A window point from two pixel arguments of `args`, refused like `window_pixel_point`.
pub(super) fn window_pixel_args(
    g: &Geometry,
    window: &Window,
    args: &Value,
    x: &str,
    y: &str,
) -> Result<Point, ToolOutput> {
    window_pixel_point(g, window, need_f64(args, x)?, need_f64(args, y)?)
}
