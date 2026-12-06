//! `open`: a file, a diff or a web page in a cmux viewer tab, placed where the person
//! asked (right, left, below, above, here, a sticky column, a named pane or workspace),
//! in one call.
//!
//! Before it, "open notes.md on my left" took an agent a split, the app's `file.open`
//! with that split's pane as `target`, and often a docs search and a layout read; a
//! sticky column also needed a viewport column (only `pane_split` with `fit` or
//! `viewport_width` makes one) and `column_update`. Agents found that path in 0 of 4 samples
//! (tests/tool-evals open-r16b), and every open cost 2 to 4 steps (about 20k tokens a
//! step). This tool runs the same calls inside the server.

use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

use super::{Backend, Server, envelope, live_file, md_deck, pptx_view, tool_error, v2_tools};

pub(super) const NAME: &str = "open";

fn stage_key(open_id: &str, phase: &str) -> String {
    let mut hash = Sha256::new();
    for part in ["cmux.mcp.open.v1", open_id, phase] {
        hash.update(part.as_bytes());
        hash.update([0]);
    }
    format!("mcp-open-{:x}", hash.finalize())
}

pub(super) fn descriptor() -> Value {
    json!({
        "name": NAME,
        "title": "Open a file, diff or page",
        "description": "Open a file, a diff or a web page in a cmux viewer tab, where the person asked, in one call. kind: file (path), diff (path: a file or folder; none for the working tree's changes) or page (url). where: right (the column right of this chat, made when there is none), left, below, above (a new pane on that side of this chat's pane, or of pane), here (this chat's own pane), sticky (a column docked to edge, default right; an existing docked column takes it), pane (a tab in pane), workspace (a tab in that workspace, which stays in the background). The person's view stays unless focus is true. A .md file shows rendered in cmux's Markdown page (tables, Mermaid diagrams), which follows the file as it changes: open a plan or report you wrote there. A .pptx file previews as its slides (a strip and the current slide); a Markdown deck (a .slides.md file, or front matter slides: true) shows as slides with Present and Export PDF / .pptx (see the slides tool). A shown page, SVG, PDF, image or .pptx file reloads in its tab when the file changes (live, default true for those).",
        "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["kind"],
            "properties": {
                "kind": {"type": "string", "enum": ["file", "diff", "page"]},
                "path": {"type": "string", "minLength": 1, "description": "A file or folder: absolute, or relative to this chat's folder."},
                "url": {"type": "string", "minLength": 1, "description": "An http or https address."},
                "where": {"type": "string", "enum": ["right", "left", "below", "above", "here", "sticky", "pane", "workspace"], "description": "Default right."},
                "pane": {"type": "string", "description": "With pane: the pane that gets the tab. With left, below or above: the pane to split (default this chat's)."},
                "workspace": {"type": "string", "description": "With workspace: the workspace that gets the tab."},
                "edge": {"type": "string", "enum": ["right", "left", "top", "bottom"], "description": "With sticky: the edge the column docks to. Default right."},
                "focus": {"type": "boolean", "description": "true moves the person's view to the new tab. Default false."},
                "live": {"type": "boolean", "description": "With file: reload the tab when the file changes. Default true for .html, .svg, .pdf, .pptx and images."},
                "idempotency_key": {"type": "string", "minLength": 1, "maxLength": 128,
                                    "description": "Stable identity for the whole split/open call. Reuse on retry."}
            }
        },
        "annotations": {"readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": false},
    })
}

fn invalid(message: impl Into<String>) -> Value {
    tool_error(envelope(v2_tools::invalid(message), "not_run", None))
}

fn text<'a>(arguments: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    arguments.get(key).and_then(Value::as_str).filter(|value| !value.is_empty())
}

impl<B: Backend> Server<B> {
    /// Runs `open`: the target pane first (a split, a column or a named pane), then the
    /// app's open action into it.
    pub(super) fn call_open(&self, arguments: &Map<String, Value>) -> Value {
        self.open_as(arguments, None)
    }

