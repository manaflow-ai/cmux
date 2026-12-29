//! New-tab placement checks, web-page probe context, widget sizing, and reload outcome formatting.

use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use super::super::{Field as _, exit};
use super::{Phase, Problem, TYPES_FILE};

/// The page Cmd-T draws, from the settings file the app reads
/// (`tabs.newTabApp`, `tabs.nativeNewTabPage`; Swift `NewTabAppSetting`).
#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct NewTabPick {
    /// The app named in `tabs.newTabApp`; None when unset.
    pub app: Option<String>,
    /// `tabs.nativeNewTabPage` is on: that page never draws an extension.
    pub native: bool,
}

impl NewTabPick {
    /// The pick in the settings file (`cmux_config::config_path`); a missing
    /// or unreadable file is the defaults: cmux's own page.
    pub(crate) fn read() -> Self {
        std::fs::read_to_string(cmux_config::config_path())
            .map_or_else(|_| Self::default(), |t| Self::of(&t))
    }

    pub(crate) fn of(text: &str) -> Self {
        let Ok(root) = cmux_config::jsonc::parse(text) else { return Self::default() };
        let at = |key: &str| cmux_config::value::value_at(&root, &["tabs", key]).cloned();
        Self {
            app: at("newTabApp").and_then(|v| v.as_str().map(str::to_owned)),
            native: at("nativeNewTabPage").and_then(|v| v.as_bool()) == Some(true),
        }
    }

    /// Why `id`'s New Tab page is not the one Cmd-T draws, with the step that
    /// makes it so; None when it is.
    pub(crate) fn not_shown(&self, id: &str) -> Option<String> {
        if self.native {
            return Some(format!(
                "the native New Tab page is on, which draws no extension: cmux settings set tabs.nativeNewTabPage false{}",
                if self.app.as_deref() == Some(id) {
                    String::new()
                } else {
                    format!(" and cmux settings set tabs.newTabApp {id}")
                }
            ));
        }
        match self.app.as_deref() {
            Some(app) if app == id => None,
            Some(app) => {
                Some(format!("tabs.newTabApp names {app}: cmux settings set tabs.newTabApp {id}"))
            }
            None => Some(format!(
                "tabs.newTabApp is unset, so cmux draws its own page: cmux settings set tabs.newTabApp {id}"
            )),
        }
    }
}

/// Where each contribution shows, from the manifest. `shown` is the app's
/// record (installed, on, not hidden); a New Tab view also needs the
/// person's pick (`new_tab`), so it is never reported as shown without it.
pub(crate) fn placements(
    manifest: &Value,
    id: &str,
    shown: bool,
    new_tab: &NewTabPick,
) -> Vec<Value> {
    let Some(implements) = manifest.get("implements").and_then(Value::as_object) else {
        return Vec::new();
    };
    implements
        .iter()
        .map(|(interface, entry)| {
            let place = match interface.as_str() {
                "cmux.section/1" => {
                    match entry.pointer("/options/defaultRegion").and_then(Value::as_str) {
                        Some(region) => format!("sidebar, {region} region"),
                        None => "sidebar".into(),
                    }
                }
                "cmux.session.info.section/1" => "the agent pane's Session Info".into(),
                "cmux.pane/1" => "a tab (Open in the Command Palette)".into(),
                "cmux.newtab/1" => {
                    "over the New Tab composer, once you pick it (cmux settings set tabs.newTabApp <id>)"
                        .into()
                }
                "cmux.widget/1" => "a widget the person adds from Edit Widgets > Add Widget (New Tab page or sidebar)".into(),
                "cmux.sidebar.rows/1" => "workspace rows in the sidebar".into(),
                "cmux.composer.command/1" => "the agent chat composer's / menu".into(),
                "cmux.composer.mention/1" => "the agent chat composer's @ completions".into(),
                "cmux.composer.chip/1" => "the agent chat composer's context chips".into(),
                "cmux.chat.widget/1" => {
                    match entry.pointer("/options/tools").and_then(Value::as_array) {
                        Some(tools) if !tools.is_empty() => format!(
                            "the agent chat, under tool calls named {}",
                            tools.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", ")
                        ),
                        _ => "the agent chat, for widget parts that name this extension".into(),
                    }
                }
                other => other.to_string(),
            };
            let held = (interface == "cmux.newtab/1").then(|| new_tab.not_shown(id)).flatten();
            json!({ "interface": interface, "where": place, "shown": shown && held.is_none(), "why": held })
        })
        .collect()
}

