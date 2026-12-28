//! Terminal defaults and direct resizes: default colors and their durable override, the resource terminal defaults update, and resize_surface*.

use super::*;

/// A `set-default-colors` push: the fields it names, its palette (which replaces the whole palette) and whether it
/// replaces every field (`complete`, unnamed fields clear).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct DefaultColorsPush {
    /// The fields the push names; a `None` field leaves the layer below.
    pub(crate) colors: DefaultColors,
    /// The palette the push names, replacing every entry; `None` leaves the layer below.
    pub(crate) palette: Option<[Option<crate::Rgb>; 256]>,
    /// The push replaces every field: fields it does not name clear.
    pub(crate) complete: bool,
}

impl DefaultColorsPush {
    fn then(self, later: Self) -> Self {
        if later.complete {
            return later;
        }
        let mut merged = self;
        overlay_named_fields(&mut merged.colors, later.colors);
        if later.palette.is_some() {
            merged.palette = later.palette;
        }
        merged
    }

    fn over(&self, base: DefaultColors) -> DefaultColors {
        let mut colors = if self.complete { DefaultColors::default() } else { base };
        overlay_named_fields(&mut colors, self.colors);
        if let Some(palette) = self.palette {
            colors.palette = palette;
        }
        colors
    }
}

fn overlay_named_fields(colors: &mut DefaultColors, named: DefaultColors) {
    colors.fg = named.fg.or(colors.fg);
    colors.bg = named.bg.or(colors.bg);
    colors.cursor = named.cursor.or(colors.cursor);
    colors.selection_bg = named.selection_bg.or(colors.selection_bg);
    colors.selection_fg = named.selection_fg.or(colors.selection_fg);
    colors.cursor_style = named.cursor_style.or(colors.cursor_style);
    colors.cursor_blink = named.cursor_blink.or(colors.cursor_blink);
}

/// Where a mux's default colors come from, lowest first: the configured colors (the daemon's read of the Ghostty
/// config, or a durable `session.terminal_defaults.update`), the owner host's fg and bg filling a configured gap,
/// then the frontend's `set-default-colors` pushes (the app paints terminals with those, so they win). A config
/// reload replaces only the configured layer: the app dedupes its pushes and never sends unchanged colors again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct DefaultColorLayers {
    effective: DefaultColors,
    configured: DefaultColors,
    host: DefaultColors,
    pushed: Option<DefaultColorsPush>,
}

impl DefaultColorLayers {
    pub(crate) fn new(configured: DefaultColors) -> Self {
        Self { effective: configured, configured, host: DefaultColors::default(), pushed: None }
    }

    fn compose(&self, durable: bool) -> DefaultColors {
        let mut base = self.configured;
        if !durable {
            base.fg = base.fg.or(self.host.fg);
            base.bg = base.bg.or(self.host.bg);
        }
        self.pushed.map_or(base, |pushed| pushed.over(base))
    }
}

impl Mux {
    pub fn default_colors(&self) -> DefaultColors {
        self.default_colors.lock().unwrap().effective
    }

    /// Sets every default color as one complete frontend push: it stays over a later config reload.
    pub fn set_default_colors(&self, colors: DefaultColors) {
        self.push_default_colors(DefaultColorsPush {
            colors,
            palette: Some(colors.palette),
            complete: true,
        });
    }

    /// Applies a frontend's `set-default-colors` push over the configured colors.
    pub(crate) fn push_default_colors(&self, push: DefaultColorsPush) {
        self.update_default_color_layers(|layers| {
            layers.pushed = Some(layers.pushed.map_or(push, |pushed| pushed.then(push)));
            true
        });
    }

    /// The owner host's fg and bg, filling the configured colors' gaps (a headless owner's first client hands
    /// them over at startup). A durable session override takes no host fill.
    pub fn set_owner_host_default_colors(&self, host: DefaultColors) {
        self.update_default_color_layers(|layers| {
            layers.host = DefaultColors { fg: host.fg, bg: host.bg, ..Default::default() };
            true
        });
    }

    /// Replaces the configured colors (the daemon's Ghostty config read) unless a durable session override owns
    /// them. A frontend's pushed colors stay over the new configured colors.
    pub fn seed_default_colors_if_no_durable_override(&self, colors: DefaultColors) {
        self.update_default_color_layers(|layers| {
            if self.durable_terminal_defaults.load(Ordering::Acquire) {
                return false;
            }
            layers.configured = colors;
            true
        });
    }