    /// `open`, with the file shown as a deck of `deck` kind whatever its name (`slides`).
    pub(super) fn open_as(
        &self,
        arguments: &Map<String, Value>,
        deck: Option<pptx_view::Kind>,
    ) -> Value {
        let known = [
            "kind",
            "path",
            "url",
            "where",
            "pane",
            "workspace",
            "edge",
            "focus",
            "live",
            "idempotency_key",
        ];
        if let Some(name) = arguments.keys().find(|name| !known.contains(&name.as_str())) {
            return invalid(format!("open has no argument {name:?}"));
        }
        let kind = text(arguments, "kind").unwrap_or_default();
        let (action, value_key) = match kind {
            "file" => ("file open", "path"),
            "diff" => ("browser open-diff-viewer", "path"),
            "page" => ("tab new-browser", "url"),
            _ => return invalid("open needs kind: file, diff or page"),
        };
        let value = text(arguments, value_key);
        if kind != "diff" && value.is_none() {
            return invalid(format!("open needs {value_key} for a {kind}"));
        }
        // `where` is a word; an object names its pane or workspace (`where: {workspace: id}`,
        // which a model wrote and which opened on the right before). Anything else is refused,
        // never read as the default.
        let mut arguments = arguments.clone();
        let place = match arguments.get("where").cloned() {
            None => "right".to_owned(),
            Some(Value::String(place)) => place,
            Some(Value::Object(named)) => {
                let Some((key, value)) = ["pane", "workspace"]
                    .iter()
                    .find_map(|key| named.get(*key).map(|value| (*key, value.clone())))
                else {
                    return invalid("open where must be a word, or {pane} or {workspace}");
                };
                arguments.insert(key.into(), value);
                key.to_owned()
            }
            Some(_) => return invalid("open where must be a word, or {pane} or {workspace}"),
        };
        let arguments = &arguments;
        let place = place.as_str();
        let focus = arguments.get("focus").and_then(Value::as_bool).unwrap_or(false);
        let live = match arguments.get("live") {
            None => None,
            Some(Value::Bool(live)) => Some(*live),
            Some(_) => return invalid("open live must be true or false"),
        };
        let open_id = match arguments.get("idempotency_key") {
            Some(Value::String(key)) => {
                if let Err(error) = cmux_tui_core::resource::validate_idempotency_key(key) {
                    return invalid(error.message);
                }
                key.to_owned()
            }
            Some(_) => return invalid("open idempotency_key must be a nonempty string"),
            None => match super::super::wire::random_idempotency_key() {
                Ok(key) => key,
                Err(error) => return invalid(error.0),
            },
        };
        // The app reads a path in its own process: a relative one is made absolute here,
        // against the chat's folder (`file open` and the diff viewer refuse anything else).
        let value = match value {
            Some(value) if kind != "page" => Some(self.chat_path(value)),
            value => value.map(str::to_owned),
        };
        // A .pptx or a Markdown deck shows as a page: the deck viewer this server serves on
        // loopback.
        let deck_kind = match (kind, value.as_deref()) {
            ("file", Some(path)) => deck.or_else(|| {
                if pptx_view::is_deck(path) {
                    Some(pptx_view::Kind::Pptx)
                } else {
                    md_deck::is_deck(path).then_some(pptx_view::Kind::Markdown)
                }
            }),
            _ => None,
        };
        let deck = deck_kind.is_some();
        let live = live.unwrap_or_else(|| {
            value.as_deref().is_some_and(|value| deck || live_file::renders_in_browser(value))
        }) && kind == "file";
        // The file `live` watches: the one opened, or the deck behind the viewer page.
        let watched = if kind == "file" { value.clone() } else { None };
        let (kind, action, value_key) =
            if deck { ("page", "tab new-browser", "url") } else { (kind, action, value_key) };
        // The app first: with no app to show the viewer, no split is left behind.
        let Some(tool) = self.actions.iter().find(|tool| tool.cli_name == action) else {
            return invalid(
                "open needs the cmux app, and no cmux app answers in this session; say so to \
                 the person, or show the text in a terminal",
            );
        };
        let value = match (value, deck_kind) {
            (Some(path), Some(deck_kind)) => match self.deck_url(&path, deck_kind) {
                Ok(url) => Some(url),
                Err(message) => return invalid(message),
            },
            (value, _) => value,
        };
        let (pane, made) = match self.open_target(place, arguments, &open_id) {
            Ok(target) => target,
            Err(answer) => return self.failed_open(None, answer, &open_id),
        };
        let mut pane = pane;
        // A page opens as a tab beside a tab (`tab new-browser` takes a tab target, not a
        // pane): the pane's shown tab.
        let mut target = match (kind, &pane) {
            ("page", Some(pane)) => match self.shown_tab(pane) {
                Ok(tab) => Some(tab),
                Err(answer) => return self.failed_open(made, answer, &open_id),
            },
            (_, pane) => pane.clone(),
        };
        let mut run = Map::new();
        if let Some(value) = value {
            run.insert(value_key.into(), json!(value));
        }
        if let Some(target) = &target {
            run.insert("target".into(), json!(target));
        }
        if focus {
            run.insert("focus".into(), json!(true));
        }
        run.insert("idempotency_key".into(), json!(stage_key(&open_id, "app")));
        // The tab the open makes is the browser tab the pane did not have before.
        let mut before = match (live, &pane) {
            (true, Some(pane)) => self.browser_tabs(pane),
            _ => None,
        };
        let mut answer = self.call_action(tool, &run);
        let explicit_pane = text(arguments, "pane").filter(|value| *value != "current");
        let implicit_target = made.is_some() || explicit_pane.is_none();
        if implicit_target
            && answer.get("isError").and_then(Value::as_bool) == Some(true)
            && is_target_not_found(&answer, target.as_deref())
        {
            // The app's topology snapshot may not have caught up to a newly split pane or a
            // daemon restart yet. Force one synced `system.identify` round-trip, refresh the
            // target if it came from `current` (`made.is_none()`), and retry the unstarted action
            // once with the same idempotency key.
            let refreshed = self.backend.identity().ok().flatten();
            if made.is_none()
                && matches!(place, "here" | "pane")
                && let Some(fresh_pane) = refreshed
                    .as_ref()
                    .and_then(|id| id.pointer("/caller/pane"))
                    .and_then(Value::as_str)
                    .filter(|id| pane.as_deref() != Some(*id))
            {
                let fresh_target = if kind == "page" {
                    self.shown_tab(fresh_pane).ok()
                } else {
                    Some(fresh_pane.to_owned())
                };
                if let Some(fresh_target) = fresh_target {
                    pane = Some(fresh_pane.to_owned());
                    target = Some(fresh_target.clone());
                    run.insert("target".into(), json!(fresh_target));
                    if live {
                        before = self.browser_tabs(fresh_pane);
                    }
                }
            }
            answer = self.call_action(tool, &run);
            if answer.get("isError").and_then(Value::as_bool) == Some(true)
                && is_target_not_found(&answer, target.as_deref())
            {
                answer = annotate_stale_open_target(answer, target.as_deref(), made.is_some());
            }
        }
        if answer.get("isError").and_then(Value::as_bool) == Some(true) {
            return self.failed_open(made, answer, &open_id);
        }
        let watching = match (before, &pane, &watched) {
            (Some(before), Some(pane), Some(path)) => self.watch_new_tab(pane, &before, path),
            _ => None,
        };
        if let Some(mut receipt) = answer.get("structuredContent").cloned()
            && let Some(object) = receipt.as_object_mut()
        {
            object.insert("open_idempotency_key".into(), json!(open_id));
            if deck {
                object.insert("deck_viewer".into(), json!(run.get("url")));
            }
            if live {
                object.insert("live".into(), json!(watching.is_some()));
                if let Some(browser) = watching {
                    object.insert("live_browser".into(), json!(browser));
                }
            }
            return super::success(receipt, true);
        }
        answer
    }