/// The web panes (`render: web`) of `manifest` as the daemon hosts them: its
/// record's `web_pages`. A page the manifest declares that the daemon does
/// not list is a load problem (a daemon older than web panes, or a page its
/// rules refused), so `--once` fails instead of reporting a pane that never
/// opens.
pub(crate) fn web_check(manifest: &Value, record: Option<&Value>) -> Result<Vec<Value>, Problem> {
    let served: Vec<Value> = record
        .and_then(|r| r.get("web_pages"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    for page in cmux_app_manifest::web_pages(manifest) {
        if !served.iter().any(|s| s.field("interface").as_str() == Some(page.interface.as_str())) {
            return Err(Problem {
                field: Some(format!("/implements/{}/web", page.interface.replace('/', "~1"))),
                ..Problem::message(format!(
                    "cmux does not host the web page of {} ({}/{}); run `cmux version` to compare the CLI and the daemon",
                    page.interface, page.root, page.entry
                ))
            });
        }
    }
    Ok(served)
}

/// The context the load check mounts `interface` with: a widget mounts as a tile of its default
/// size in the first place it goes (the daemon builds the rest of its context); anything else
/// renders with no context.
pub(crate) fn probe_context(manifest: &Value, interface: &str) -> Value {
    if interface != "cmux.widget/1" {
        return json!({});
    }
    let options = manifest.pointer("/implements/cmux.widget~11/options");
    let sizes: Vec<&str> = options
        .and_then(|o| o.get("sizes"))
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let default = options
        .and_then(|o| o.get("defaultSize"))
        .and_then(Value::as_str)
        .or_else(|| sizes.first().copied())
        .unwrap_or("small");
    // The place first (New Tab unless the widget goes only in the sidebar), then a size it takes:
    // the sidebar holds small and medium.
    let newtab = widget_in_newtab(options);
    let (place, size) = if newtab {
        ("newtab", default)
    } else if default != "large" {
        ("sidebar", default)
    } else {
        ("sidebar", sizes.iter().copied().find(|s| *s != "large").unwrap_or("small"))
    };
    json!({ "place": place, "size": size, "instance": "ext-dev-probe" })
}

/// Whether a widget's options let it go on the New Tab page (no `places`: it does).
fn widget_in_newtab(options: Option<&Value>) -> bool {
    let places = options.and_then(|o| o.get("places")).and_then(Value::as_array);
    places.is_none_or(|list| list.iter().any(|p| p == "newtab"))
}

/// Every size a widget declares (`options.sizes`; none: the probe's one) with a context a
/// place takes it in: `ext shot --record` renders each, so review checks them all. A size no
/// place holds (large, for a sidebar-only widget) is left out.
pub(crate) fn widget_sizes(manifest: &Value) -> Vec<(String, Value)> {
    let options = manifest.pointer("/implements/cmux.widget~11/options");
    let declared: Vec<String> = options
        .and_then(|o| o.get("sizes"))
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).map(str::to_string).collect())
        .unwrap_or_default();
    if declared.is_empty() {
        let context = probe_context(manifest, "cmux.widget/1");
        let size = context.get("size").and_then(Value::as_str).unwrap_or("small").to_string();
        return vec![(size, context)];
    }
    let newtab = widget_in_newtab(options);
    let mut out: Vec<(String, Value)> = Vec::new();
    for size in declared {
        if out.iter().any(|(seen, _)| *seen == size) {
            continue;
        }
        let place = if newtab {
            "newtab"
        } else if size != "large" {
            "sidebar"
        } else {
            continue;
        };
        let context = json!({ "place": place, "size": size, "instance": "ext-dev-probe" });
        out.push((size, context));
    }
    out
}

