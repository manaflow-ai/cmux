//! The catalog as JSON in one language: what the macOS app decodes at launch. Field names are
//! the Swift descriptor's (`ActionDescriptor`, `ActionArgument`, `ContextMenuPlacement`), so
//! the app maps them one to one.

use crate::model::*;
use crate::{bindings, palette, request, strings, tables};
use serde_json::{Map, Value, json};

fn text(value: &Text, locale: usize) -> Value {
    Value::String(strings::resolve(value, locale))
}

fn opt<T>(value: Option<T>, f: impl FnOnce(T) -> Value) -> Value {
    value.map_or(Value::Null, f)
}

/// A shortcut in the export's wire form: the key, and its modifiers in the order ctrl, opt,
/// shift, cmd.
pub fn shortcut(value: &Shortcut) -> Value {
    let mut modifiers = Vec::new();
    for (bit, name) in [(CTRL, "ctrl"), (OPT, "opt"), (SHIFT, "shift"), (CMD, "cmd")] {
        if value.modifiers & bit != 0 {
            modifiers.push(name);
        }
    }
    json!({ "key": value.key, "modifiers": modifiers })
}

fn decision(value: Decision) -> Value {
    match value {
        Decision::Offered => json!("offered"),
        Decision::Exempt(reason) => json!({ "exempt": reason }),
    }
}

fn cases(values: &[EnumCase], locale: usize) -> Value {
    values
        .iter()
        .map(|case| json!({ "value": case.value, "title": text(&case.title, locale) }))
        .collect()
}

fn argument(value: &Argument, locale: usize) -> Value {
    let kind = match value.kind {
        ArgKind::String => json!("string"),
        ArgKind::Bool => json!("bool"),
        ArgKind::Int(range) => {
            json!({ "int": opt(range, |(min, max)| json!({ "min": min, "max": max })) })
        }
        ArgKind::Enumeration(values) => json!({ "enumeration": cases(values, locale) }),
        ArgKind::Target(kind) => json!({ "target": kind }),
    };
    let suggestions = opt(value.suggestions.as_ref(), |s| {
        json!({
            "source": s.source,
            "pinned": cases(s.pinned, locale),
            "otherTitle": opt(s.other_title.as_ref(), |t| text(t, locale)),
            "allowsMultiple": s.allows_multiple,
        })
    });
    json!({
        "name": value.name,
        "title": text(&value.title, locale),
        "kind": kind,
        "isRequired": value.required,
        "suggestions": suggestions,
        "isTargetName": value.is_target_name,
        "isTargetDescription": value.is_target_description,
        "isSuppliedByTarget": value.is_supplied_by_target,
        "isAskedInPalette": value.asked_in_palette,
    })
}

/// An `op:` suggestion source's list request.
fn list_source(value: &ListSource) -> Value {
    json!({
        "lane": value.lane.wire(),
        "operation": value.operation,
        "items": value.items,
        "value": value.value,
        "title": value.title,
    })
}

/// A catalog request: its lane, operation and params, each with one of `argument`, `target` or
/// `constant`. Kept whole by [`compact`] (a `false` constant is a value, not a default).
fn catalog_request(value: &Request) -> Value {
    let params: Vec<Value> = value
        .params
        .iter()
        .map(|param| match &param.source {
            ParamSource::Argument(name) => json!({ "name": param.name, "argument": name }),
            ParamSource::Target(kind) => json!({ "name": param.name, "target": kind }),
            ParamSource::Constant(constant) => {
                json!({ "name": param.name, "constant": request::constant(constant) })
            }
        })
        .collect();
    json!({ "lane": value.lane.wire(), "operation": value.operation, "params": params })
}

fn placement(value: &Placement, locale: usize) -> Value {
    json!({
        "context": value.context,
        "group": value.group,
        "rank": value.rank,
        "style": value.style,
        "parent": value.parent,
        "folder": value.folder,
        "label": opt(value.label.as_ref(), |t| text(t, locale)),
    })
}