    /// The loopback address of the viewer page for the deck at `path` (absolute), starting
    /// the deck server with the first deck.
    fn deck_url(&self, path: &str, kind: pptx_view::Kind) -> Result<String, String> {
        let path = std::path::Path::new(path);
        if !path.is_file() {
            return Err(format!("open: there is no file at {}", path.display()));
        }
        let mut decks = self.decks.borrow_mut();
        if decks.is_none() {
            *decks = Some(pptx_view::Decks::start()?);
        }
        decks.as_ref().ok_or_else(|| "open: no deck viewer".to_owned())?.url(path, kind)
    }

    /// A pane's browser tabs as `(tab, browser)`; `None` when the list fails.
    fn browser_tabs(&self, pane: &str) -> Option<Vec<(String, String)>> {
        let list = Map::from_iter([("pane".into(), json!(pane)), ("limit".into(), json!(500))]);
        let tabs = self.read(v2_tools::find("tab_list"), &list).ok()?;
        let items = tabs.get("items").and_then(Value::as_array).cloned().unwrap_or_default();
        Some(
            items
                .iter()
                .filter(|tab| tab.get("content_kind").and_then(Value::as_str) == Some("browser"))
                .filter_map(|tab| {
                    let id = tab.get("id")?.as_str()?;
                    let browser = tab.get("content_id")?.as_str()?;
                    Some((id.to_owned(), browser.to_owned()))
                })
                .collect(),
        )
    }