/// The interfaces that draw a view (a scene): the load check mounts these first.
pub(super) const VIEWS: [&str; 5] = [
    "cmux.section/1",
    "cmux.pane/1",
    "cmux.session.info.section/1",
    "cmux.newtab/1",
    "cmux.widget/1",
];

/// The interface the load check mounts: a view that renders with no context, else any
/// export (an opener, a mention) so its script still loads.
pub(crate) fn probe_interface(manifest: &Value) -> Option<String> {
    let implements = manifest.get("implements")?.as_object()?;
    let has_export = |name: &str| implements.get(name).and_then(|e| e.get("export")).is_some();
    view_interface(manifest).or_else(|| implements.keys().find(|name| has_export(name)).cloned())
}

/// The view interface the extension draws, or `None` when it draws no view (an opener, a
/// command): only a drawn view has scenes to record and check.
pub(crate) fn view_interface(manifest: &Value) -> Option<String> {
    let implements = manifest.get("implements")?.as_object()?;
    let has_export = |name: &str| implements.get(name).and_then(|e| e.get("export")).is_some();
    VIEWS.iter().find(|name| has_export(name)).map(|name| name.to_string())
}

/// One reload's result (`--once --json` prints it).
#[derive(Debug, Clone)]
pub(crate) struct Outcome {
    pub phase: Phase,
    pub errors: Vec<Problem>,
    pub app: Option<String>,
    pub folder: Option<PathBuf>,
    pub build: Option<&'static str>,
    pub build_note: Option<String>,
    pub build_ms: Option<u128>,
    pub reload_ms: Option<u128>,
    pub changed: bool,
    pub installed: Option<bool>,
    pub placed: Vec<Value>,
    pub probe: Option<String>,
    /// The outline of the probe's first scene (`scene.rs`): what the view rendered.
    pub scene: Vec<String>,
    /// The design check of that scene (`design.rs`): warnings, never a failed load.
    pub design: Vec<super::super::design::Finding>,
    /// The scenes' ops as the probe drew them, each by its name in a recorded file
    /// (`cmux.widget/1 small` for a widget, the interface for the rest): what
    /// `ext shot --record` writes to `preview/scenes.json`. The first is the probe's;
    /// with [`Session::every_size`] a widget's other declared sizes follow.
    pub recorded: Vec<(String, Value)>,
    pub logs: Vec<Value>,
    pub next: Option<String>,
    /// The line that says this folder took over a copy `ext add` made ([`claim`]).
    pub switched: Option<String>,
    /// `ext shot --no-reload`: the running instance, not reloaded ([`Session::running`]).
    pub live: bool,
    /// Ctrl-C ended the reload.
    pub interrupted: bool,
    /// `cmux-app.d.ts` was rewritten from the running cmux (API version).
    pub types_updated: Option<String>,
    /// The web panes (`render: web`) the daemon hosts for the app (its
    /// record's `web_pages`): `{interface, root, entry, symbol}` each.
    pub web: Vec<Value>,
}

impl Outcome {
    pub(crate) fn new(phase: Phase) -> Self {
        Self {
            phase,
            errors: Vec::new(),
            app: None,
            folder: None,
            build: None,
            build_note: None,
            build_ms: None,
            reload_ms: None,
            changed: false,
            installed: None,
            placed: Vec::new(),
            probe: None,
            scene: Vec::new(),
            design: Vec::new(),
            recorded: Vec::new(),
            logs: Vec::new(),
            next: None,
            switched: None,
            live: false,
            interrupted: false,
            types_updated: None,
            web: Vec::new(),
        }
    }

