//! Typed builder for an extension's `cmux-app.json` (manifest v2).

use serde_json::{Map, Value};

use crate::{EVENTS, Issue, event, validate};

/// Placement of a composer's live reasoning choices in a searchable model picker.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReasoningMenu {
    Column,
    Separate,
}

/// Where a sidebar section starts; the person moves it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Region {
    Top,
    Middle,
    Bottom,
}

impl Region {
    fn as_str(self) -> &'static str {
        match self {
            Region::Top => "top",
            Region::Middle => "middle",
            Region::Bottom => "bottom",
        }
    }
}

#[inline]
fn single_str_object(key: &str, value: &str) -> Value {
    let mut map = Map::with_capacity(1);
    map.insert(key.to_owned(), Value::String(value.to_owned()));
    Value::Object(map)
}

#[inline]
fn string_array(items: &[&str]) -> Value {
    let mut out = Vec::with_capacity(items.len());
    for &item in items {
        out.push(Value::String(item.to_owned()));
    }
    Value::Array(out)
}

/// A builder for an extension's `cmux-app.json` (manifest v2).
///
/// ```
/// use cmux_extension_sdk::{Manifest, Region};
/// let manifest = Manifest::new("local/hello", "Hello", "0.1.0", "Says hello.")
///     .section("renderSection", "Hello", "sparkles", Region::Bottom)
///     .listen("workspace.changed")
///     .unwrap();
/// assert!(cmux_extension_sdk::is_valid(&manifest.validate()));
/// ```
#[derive(Debug, Clone)]
pub struct Manifest {
    value: Value,
}

impl Manifest {
    /// `id` is `local/<name>` while you develop, `<github-owner>/<name>` to publish;
    /// `description` is the one line the store and the consent card show.
    pub fn new(id: &str, name: &str, version: &str, description: &str) -> Self {
        let mut value = Map::with_capacity(8);
        value.insert("description".to_owned(), single_str_object("en", description));
        value.insert("engines".to_owned(), single_str_object("cmux", "^2.0"));
        value.insert("id".to_owned(), Value::String(id.to_owned()));
        value.insert("manifestVersion".to_owned(), Value::Number(2.into()));
        value.insert("name".to_owned(), single_str_object("en", name));
        value.insert("runtime".to_owned(), single_str_object("main", "dist/main.js"));
        value.insert("version".to_owned(), Value::String(version.to_owned()));
        Manifest { value: Value::Object(value) }
    }

    #[inline]
    fn root_mut(&mut self) -> Option<&mut Map<String, Value>> {
        self.value.as_object_mut()
    }

    /// Sets `name` in the object at `key`, making the object when it is missing.
    fn insert_in(&mut self, key: &str, name: &str, value: Value) {
        let Some(root) = self.root_mut() else { return };
        if let Some(Value::Object(map)) = root.get_mut(key) {
            map.insert(name.to_owned(), value);
            return;
        }
        let mut map = Map::with_capacity(1);
        map.insert(name.to_owned(), value);
        root.insert(key.to_owned(), Value::Object(map));
    }

    /// Sets a top-level field the builder has no method for (`publisher`,
    /// `repository`, `license`, `icon`, `settings`, `files`, ...).
    pub fn field(mut self, key: &str, value: Value) -> Self {
        if let Some(root) = self.root_mut() {
            root.insert(key.to_owned(), value);
        }
        self
    }

    fn implement(
        mut self,
        interface: &str,
        activation: &str,
        export: &str,
        title: &str,
        symbol: &str,
        options: Option<Value>,
    ) -> Self {
        let mut place = Map::with_capacity(if options.is_some() { 4 } else { 3 });
        place.insert("export".to_owned(), Value::String(export.to_owned()));
        if let Some(options) = options {
            place.insert("options".to_owned(), options);
        }
        place.insert("symbol".to_owned(), Value::String(symbol.to_owned()));
        place.insert("title".to_owned(), single_str_object("en", title));
        self.insert_in("implements", interface, Value::Object(place));
        self.activate(activation)
    }

    fn activate(mut self, trigger: &str) -> Self {
        let Some(root) = self.root_mut() else { return self };
        if let Some(list) = root.get_mut("activation") {
            if let Value::Array(items) = list
                && !items.iter().any(|t| t.as_str() == Some(trigger))
            {
                items.push(Value::String(trigger.to_owned()));
            }
            return self;
        }
        root.insert("activation".to_owned(), Value::Array(vec![Value::String(trigger.to_owned())]));
        self
    }

    /// A sidebar section (`cmux.section/1`) drawn by the script's `export`.
    pub fn section(self, export: &str, title: &str, symbol: &str, region: Region) -> Self {
        let options = single_str_object("defaultRegion", region.as_str());
        self.implement(
            "cmux.section/1",
            "onInterface:cmux.section/1",
            export,
            title,
            symbol,
            Some(options),
        )
    }