    /// Watches `path` for the browser tab the open added to `pane`: its browser id, or
    /// `None` when the open made no browser tab (a viewer that is not a page) or the
    /// watch cannot start.
    fn watch_new_tab(&self, pane: &str, before: &[(String, String)], path: &str) -> Option<String> {
        let sender = self.backend.resource_sender()?;
        let after = self.browser_tabs(pane)?;
        let (_, browser) = after.into_iter().find(|tab| !before.contains(tab))?;
        let mut live = self.live_files.borrow_mut();
        if live.is_none() {
            *live = Some(live_file::Watches::start(sender).ok()?);
        }
        live.as_mut()?.add(path, &browser).ok()?;
        Some(browser)
    }

    /// Only a confirmed refusal may undo an owned split. An app action can
    /// complete before its acknowledgement arrives; on in_progress the
    /// viewer may already be open, and closing its pane would discard it.
    fn failed_open(&self, made: Option<String>, answer: Value, open_id: &str) -> Value {
        if answer.pointer("/structuredContent/state").and_then(Value::as_str) == Some("in_progress")
        {
            let Some(mut receipt) = answer.get("structuredContent").cloned() else {
                return answer;
            };
            let Some(record) = receipt.as_object_mut() else { return answer };
            if let Some(pane) = made {
                record.insert("created_pane".into(), json!(pane));
            }
            record.insert("open_idempotency_key".into(), json!(open_id));
            record.insert(
                "recovery".into(),
                json!("The app may already have opened the viewer. Inspect created_pane and the app tabs; retry open with the same open_idempotency_key to reconcile the split and app action."),
            );
            return tool_error(receipt);
        }
        self.undo_split(made, answer)
    }

    /// After a failed open, closes the pane the call split for it, so a refused open leaves
    /// the layout as it was.
    fn undo_split(&self, made: Option<String>, answer: Value) -> Value {
        if let Some(pane) = made {
            let _ = self.read(
                v2_tools::find("pane_close"),
                &Map::from_iter([("pane".into(), json!(pane))]),
            );
        }
        answer
    }

    /// `path` as the app must read it: absolute, `~/` expanded, a relative path joined to
    /// the chat's folder (its terminal's working folder, else this server's).
    pub(super) fn chat_path(&self, path: &str) -> String {
        use std::path::{Component, Path, PathBuf};
        if let Some(rest) = path.strip_prefix("~/").or((path == "~").then_some(""))
            && let Some(home) = std::env::var_os("HOME")
        {
            return PathBuf::from(home).join(rest).to_string_lossy().into_owned();
        }
        if Path::new(path).is_absolute() {
            return path.to_owned();
        }
        let folder = self.chat_folder().or_else(|| std::env::current_dir().ok());
        let Some(folder) = folder else { return path.to_owned() };
        let joined: PathBuf = folder
            .join(path)
            .components()
            .filter(|part| !matches!(part, Component::CurDir))
            .collect();
        joined.to_string_lossy().into_owned()
    }