/// One binding: its keys, command, arguments and `when` text.
pub fn binding(value: &Binding) -> Value {
    let mut arguments = Map::new();
    for (name, argument) in value.arguments {
        let argument = match argument {
            BindingValue::String(s) => json!({ "string": s }),
            BindingValue::Int(i) => json!({ "int": i }),
            BindingValue::Bool(b) => json!({ "bool": b }),
        };
        arguments.insert((*name).to_owned(), argument);
    }
    json!({
        "keys": value.keys.iter().map(shortcut).collect::<Vec<_>>(),
        "command": value.command,
        "argument": value.argument,
        "arguments": arguments,
        "when_text": value.when,
        "source": value.source,
    })
}

const SURFACES: [(u8, &str); 4] =
    [(PALETTE, "palette"), (KEYBOARD, "keyboard"), (MENU, "menu"), (CONTEXT_MENU, "contextMenu")];

/// One action in the language at `locale` (an index into [`crate::LOCALES`]).
pub fn action(value: &Action, locale: usize) -> Value {
    let plan = &value.surface_plan;
    let aliases: Vec<Value> = value
        .default_aliases()
        .into_iter()
        .map(|b| json!({ "keys": b.keys.iter().map(shortcut).collect::<Vec<_>>(), "when": b.when }))
        .collect();
    json!({
        "id": value.id,
        "group": value.group,
        "title": text(&value.title, locale),
        "hint": opt(value.hint.as_ref(), |t| text(t, locale)),
        "description": value.description,
        "keywords": value.keywords,
        "defaultShortcut": opt(value.default_shortcut.as_ref(), shortcut),
        "shortcutLabel": value.shortcut_label,
        "shortcutFamily": value.shortcut_family,
        "defaultChord": opt(value.default_chord.as_ref(), |c| json!({ "first": shortcut(&c.first), "second": shortcut(&c.second) })),
        "category": value.category,
        "symbol": value.symbol,
        "surfaces": SURFACES.iter().filter(|(bit, _)| value.surfaces & bit != 0).map(|(_, name)| *name).collect::<Vec<_>>(),
        "surfacePlan": {
            "palette": decision(plan.palette),
            "cli": opt(plan.cli, decision),
            "contextMenus": plan.context_menus.iter().map(|p| placement(p, locale)).collect::<Vec<_>>(),
            "contextMenuExemption": plan.context_menu_exemption,
            "mcpExemption": plan.mcp_exemption,
        },
        "requires": value.requires,
        "arguments": value.arguments.iter().map(|a| argument(a, locale)).collect::<Vec<_>>(),
        "targets": value.targets,
        "paletteTarget": value.palette_target,
        "paletteTargetSource": value.palette_target_source,
        "cliName": value.cli_name,
        "mainMenu": value.main_menu,
        "isDebugOnly": value.is_debug_only,
        "isDestructive": value.is_destructive,
        "startsTerminal": value.starts_terminal,
        "waitsForResult": value.waits_for_result,
        "focuses": value.focuses,
        "isPersonOnly": value.is_person_only,
        "isGlobalHotKey": value.is_global_hot_key,
        "waitsForPerson": value.waits_for_person,
        "waitsForKeyedCreate": value.waits_for_keyed_create,
        "opensWorkspaceContent": value.opens_workspace_content,
        "computed": {
            "cli": value.cli(),
            "is_palette_visible": value.is_palette_visible(),
            "palette_suggestion_rank": value.palette_suggestion_rank(),
            "palette_tier": value.palette_tier().name(),
            "palette_family": value.palette_family().map(|f| f.id),
            "canonical_action_id": value.canonical_action_id(),
            "default_aliases": aliases,
        },
    })
}

fn binding_list(values: &[Binding]) -> Value {
    values.iter().map(binding).collect()
}