    fn update_default_color_layers(&self, update: impl FnOnce(&mut DefaultColorLayers) -> bool) {
        let (surfaces, colors) = {
            let state = self.state.lock().unwrap();
            let mut layers = self.default_colors.lock().unwrap();
            if !update(&mut layers) {
                return;
            }
            let colors = layers.compose(self.durable_terminal_defaults.load(Ordering::Acquire));
            if layers.effective == colors {
                return;
            }
            layers.effective = colors;
            (unique_surface_runtimes(&state), colors)
        };
        for surface in surfaces {
            surface.set_default_colors(colors);
            self.emit_terminal_output(surface.id);
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn resource_update_terminal_defaults_selected(
        &self,
        selectors: crate::ResourceSelectors,
        fields: &Value,
        colors: DefaultColors,
        value: &Value,
        expected_revision: Option<u64>,
        mutation: &WorkspaceMutation,
    ) -> anyhow::Result<ResourcePatchCommit> {
        let mut intent_fields = fields.clone();
        if let Some(fields) = intent_fields.as_object_mut() {
            fields.remove("expected_revision");
        }
        let fingerprint = serde_json::json!({
            "operation":"session.terminal_defaults.update",
            "selectors":selectors,
            "fields":intent_fields,
        });
        let mut registry = self.workspace_registry.lock().unwrap();
        if let Some(replay) = registry.replay_resource_patch(
            mutation,
            "session.terminal_defaults.update",
            &fingerprint,
        )? {
            return Ok(replay);
        }
        let mut state = self.lock_state_pinned(&registry).unwrap();
        self.resolve_resource_path_in_state(
            &state,
            &registry,
            crate::ResourceTarget::Session,
            &selectors,
        )
        .map_err(anyhow::Error::new)?;
        let surfaces = unique_surface_runtimes(&state);
        let commit = registry.commit_resource_patch(
            mutation,
            "session.terminal_defaults.update",
            &fingerprint,
            None,
            expected_revision,
            &ResourcePatch { changes: Vec::new() },
            value,
            &Value::Array(Vec::new()),
        )?;
        state.resource_revision = commit.revision;
        self.durable_terminal_defaults.store(true, Ordering::Release);
        // An explicit durable update replaces every layer; a later frontend push goes over it again.
        *self.default_colors.lock().unwrap() = DefaultColorLayers::new(colors);
        for surface in &surfaces {
            surface.set_default_colors(colors);
        }
        drop(state);
        drop(registry);
        for surface in surfaces {
            self.emit_terminal_output(surface.id);
        }
        if !commit.replayed {
            self.publish_resource_event();
        }
        Ok(commit)
    }

    /// Resize a surface and broadcast the final clamped size when it actually
    /// changes. Browser workers broadcast after their asynchronous CDP work.
    pub fn resize_surface(&self, id: SurfaceId, cols: u16, rows: u16) -> anyhow::Result<bool> {
        self.resize_surface_with_reservation(id, cols, rows).map(|(accepted, _)| accepted)
    }

    pub fn resize_surface_with_reservation(
        &self,
        id: SurfaceId,
        cols: u16,
        rows: u16,
    ) -> anyhow::Result<(bool, Option<u64>)> {
        self.resize_surface_with_completion(id, cols, rows, None)
    }

    pub(super) fn resize_surface_with_completion(
        &self,
        id: SurfaceId,
        cols: u16,
        rows: u16,
        completion: Option<SurfaceResizeCompletion>,
    ) -> anyhow::Result<(bool, Option<u64>)> {
        let Some(surface) = self.surface(id) else {
            anyhow::bail!("unknown surface {id}");
        };
        // Not recorded as a client size here: internal resizes (e.g. the
        // sidebar plugin surface tracking the TUI rect every frame) also land
        // in this method and must not become the default for new surfaces.
        // Client interactions record explicitly at the protocol/TUI layers.
        let (cols, rows) = clamp_terminal_size(cols, rows);
        if surface.as_browser().is_some() {
            let reservation_id =
                surface.resize_reporting_completion(cols, rows, Box::new(|_| {}), completion)?;
            return Ok((reservation_id.is_some(), reservation_id));
        }
        let reports_asynchronously = surface.resize_reports_asynchronously();
        if !surface.resize(cols, rows)? {
            if let Some(completion) = completion {
                let _ = completion.send(Ok(()));
            }
            return Ok((false, None));
        }
        if reports_asynchronously {
            return Ok((true, None));
        }
        if let Some(completion) = completion {
            let _ = completion.send(Ok(()));
        }
        let (cols, rows) = surface.size();
        self.emit_terminal_resized(id, cols, rows, None);
        Ok((true, None))
    }
}