    /// The working folder of the chat's terminal (`terminal_process_get`), when the chat
    /// runs in one.
    fn chat_folder(&self) -> Option<std::path::PathBuf> {
        let terminal = self.backend.caller_terminal()?;
        let process = self
            .read(
                v2_tools::find("terminal_process_get"),
                &Map::from_iter([("terminal".into(), json!(terminal))]),
            )
            .ok()?;
        ["foreground_cwd", "cwd"]
            .iter()
            .find_map(|key| {
                process.get(*key).and_then(Value::as_str).filter(|cwd| cwd.starts_with('/'))
            })
            .map(std::path::PathBuf::from)
    }

    /// The tab a pane shows: its focused tab, else its first.
    fn shown_tab(&self, pane: &str) -> Result<String, Value> {
        let list = Map::from_iter([("pane".into(), json!(pane)), ("limit".into(), json!(500))]);
        let tabs = self.read(v2_tools::find("tab_list"), &list)?;
        let items = tabs.get("items").and_then(Value::as_array).cloned().unwrap_or_default();
        items
            .iter()
            .find(|tab| tab.get("focused").and_then(Value::as_bool) == Some(true))
            .or_else(|| items.first())
            .and_then(|tab| tab.get("id").and_then(Value::as_str))
            .map(str::to_owned)
            .ok_or_else(|| invalid("open: that pane has no tab to open the page beside"))
    }

    /// The pane the viewer goes into, and the pane this call made for it (closed again
    /// when the open fails). A side splits, `right` reuses or makes the column right of the
    /// chat, `sticky` reuses or docks a column.
    fn open_target(
        &self,
        place: &str,
        arguments: &Map<String, Value>,
        open_id: &str,
    ) -> Result<(Option<String>, Option<String>), Value> {
        let pane = text(arguments, "pane");
        let made = |pane: String| (Some(pane.clone()), Some(pane));
        let found = |pane: String| (Some(pane), None);
        match place {
            "here" => self.pane_id(&Map::from_iter([("pane".into(), json!("current"))])).map(found),
            "pane" => {
                let pane = pane.ok_or_else(|| invalid("open where: pane needs pane"))?;
                self.pane_id(&Map::from_iter([("pane".into(), json!(pane))])).map(found)
            }
            "workspace" => {
                let workspace = text(arguments, "workspace")
                    .ok_or_else(|| invalid("open where: workspace needs workspace"))?;
                let mut list = Map::new();
                list.insert("workspace".into(), json!(workspace));
                list.insert("limit".into(), json!(500));
                let panes = self.read(v2_tools::find("pane_list"), &list)?;
                let items =
                    panes.get("items").and_then(Value::as_array).cloned().unwrap_or_default();
                let pane = items
                    .iter()
                    .find(|pane| pane.get("focused").and_then(Value::as_bool) == Some(true))
                    .or_else(|| items.first())
                    .and_then(|pane| pane.get("id").and_then(Value::as_str))
                    .map(str::to_owned);
                pane.map(found).ok_or_else(|| {
                    invalid("that workspace has no pane to take the tab; pane_create {workspace} makes one")
                })
            }
            "left" | "below" | "above" => {
                let direction = match place {
                    "left" => "left",
                    "below" => "down",
                    _ => "up",
                };
                let mut split = Map::new();
                split.insert("pane".into(), json!(pane.unwrap_or("current")));
                split.insert("direction".into(), json!(direction));
                self.split_pane(&split, open_id).map(made)
            }
            "right" => {
                let mut neighbor = Map::new();
                neighbor.insert("pane".into(), json!(pane.unwrap_or("current")));
                neighbor.insert("direction".into(), json!("right"));
                let answer = self.read(v2_tools::find("pane_neighbor_get"), &neighbor)?;
                if let Some(id) =
                    answer.get("pane").and_then(|pane| pane.get("id")).and_then(Value::as_str)
                {
                    return Ok(found(id.to_owned()));
                }
                let mut split = Map::new();
                split.insert("pane".into(), json!(pane.unwrap_or("current")));
                split.insert("direction".into(), json!("right"));
                split.insert("fit".into(), json!(true));
                self.split_pane(&split, open_id).map(made)
            }
            "sticky" => self.sticky_pane(arguments, open_id),
            other => Err(invalid(format!(
                "open where must be right, left, below, above, here, sticky, pane or workspace, not {other:?}"
            ))),
        }
    }