/// Serialized JSON array for each 4-bit modifier mask (`CTRL=1, OPT=2, SHIFT=4, CMD=8`),
/// matching `shortcut(s)["modifiers"].to_string()` for sorting without allocating.
const MODIFIERS_SORT_KEY: [&str; 16] = [
    "[]",
    r#"["ctrl"]"#,
    r#"["opt"]"#,
    r#"["ctrl","opt"]"#,
    r#"["shift"]"#,
    r#"["ctrl","shift"]"#,
    r#"["opt","shift"]"#,
    r#"["ctrl","opt","shift"]"#,
    r#"["cmd"]"#,
    r#"["ctrl","cmd"]"#,
    r#"["opt","cmd"]"#,
    r#"["ctrl","opt","cmd"]"#,
    r#"["shift","cmd"]"#,
    r#"["ctrl","shift","cmd"]"#,
    r#"["opt","shift","cmd"]"#,
    r#"["ctrl","opt","shift","cmd"]"#,
];

/// The keys that type into a text field, by key and then modifiers (a set: the order is the
/// dump's, so both sides compare).
fn text_input_keys() -> Vec<Value> {
    let mut ordered: Vec<&Shortcut> = bindings::TEXT_INPUT_KEYS.iter().collect();
    ordered.sort_by_key(|s| {
        (s.key, MODIFIERS_SORT_KEY.get(usize::from(s.modifiers & 0x0f)).copied().unwrap_or("[]"))
    });
    ordered.into_iter().map(shortcut).collect()
}

/// The whole catalog in the language at `locale`, as a JSON value: every field of every
/// action, with the derived palette facts (`computed`), as the parity test reads it.
pub fn catalog_value(locale: usize) -> Value {
    catalog_with(locale, |a| action(a, locale))
}

fn compact_shortcut(value: &Shortcut) -> Value {
    let mut map = Map::new();
    map.insert("key".to_owned(), Value::String(value.key.to_owned()));
    if value.modifiers & (CTRL | OPT | SHIFT | CMD) != 0 {
        let mut modifiers = Vec::with_capacity(4);
        for (bit, name) in [(CTRL, "ctrl"), (OPT, "opt"), (SHIFT, "shift"), (CMD, "cmd")] {
            if value.modifiers & bit != 0 {
                modifiers.push(Value::String(name.to_owned()));
            }
        }
        map.insert("modifiers".to_owned(), Value::Array(modifiers));
    }
    Value::Object(map)
}

fn compact_placement(value: &Placement, locale: usize) -> Value {
    let mut map = Map::new();
    map.insert("context".to_owned(), Value::String(value.context.to_owned()));
    map.insert("group".to_owned(), Value::String(value.group.to_owned()));
    map.insert("rank".to_owned(), Value::from(value.rank));
    map.insert("style".to_owned(), Value::String(value.style.to_owned()));
    if let Some(parent) = value.parent {
        map.insert("parent".to_owned(), Value::String(parent.to_owned()));
    }
    if let Some(folder) = value.folder {
        map.insert("folder".to_owned(), Value::String(folder.to_owned()));
    }
    if let Some(label) = &value.label {
        map.insert("label".to_owned(), text(label, locale));
    }
    Value::Object(map)
}

