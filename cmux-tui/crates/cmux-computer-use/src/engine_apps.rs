//! Apps and windows as one agent sees them: the window list, app names
//! and the policy identity of a window, and the agent's own app copies
//! ([`crate::app_copy`]): another session's copy is not listed to it and
//! cannot be acted on, and a copy matches policy as the app it copies.

use super::*;
use crate::app_copy::{AppCopies, Bounds, CopyHost, Step};
use crate::desktop::App;

/// The engine's app copies: the host the parts name, else the desktop's.
pub(super) fn open_copies(
    host: Option<Arc<dyn CopyHost>>,
    desktop: &Arc<dyn Desktop>,
    state_dir: Option<&std::path::Path>,
) -> Option<Arc<AppCopies>> {
    host.or_else(|| desktop.app_copy_host(state_dir)).map(|h| AppCopies::new(h, Bounds::default()))
}

impl Engine {
    /// Agents' own app copies, when this desktop runs them.
    pub fn app_copies(&self) -> Option<&Arc<AppCopies>> {
        self.copies.as_ref()
    }

    /// A call of the session starts: its copies run until the step drops.
    pub(super) fn copy_step(&self, ctx: &CallContext) -> Option<Step> {
        self.copies.as_ref().map(|c| c.step(&ctx.session))
    }

    pub(super) fn end_copies(&self, session: &str) {
        if let Some(copies) = &self.copies {
            copies.end(session);
        }
    }

    /// launch_app's start: the app itself, or with `own_copy` the session's
    /// own copy of it (its own id; policy sees the app it copies).
    pub(super) fn start_app(
        &self,
        ctx: &CallContext,
        args: &Value,
        launch: &str,
    ) -> Result<App, ToolOutput> {
        if !args.get("own_copy").and_then(Value::as_bool).unwrap_or(false) {
            return self.desktop.launch_app(launch).map_err(|e| ToolOutput::desktop(&e));
        }
        let Some(copies) = &self.copies else {
            return Err(ToolOutput::error(
                "unsupported",
                "this desktop cannot run an app copy of an agent's own; launch the app without own_copy",
            ));
        };
        copies.lease(&ctx.session, launch).map_err(|e| ToolOutput::desktop(&e))
    }

    /// The id policy and approvals match on: an agent's app copy is the app
    /// it is a copy of (its deny list entry, its approvals).
    pub(super) fn policy_id(&self, app_id: &str) -> String {
        self.copies
            .as_ref()
            .and_then(|c| c.original_of(app_id))
            .unwrap_or_else(|| app_id.to_string())
    }

    /// Whether `pid` is not another session's app copy: an agent sees and
    /// acts in its own copies and the shared desktop, never another agent's.
    pub(super) fn visible_to(&self, ctx: &CallContext, pid: u32) -> bool {
        self.copies
            .as_ref()
            .and_then(|c| c.owner_of_pid(pid))
            .is_none_or(|owner| owner == ctx.session)
    }

    /// A call on a window of another session's app copy is answered as if
    /// there were no such window.
    pub(super) fn refuse_others_copy(&self, ctx: &CallContext, args: &Value) -> Option<ToolOutput> {
        let copies = self.copies.as_ref()?;
        if !copies.others_hold_copies(&ctx.session) {
            return None;
        }
        let id = args_str(args, "window_id")?;
        let window = self.desktop.window(id).ok().flatten()?;
        if self.visible_to(ctx, window.pid) {
            return None;
        }
        Some(ToolOutput::error(
            "target_not_found",
            format!("no window {id:?}; call list_windows for current ids"),
        ))
    }

    /// Windows as list_windows answers them (`window_id`, `app_name`; a
    /// blocked app's title emptied and marked denied), those `keep` takes.
    pub(super) fn window_list(
        &self,
        config: &PolicyConfig,
        keep: impl Fn(&Window) -> bool,
    ) -> Result<Vec<Value>, ToolOutput> {
        let saved = self.sessions.saved();
        let names = self.app_names();
        Ok(self
            .windows()?
            .into_iter()
            .filter(|w| keep(w))
            .map(|w| {
                let t = self.target_of(&w, &names);
                let blocked = self.blocked(config, &saved, &t);
                let mut v = serde_json::to_value(&w).unwrap_or(Value::Null);
                set_key(&mut v, "window_id", json!(w.id));
                if let Some(o) = v.as_object_mut() {
                    o.remove("id");
                }
                set_key(&mut v, "app_name", json!(t.name));
                if let Some(r) = blocked {
                    set_key(&mut v, "title", json!(""));
                    set_key(&mut v, "denied", json!(true));
                    set_key(&mut v, "denied_reason", json!(r.code()));
                }
                v
            })
            .collect())
    }

    pub(super) fn app_names(&self) -> HashMap<String, String> {
        self.desktop
            .list_apps()
            .map(|apps| apps.into_iter().map(|a| (a.id.to_ascii_lowercase(), a.name)).collect())
            .unwrap_or_default()
    }

    /// The app of one window, named by the desktop's lookup for it alone.
    pub(super) fn app_of(&self, window: &Window) -> TargetApp {
        TargetApp {
            id: self.policy_id(&window.app_id),
            name: self.desktop.app_name(window).unwrap_or_else(|| window.app_id.clone()),
        }
    }

    pub(super) fn target_of(&self, window: &Window, names: &HashMap<String, String>) -> TargetApp {
        TargetApp {
            id: self.policy_id(&window.app_id),
            name: names
                .get(&window.app_id.to_ascii_lowercase())
                .cloned()
                .unwrap_or_else(|| window.app_id.clone()),
        }
    }
}