    /// A pane in a column docked to `edge`: an existing docked column on that edge (not a
    /// column with a role, such as the agent chat's, and not the chat's own), else a new
    /// column right of the chat, docked.
    fn sticky_pane(
        &self,
        arguments: &Map<String, Value>,
        open_id: &str,
    ) -> Result<(Option<String>, Option<String>), Value> {
        let edge = text(arguments, "edge").unwrap_or("right");
        let screen = self.read(
            v2_tools::find("screen_get"),
            &Map::from_iter([("screen".into(), json!("current"))]),
        )?;
        let screen_id = screen.get("id").and_then(Value::as_str).unwrap_or_default().to_owned();
        let chat = self.pane_id(&Map::from_iter([("pane".into(), json!("current"))])).ok();
        if let Some(pane) = docked_column(screen.get("layout"), edge, chat.as_deref()) {
            return Ok((Some(pane), None));
        }
        let mut split = Map::new();
        split.insert("pane".into(), json!("current"));
        split.insert("direction".into(), json!("right"));
        split.insert("fit".into(), json!(true));
        let pane = self.split_pane(&split, open_id)?;
        let docked = (|| {
            let screen = self.read(
                v2_tools::find("screen_get"),
                &Map::from_iter([("screen".into(), json!(&screen_id))]),
            )?;
            let column = column_of(screen.get("layout"), &pane)
                .ok_or_else(|| invalid("open: the new column is not in the screen's layout"))?;
            let mut update = Map::new();
            update.insert("screen".into(), json!(screen_id));
            update.insert("column".into(), json!(column));
            update.insert("dock".into(), json!(true));
            update.insert("edge".into(), json!(edge));
            update.insert("idempotency_key".into(), json!(stage_key(open_id, "dock")));
            self.read(v2_tools::find("column_update"), &update)
        })();
        match docked {
            Ok(_) => Ok((Some(pane.clone()), Some(pane))),
            Err(answer) => Err(self.failed_open(Some(pane), answer, open_id)),
        }
    }

    /// A pane selector's own id.
    fn pane_id(&self, arguments: &Map<String, Value>) -> Result<String, Value> {
        let record = self.read(v2_tools::find("pane_get"), arguments)?;
        record
            .get("id")
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| invalid("open: that pane has no id"))
    }

    /// A new pane from `pane_split`: its id.
    fn split_pane(&self, arguments: &Map<String, Value>, open_id: &str) -> Result<String, Value> {
        let mut keyed = arguments.clone();
        keyed.insert("idempotency_key".into(), json!(stage_key(open_id, "split")));
        let created = self.read(v2_tools::find("pane_split"), &keyed)?;
        created
            .get("pane_id")
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| invalid("open: the split made no pane"))
    }
}

/// The first pane of a column docked to `edge` in a screen layout (`viewport.columns`),
/// skipping a column with a role (`dock.role`, such as `agent_chat`) and the one that
/// holds `chat`.
fn docked_column(layout: Option<&Value>, edge: &str, chat: Option<&str>) -> Option<String> {
    let columns = viewport_columns(layout?)?;
    columns.iter().find_map(|column| {
        let dock = column.get("dock")?;
        let at = dock.get("edge").and_then(Value::as_str).unwrap_or("right");
        let root = column.get("root")?;
        let free = dock.get("role").is_none_or(Value::is_null)
            && chat.is_none_or(|chat| !holds(root, chat));
        (at == edge && free).then(|| first_pane(root)).flatten()
    })
}