fn compact_argument(value: &Argument, locale: usize) -> Value {
    let kind = match value.kind {
        ArgKind::String => Value::String("string".to_owned()),
        ArgKind::Bool => Value::String("bool".to_owned()),
        ArgKind::Int(range) => {
            json!({ "int": opt(range, |(min, max)| json!({ "min": min, "max": max })) })
        }
        ArgKind::Enumeration(values) => json!({ "enumeration": cases(values, locale) }),
        ArgKind::Target(kind) => json!({ "target": kind }),
    };
    let mut map = Map::new();
    map.insert("name".to_owned(), Value::String(value.name.to_owned()));
    map.insert("title".to_owned(), text(&value.title, locale));
    map.insert("kind".to_owned(), kind);
    if value.required {
        map.insert("isRequired".to_owned(), Value::Bool(true));
    }
    if let Some(s) = &value.suggestions {
        let mut smap = Map::new();
        smap.insert("source".to_owned(), Value::String(s.source.to_owned()));
        if !s.pinned.is_empty() {
            smap.insert("pinned".to_owned(), cases(s.pinned, locale));
        }
        if let Some(other_title) = &s.other_title {
            smap.insert("otherTitle".to_owned(), text(other_title, locale));
        }
        if s.allows_multiple {
            smap.insert("allowsMultiple".to_owned(), Value::Bool(true));
        }
        if let Some(list) = request::list_source(s.source) {
            smap.insert("list".to_owned(), list_source(list));
        }
        map.insert("suggestions".to_owned(), Value::Object(smap));
    }
    if value.is_target_name {
        map.insert("isTargetName".to_owned(), Value::Bool(true));
    }
    if value.is_target_description {
        map.insert("isTargetDescription".to_owned(), Value::Bool(true));
    }
    if value.is_supplied_by_target {
        map.insert("isSuppliedByTarget".to_owned(), Value::Bool(true));
    }
    if value.asked_in_palette {
        map.insert("isAskedInPalette".to_owned(), Value::Bool(true));
    }
    Value::Object(map)
}

fn str_array(items: &[&str]) -> Value {
    Value::Array(items.iter().map(|s| Value::String((*s).to_owned())).collect())
}

/// One action as the app decodes it: no `computed`, no default members; with its catalog
/// `request` and each `op:` suggestion source's `list`, built directly without allocating and
/// stripping default fields or `computed`. The app keeps both beside its descriptors, so they are
/// not in the full form the Swift dump compares (`catalog_value`).
pub fn app_action(value: &Action, locale: usize) -> Value {
    let mut map = Map::new();
    map.insert("id".to_owned(), Value::String(value.id.to_owned()));
    map.insert("group".to_owned(), Value::String(value.group.to_owned()));
    map.insert("title".to_owned(), text(&value.title, locale));
    if let Some(hint) = &value.hint {
        map.insert("hint".to_owned(), text(hint, locale));
    }
    if let Some(description) = value.description {
        map.insert("description".to_owned(), Value::String(description.to_owned()));
    }
    if !value.keywords.is_empty() {
        map.insert("keywords".to_owned(), str_array(value.keywords));
    }
    if let Some(sc) = &value.default_shortcut {
        map.insert("defaultShortcut".to_owned(), compact_shortcut(sc));
    }
    if let Some(label) = value.shortcut_label {
        map.insert("shortcutLabel".to_owned(), Value::String(label.to_owned()));
    }
    if let Some(family) = value.shortcut_family {
        map.insert("shortcutFamily".to_owned(), Value::String(family.to_owned()));
    }
    if let Some(chord) = &value.default_chord {
        let mut cmap = Map::new();
        cmap.insert("first".to_owned(), compact_shortcut(&chord.first));
        cmap.insert("second".to_owned(), compact_shortcut(&chord.second));
        map.insert("defaultChord".to_owned(), Value::Object(cmap));
    }
    map.insert("category".to_owned(), Value::String(value.category.to_owned()));
    map.insert("symbol".to_owned(), Value::String(value.symbol.to_owned()));
    if value.surfaces & (PALETTE | KEYBOARD | MENU | CONTEXT_MENU) != 0 {
        let mut surfaces = Vec::with_capacity(4);
        for (bit, name) in SURFACES {
            if value.surfaces & bit != 0 {
                surfaces.push(Value::String(name.to_owned()));
            }
        }
        map.insert("surfaces".to_owned(), Value::Array(surfaces));
    }
    let plan = &value.surface_plan;
    let mut plan_map = Map::new();
    plan_map.insert("palette".to_owned(), decision(plan.palette));
    if let Some(cli) = plan.cli {
        plan_map.insert("cli".to_owned(), decision(cli));
    }
    if !plan.context_menus.is_empty() {
        plan_map.insert(
            "contextMenus".to_owned(),
            Value::Array(plan.context_menus.iter().map(|p| compact_placement(p, locale)).collect()),
        );
    }
    if let Some(exemption) = plan.context_menu_exemption {
        plan_map.insert("contextMenuExemption".to_owned(), Value::String(exemption.to_owned()));
    }
    if let Some(exemption) = plan.mcp_exemption {
        plan_map.insert("mcpExemption".to_owned(), Value::String(exemption.to_owned()));
    }
    map.insert("surfacePlan".to_owned(), Value::Object(plan_map));
    if !value.requires.is_empty() {
        map.insert("requires".to_owned(), str_array(value.requires));
    }
    if !value.arguments.is_empty() {
        map.insert(
            "arguments".to_owned(),
            Value::Array(value.arguments.iter().map(|a| compact_argument(a, locale)).collect()),
        );
    }
    if !value.targets.is_empty() {
        map.insert("targets".to_owned(), str_array(value.targets));
    }
    if let Some(pt) = value.palette_target {
        map.insert("paletteTarget".to_owned(), Value::String(pt.to_owned()));
    }
    if let Some(pts) = value.palette_target_source {
        map.insert("paletteTargetSource".to_owned(), Value::String(pts.to_owned()));
    }
    map.insert("cliName".to_owned(), Value::String(value.cli_name.to_owned()));
    if let Some(mm) = value.main_menu {
        map.insert("mainMenu".to_owned(), Value::String(mm.to_owned()));
    }
    for (flag, key) in [
        (value.is_debug_only, "isDebugOnly"),
        (value.is_destructive, "isDestructive"),
        (value.starts_terminal, "startsTerminal"),
        (value.waits_for_result, "waitsForResult"),
        (value.focuses, "focuses"),
        (value.is_person_only, "isPersonOnly"),
        (value.is_global_hot_key, "isGlobalHotKey"),
        (value.waits_for_person, "waitsForPerson"),
        (value.waits_for_keyed_create, "waitsForKeyedCreate"),
        (value.opens_workspace_content, "opensWorkspaceContent"),
    ] {
        if flag {
            map.insert(key.to_owned(), Value::Bool(true));
        }
    }
    if let Some(request) = &value.request {
        map.insert("request".to_owned(), catalog_request(request));
    }
    Value::Object(map)
}