    /// The whole workspace list (`cmux.sidebar/1`) drawn by the script's `export`, in place of
    /// the built-in list once the person names this extension in `sidebar.workspaceListApp`.
    pub fn sidebar(self, export: &str, title: &str, symbol: &str) -> Self {
        self.implement("cmux.sidebar/1", "onInterface:cmux.sidebar/1", export, title, symbol, None)
    }

    /// A pane (`cmux.pane/1`) drawn by the script's `export`.
    pub fn pane(self, export: &str, title: &str, symbol: &str) -> Self {
        self.implement("cmux.pane/1", "onInterface:cmux.pane/1", export, title, symbol, None)
    }

    /// A New Tab view (`cmux.newtab/1`, over cmux's composer) drawn by the script's `export`. It shows only once
    /// the person names the extension in `tabs.newTabApp`; otherwise cmux draws its own page.
    pub fn new_tab(self, export: &str, title: &str, symbol: &str) -> Self {
        self.implement("cmux.newtab/1", "onInterface:cmux.newtab/1", export, title, symbol, None)
    }

    /// A widget (`cmux.widget/1`) drawn by the script's `export`: a glanceable tile the person
    /// places on the New Tab page or in the sidebar from Edit Widgets > Add Widget. `sizes` are
    /// the sizes it draws (small 1x1, medium 2x1, large 2x2 tiles; the first is the default),
    /// `every_seconds` how often cmux ticks its `now()` clock (at least 60, only while shown;
    /// `None` for a widget that never ticks) and
    /// `places` where it may go (empty means both).
    pub fn widget(
        self,
        export: &str,
        title: &str,
        symbol: &str,
        sizes: &[&str],
        every_seconds: Option<u32>,
        places: &[&str],
    ) -> Self {
        let mut options = Map::with_capacity(3);
        if !places.is_empty() {
            options.insert("places".to_owned(), string_array(places));
        }
        if let Some(every) = every_seconds {
            let mut refresh = Map::with_capacity(1);
            refresh.insert("everySeconds".to_owned(), Value::Number(every.into()));
            options.insert("refresh".to_owned(), Value::Object(refresh));
        }
        if !sizes.is_empty() {
            options.insert("sizes".to_owned(), string_array(sizes));
        }
        self.implement(
            "cmux.widget/1",
            "onInterface:cmux.widget/1",
            export,
            title,
            symbol,
            Some(Value::Object(options)),
        )
    }

    /// Appends `entry` to the list `list` in the options of the data-only place `interface`
    /// (no script runs for it, so it adds no activation).
    fn append_data_options(
        &mut self,
        interface: &str,
        list: &str,
        entry: Value,
    ) -> Option<&mut Map<String, Value>> {
        let root = self.root_mut()?;
        if !root.contains_key("implements") {
            root.insert("implements".to_owned(), Value::Object(Map::with_capacity(1)));
        }
        let Value::Object(places) = root.get_mut("implements")? else { return None };
        if !places.contains_key(interface) {
            let mut options = Map::with_capacity(2);
            options.insert(list.to_owned(), Value::Array(vec![entry]));
            let mut place = Map::with_capacity(1);
            place.insert("options".to_owned(), Value::Object(options));
            places.insert(interface.to_owned(), Value::Object(place));
            return places
                .get_mut(interface)
                .and_then(|p| p.get_mut("options"))
                .and_then(Value::as_object_mut);
        }
        let Value::Object(options) = places.get_mut(interface)?.get_mut("options")? else {
            return None;
        };
        if let Some(existing) = options.get_mut(list) {
            if let Value::Array(items) = existing {
                items.push(entry);
            }
        } else {
            options.insert(list.to_owned(), Value::Array(vec![entry]));
        }
        Some(options)
    }

    fn append_data(mut self, interface: &str, list: &str, entry: Value) -> Self {
        let _ = self.append_data_options(interface, list, entry);
        self
    }

    /// Use the searchable model menu, with the live reasoning choices in the menu's column
    /// or in a separate chip. This data-only interface needs no activation or scope.
    pub fn model_picker(mut self, reasoning: ReasoningMenu) -> Self {
        let reasoning = match reasoning {
            ReasoningMenu::Column => "column",
            ReasoningMenu::Separate => "separate",
        };
        let mut options = Map::with_capacity(2);
        options.insert("modelMenu".to_owned(), Value::String("search".to_owned()));
        options.insert("reasoningMenu".to_owned(), Value::String(reasoning.to_owned()));
        let mut place = Map::with_capacity(1);
        place.insert("options".to_owned(), Value::Object(options));
        self.insert_in("implements", "cmux.composer.model.picker/1", Value::Object(place));
        self
    }

    /// A slash command in the agent chat composer (`cmux.composer.command/1`): the `/` menu lists
    /// it as `/name`, and picking it writes `insert` over the typed `/word`. Data only: cmux reads
    /// it from the manifest, and a save updates the menu without a restart.
    pub fn slash_command(self, name: &str, description: &str, insert: &str) -> Self {
        let mut entry = Map::with_capacity(3);
        entry.insert("description".to_owned(), Value::String(description.to_owned()));
        entry.insert("insert".to_owned(), Value::String(insert.to_owned()));
        entry.insert("name".to_owned(), Value::String(name.to_owned()));
        self.append_data("cmux.composer.command/1", "commands", Value::Object(entry))
    }