    pub(crate) fn failed(mut self, phase: Phase, errors: Vec<Problem>) -> Self {
        self.phase = phase;
        self.errors = errors;
        self
    }

    pub(crate) fn ok(&self) -> bool {
        self.phase == Phase::Done
    }

    /// The exit code: the phase that failed, or 130 after Ctrl-C.
    pub(crate) fn exit_code(&self) -> i32 {
        if self.interrupted { exit::INTERRUPTED } else { self.phase.exit_code() }
    }

    pub(crate) fn to_json(&self, dir: &Path) -> Value {
        json!({
            "ok": self.ok(),
            "phase": self.phase.name(),
            "exitCode": self.exit_code(),
            "app": self.app,
            "dir": dir,
            "installedAt": self.folder,
            "errors": self.errors.iter().map(Problem::to_json).collect::<Vec<_>>(),
            "build": self.build,
            "buildNote": self.build_note,
            "buildMs": self.build_ms,
            "reloadMs": self.reload_ms,
            "changed": self.changed,
            "installed": self.installed,
            "placed": self.placed,
            "probe": self.probe,
            "scene": self.scene,
            "design": self.design.iter().map(super::super::design::Finding::to_json).collect::<Vec<_>>(),
            "logs": self.logs,
            "next": self.next,
            "switched": self.switched,
            "live": self.live,
            "typesUpdated": self.types_updated,
            "web": self.web,
        })
    }

    /// The one line `ext dev` prints for a reload, after the line that says this folder took
    /// over an added copy, when it did.
    pub(crate) fn line(&self) -> String {
        match &self.switched {
            Some(switched) => format!("{switched}\n{}", self.reload_line()),
            None => self.reload_line(),
        }
    }

    fn reload_line(&self) -> String {
        let errors = || {
            let mut text = String::new();
            for problem in &self.errors {
                text.push_str("\n  ");
                text.push_str(&problem.text().replace('\n', "\n  "));
            }
            text
        };
        match self.phase {
            Phase::Done if self.live => {
                let mut line = "the running instance, not reloaded (its live state)".to_string();
                if self.installed == Some(false) {
                    line.push_str(", a preview (not installed)");
                }
                line
            }
            Phase::Done if !self.changed && self.reload_ms.is_none() => {
                "no change to the files cmux loads".into()
            }
            Phase::Done => {
                let mut line = match self.reload_ms {
                    Some(ms) => format!("reloaded in {ms} ms"),
                    None => "reloaded".into(),
                };
                if let Some(ms) = self.build_ms {
                    line.push_str(&format!(" (build {ms} ms)"));
                }
                if self.installed == Some(false) {
                    line.push_str(", as a preview (not installed)");
                }
                if !self.web.is_empty() {
                    let count = self.web.len();
                    line.push_str(&format!(
                        "; {count} web pane{} reloads in place",
                        if count == 1 { "" } else { "s" }
                    ));
                }
                if let Some(version) = &self.types_updated {
                    line.push_str(&format!("; {TYPES_FILE} now matches this cmux (API {version})"));
                }
                if !self.design.is_empty() {
                    let count = self.design.len();
                    line.push_str(&format!(
                        "; {count} design warning{}:",
                        if count == 1 { "" } else { "s" }
                    ));
                    for text in super::super::design::lines(&self.design) {
                        line.push_str("\n  ");
                        line.push_str(&text.replace('\n', "\n  "));
                    }
                }
                line
            }
            Phase::Manifest => format!("manifest invalid:{}", errors()),
            Phase::Build => format!("build failed:{}", errors()),
            Phase::Daemon => format!("cmux is not reachable:{}", errors()),
            Phase::Reload => format!("not reloaded:{}", errors()),
            Phase::Load => {
                format!("load failed (the last good version stays live):{}", errors())
            }
        }
    }
}