/// The `column_id` of the column that holds `pane`.
fn column_of(layout: Option<&Value>, pane: &str) -> Option<String> {
    let columns = viewport_columns(layout?)?;
    columns.iter().find_map(|column| {
        let root = column.get("root")?;
        holds(root, pane).then(|| column.get("column_id")?.as_str().map(str::to_owned)).flatten()
    })
}

fn viewport_columns(node: &Value) -> Option<Vec<Value>> {
    if node.get("kind").and_then(Value::as_str) == Some("viewport") {
        return node.get("columns").and_then(Value::as_array).cloned();
    }
    let root = node.get("root").unwrap_or(node);
    if root.get("kind").and_then(Value::as_str) == Some("viewport") {
        return root.get("columns").and_then(Value::as_array).cloned();
    }
    ["first", "second"].iter().find_map(|key| viewport_columns(root.get(*key)?))
}

fn first_pane(node: &Value) -> Option<String> {
    if let Some(pane) = node.get("pane_id").and_then(Value::as_str) {
        return Some(pane.to_owned());
    }
    ["first", "second", "root"].iter().find_map(|key| first_pane(node.get(*key)?))
}

fn holds(node: &Value, pane: &str) -> bool {
    node.get("pane_id").and_then(Value::as_str) == Some(pane)
        || ["first", "second", "root"]
            .iter()
            .any(|key| node.get(*key).is_some_and(|child| holds(child, pane)))
}

/// Whether `answer` is a `rejected` `not_found` error for a container/tab target (never a missing
/// file or unknown action).
fn is_target_not_found(answer: &Value, target: Option<&str>) -> bool {
    let Some(structured) = answer.get("structuredContent") else { return false };
    if structured.get("state").and_then(Value::as_str) != Some("rejected") {
        return false;
    }
    let Some(error) = structured.get("error") else { return false };
    if !matches!(
        error.get("code").and_then(Value::as_str),
        Some("not_found" | "selector.not_found")
    ) {
        return false;
    }
    let kind = error
        .pointer("/details/kind")
        .or_else(|| error.pointer("/details/scope"))
        .and_then(Value::as_str);
    let is_container = |k: &str| matches!(k, "pane" | "tab" | "screen" | "workspace");
    if let Some(k) = kind
        && !is_container(k)
    {
        return false;
    }
    let Some(target) = target else {
        return kind.is_some_and(is_container);
    };
    let detail_id = error
        .pointer("/details/id")
        .or_else(|| error.pointer("/details/selector"))
        .and_then(Value::as_str);
    let message = error.get("message").and_then(Value::as_str).unwrap_or_default();
    detail_id.map_or_else(|| message.contains(target), |id| id == target)
}

/// Replaces a raw `No pane matches pane_<opaque>` error from an implicit `open` target (either
/// newly split by `open` or resolved from `current`) with an actionable explanation.
fn annotate_stale_open_target(answer: Value, target: Option<&str>, newly_split: bool) -> Value {
    let Some(mut receipt) = answer.get("structuredContent").cloned() else { return answer };
    let Some(error) = receipt.get_mut("error").and_then(Value::as_object_mut) else {
        return answer;
    };
    let target_label = target.unwrap_or("current");
    let message = if newly_split {
        format!(
            r#"the cmux app did not recognize newly created target {target_label} (its mirror of the daemon may still be syncing after a restart); retry or pass an explicit `pane` from `pane_list({{ workspace: "current" }})`"#
        )
    } else {
        format!(
            r#"current target (resolved to stale {target_label}) no longer exists in the cmux app — the layout or daemon session may have restarted; pass an explicit `pane` from `pane_list({{ workspace: "current" }})`, or retry"#
        )
    };
    error.insert("message".into(), json!(message));
    error.insert("retryable".into(), json!(true));
    let mut details = error.get("details").and_then(Value::as_object).cloned().unwrap_or_default();
    details.insert("resolved_from".into(), json!(if newly_split { "split" } else { "current" }));
    details.insert("stale_id".into(), json!(target_label));
    error.insert("details".into(), Value::Object(details));
    tool_error(receipt)
}