    /// Shows an available composer action beside the + menu. Omitting the label uses the
    /// action's localized title. The current composer's handler handles the click.
    pub fn composer_toolbar_button(self, action: &str, label: Option<&str>) -> Self {
        let mut entry = Map::with_capacity(if label.is_some() { 2 } else { 1 });
        entry.insert("action".to_owned(), Value::String(action.to_owned()));
        if let Some(label) = label {
            entry.insert("label".to_owned(), Value::String(label.to_owned()));
        }
        self.append_data("cmux.composer.toolbar/1", "buttons", Value::Object(entry))
    }

    /// A context chip in the agent chat composer (`cmux.composer.chip/1`): a short `label` the
    /// person clicks to add `insert` to the draft; `detail` is its tooltip. Data only: the daemon
    /// lists it (`apps.composer.list`), and a save updates the chips without a restart.
    pub fn composer_chip(self, id: &str, label: &str, insert: &str, detail: Option<&str>) -> Self {
        let mut entry = Map::with_capacity(if detail.is_some() { 4 } else { 3 });
        if let Some(detail) = detail {
            entry.insert("detail".to_owned(), Value::String(detail.to_owned()));
        }
        entry.insert("id".to_owned(), Value::String(id.to_owned()));
        entry.insert("insert".to_owned(), Value::String(insert.to_owned()));
        entry.insert("label".to_owned(), Value::String(label.to_owned()));
        self.append_data("cmux.composer.chip/1", "chips", Value::Object(entry))
    }

    /// An item the person names with `@prefix` in the composer (`cmux.composer.mention/1`); the
    /// daemon answers the completions. `insert` is what the mention writes (the label when None).
    pub fn mention(mut self, prefix: &str, id: &str, label: &str, insert: Option<&str>) -> Self {
        let mut item = Map::with_capacity(if insert.is_some() { 3 } else { 2 });
        item.insert("id".to_owned(), Value::String(id.to_owned()));
        if let Some(insert) = insert {
            item.insert("insert".to_owned(), Value::String(insert.to_owned()));
        }
        item.insert("label".to_owned(), Value::String(label.to_owned()));
        if let Some(options) =
            self.append_data_options("cmux.composer.mention/1", "items", Value::Object(item))
            && options.get("prefix").and_then(Value::as_str) != Some(prefix)
        {
            options.insert("prefix".to_owned(), Value::String(prefix.to_owned()));
        }
        self
    }

    /// A chat widget (`cmux.chat.widget/1`) drawn by the script's `export`: a card in the agent
    /// chat under each tool call whose name matches one of `tools` (`*` matches any run of
    /// characters), and for widget parts that name this extension. With no `tools` it draws only
    /// the widget parts.
    pub fn chat_widget(self, export: &str, title: &str, symbol: &str, tools: &[&str]) -> Self {
        let options = (!tools.is_empty()).then(|| {
            let mut map = Map::with_capacity(1);
            map.insert("tools".to_owned(), string_array(tools));
            Value::Object(map)
        });
        self.implement(
            "cmux.chat.widget/1",
            "onInterface:cmux.chat.widget/1",
            export,
            title,
            symbol,
            options,
        )
    }

    /// Asks for `scope`; `why` is what the consent card shows the person.
    pub fn scope(mut self, scope: &str, why: &str) -> Self {
        self.insert_in("scopes", scope, Value::String(why.to_owned()));
        self
    }

    /// Says the extension listens to `stream` and asks for the scope it needs (unless the
    /// manifest already asks for it). An unknown stream is an error naming the known ones.
    pub fn listen(mut self, stream: &str) -> Result<Self, String> {
        let Some(event) = event(stream) else {
            let mut msg = format!("cmux sends no event stream {stream:?}; known: ");
            for (i, ev) in EVENTS.iter().enumerate() {
                if i > 0 {
                    msg.push_str(", ");
                }
                msg.push_str(ev.name);
            }
            return Err(msg);
        };
        if let Some(root) = self.root_mut() {
            if let Some(Value::Object(scopes)) = root.get_mut("scopes") {
                if !scopes.contains_key(event.scope) {
                    scopes.insert(event.scope.to_owned(), Value::String(event.docs.to_owned()));
                }
                return Ok(self);
            }
            let mut scopes = Map::with_capacity(1);
            scopes.insert(event.scope.to_owned(), Value::String(event.docs.to_owned()));
            root.insert("scopes".to_owned(), Value::Object(scopes));
        }
        Ok(self)
    }

    /// The manifest as JSON, ready to write as `cmux-app.json`.
    pub fn to_json(&self) -> Value {
        self.value.clone()
    }

    /// What cmux's validator says about this manifest (empty when it would load it).
    pub fn validate(&self) -> Vec<Issue> {
        validate(&self.value)
    }
}