fn catalog_with(locale: usize, row: impl Fn(&Action) -> Value) -> Value {
    let legacy: Map<String, Value> =
        tables::LEGACY_ALIASES.iter().map(|(old, new)| ((*old).to_owned(), json!(new))).collect();
    let categories: Vec<Value> = tables::CATEGORIES
        .iter()
        .map(|c| {
            json!({
                "id": c.id,
                "title": text(&c.title, locale),
                "title_key": c.title.key,
                "title_table": c.title.table,
                "palette_section_id": format!("category.{}", c.id),
                "palette_section_order": c.palette_section_order(),
                "sort_order": c.sort_order,
            })
        })
        .collect();
    let folders: Vec<Value> = tables::MENU_FOLDERS
        .iter()
        .map(|f| json!({ "id": f.id, "title": text(&f.title, locale), "symbol": f.symbol, "group": f.group }))
        .collect();
    let families: Vec<Value> = palette::FAMILIES
        .iter()
        .map(|f| {
            json!({ "id": f.id, "title": text(&f.title, locale), "symbol": f.symbol, "parent": f.parent, "members": f.members })
        })
        .collect();
    let aliases: Map<String, Value> =
        palette::ALIASES.iter().map(|(id, words)| ((*id).to_owned(), json!(words))).collect();
    let duplicates: Map<String, Value> = palette::DUPLICATES
        .iter()
        .map(|(dup, canonical)| ((*dup).to_owned(), json!(canonical)))
        .collect();
    // The Customize… element map (crate::customize_elements): what the right-click row and the
    // Inspector name for each big part of the window.
    let customize_elements: Vec<Value> = crate::customize_elements::ELEMENTS
        .iter()
        .map(|e| {
            json!({
                "id": e.id,
                "title": text(&e.title, locale),
                "surface": e.surface,
                "menus": e.menus,
                "settings": e.settings,
                "tokens": e.tokens,
            })
        })
        .collect();
    json!({
        "version": 1,
        "locale": strings::LOCALES.get(locale).copied().unwrap_or("en"),
        "customize_elements": customize_elements,
        "actions": crate::actions().map(row).collect::<Vec<_>>(),
        "legacy_aliases": legacy,
        "categories": categories,
        "menu_folders": folders,
        // The right-click menus built from the placements (crate::context_menus), and the choices
        // rows that end with one more action (Move to Group > New Group).
        "context_menu_trees": crate::context_menus::trees_json(),
        // Each action's default key routing tier other than navigation (crate::key_tiers).
        "key_tiers": crate::actions()
            .filter_map(|a| {
                let tier = crate::key_tiers::default_tier(a);
                (tier != "navigation").then(|| (a.id.to_owned(), Value::String(tier.to_owned())))
            })
            .collect::<Map<String, Value>>(),
        // The menus built by hand in their views (crate::hand_built_menus), in the export's order:
        // the export lists them as `context_menus_not_exported`.
        "hand_built_menus": crate::hand_built_menus::MENUS
            .iter()
            .map(|m| json!({ "name": m.name, "source": m.source }))
            .collect::<Vec<_>>(),
        "context_menu_choice_trailers": crate::context_menus::CHOICE_TRAILERS
            .iter()
            .map(|(id, trailer)| ((*id).to_owned(), json!(trailer)))
            .collect::<Map<String, Value>>(),
        "key_binding_defaults": {
            "tab_cycle_aliases": binding_list(bindings::TAB_CYCLE_ALIASES),
            "workspaces_as_tabs": binding_list(bindings::WORKSPACES_AS_TABS),
            "home_chat_switching": binding_list(bindings::HOME_CHAT_SWITCHING),
            "scoped_defaults": binding_list(bindings::SCOPED_DEFAULTS),
            "pane_resize_aliases": binding_list(bindings::PANE_RESIZE_ALIASES),
            "pane_focus_aliases": binding_list(bindings::PANE_FOCUS_ALIASES),
            "focus_history_aliases": binding_list(bindings::FOCUS_HISTORY_ALIASES),
            "zoom_aliases": binding_list(bindings::ZOOM_ALIASES),
            "space_aliases": binding_list(bindings::SPACE_ALIASES),
            "palette_keys": binding_list(bindings::PALETTE_KEYS),
            "list_navigation": binding_list(bindings::LIST_NAVIGATION),
            "home_chat_scoped": bindings::HOME_CHAT_SCOPED,
            "home_scoped": bindings::HOME_SCOPED,
            "yields_to_code_editor": bindings::YIELDS_TO_CODE_EDITOR,
            "yields_to_terminal": bindings::YIELDS_TO_TERMINAL,
            "yields_to_web_content": bindings::YIELDS_TO_WEB_CONTENT,
            "text_input_keys": text_input_keys(),
        },
        "debug_build_only": {
            "actions": tables::DEBUG_BUILD_ONLY_ACTIONS,
            "cases": tables::DEBUG_BUILD_ONLY_CASES
                .iter()
                .map(|(action, argument, value)| json!({ "action": action, "argument": argument, "value": value }))
                .collect::<Vec<_>>(),
        },
        "palette": {
            "daily": palette::DAILY,
            "niche": palette::NICHE,
            "suggestions": palette::SUGGESTIONS,
            "aliases": aliases,
            "families": families,
            "duplicates": duplicates,
        },
    })
}

/// The whole catalog in the language at `locale`, as JSON text.
/// The app's form: an action's missing member is false, null or empty.
pub fn catalog(locale: usize) -> String {
    catalog_with(locale, |a| app_action(a, locale)).to_string()
}
