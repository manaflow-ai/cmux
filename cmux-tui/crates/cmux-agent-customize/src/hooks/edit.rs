use super::*;

// ---------------------------------------------------------------- edits

/// Looks `id` up in a fresh listing.
pub fn find(paths: &AgentPaths, id: &str) -> anyhow::Result<HookEntry> {
    let listing = list(paths);
    listing
        .hooks
        .into_iter()
        .find(|hook| hook.id == id)
        .with_context(|| format!("no hook with id {id:?} (run `cmux agent-config hooks list`)"))
}

fn check_editable(hook: &HookEntry, allow_cmux: bool) -> anyhow::Result<()> {
    match hook.owner {
        Owner::Plugin => bail!(
            "{} comes from the Claude Code plugin {}; turn the plugin off instead",
            hook.id,
            hook.plugin.as_deref().unwrap_or("?")
        ),
        Owner::Cmux if !allow_cmux => {
            bail!("{} is cmux's own hook; pass --allow-cmux to change it", hook.id)
        }
        _ => Ok(()),
    }
}

/// Turns one hook on or off. Returns the hook as listed afterwards.
pub fn set_enabled(
    paths: &AgentPaths,
    id: &str,
    enabled: bool,
    allow_cmux: bool,
) -> anyhow::Result<HookEntry> {
    let hook = find(paths, id)?;
    check_editable(&hook, allow_cmux)?;
    if hook.enabled == enabled {
        return Ok(hook);
    }
    match hook.agent {
        Agent::Codex => {
            let key = hook.state_key.as_deref().context("this Codex hook has no state key")?;
            edit_codex_config(paths, |document| {
                let entry = codex_state_entry(document, key)?;
                if enabled {
                    entry.remove("enabled");
                    drop_empty_codex_state(document, key);
                } else {
                    entry.insert("enabled", toml_edit::value(false));
                }
                Ok(())
            })?;
        }
        Agent::Claude if enabled => claude_enable(paths, &hook)?,
        Agent::Claude => claude_disable(paths, &hook)?,
    }
    find(paths, id)
}

/// Adds a user hook at the end of the event's groups; returns it as listed.
/// A new Codex hook is also marked trusted (the person adding it through
/// cmux approves it), so Codex runs it without a separate review.
pub fn add(paths: &AgentPaths, new: &NewHook) -> anyhow::Result<HookEntry> {
    let events = match new.agent {
        Agent::Claude => CLAUDE_EVENTS,
        Agent::Codex => CODEX_EVENTS,
    };
    if !events.contains(&new.event.as_str()) {
        bail!(
            "{} has no hook event {:?} (one of: {})",
            new.agent.as_str(),
            new.event,
            events.join(", ")
        );
    }
    if new.command.trim().is_empty() {
        bail!("a hook needs a command");
    }
    let path = match new.agent {
        Agent::Claude => claude_file_for(paths, new.scope)?,
        Agent::Codex => codex_file_for(paths, new.scope)?,
    };
    let mut handler = IndexMap::new();
    handler.insert("type".to_owned(), OJson::from("command"));
    handler.insert("command".to_owned(), OJson::from(new.command.as_str()));
    if let Some(timeout) = new.timeout {
        handler.insert("timeout".to_owned(), OJson::from(timeout));
    }
    let mut group = IndexMap::new();
    if let Some(matcher) = new.matcher.as_deref().filter(|matcher| !matcher.is_empty()) {
        group.insert("matcher".to_owned(), OJson::from(matcher));
    }
    group.insert("hooks".to_owned(), OJson::Array(vec![OJson::Object(handler)]));
    let mut group_index = 0;
    edit_json(paths, &path, |root| {
        let groups = event_groups_mut(root, &new.event)?;
        groups.push(OJson::Object(group));
        group_index = groups.len() - 1;
        Ok(())
    })?;
    let listing = list(paths);
    let hook = listing
        .hooks
        .into_iter()
        .find(|hook| {
            hook.file == path
                && hook.event == new.event
                && hook.location.group == group_index
                && hook.location.handler == 0
                && hook.enabled
        })
        .context("the new hook is not in the listing after the write")?;
    if hook.agent == Agent::Codex {
        let key = hook.state_key.clone().context("the new Codex hook has no state key")?;
        let hash = codex_hash(&hook).context("the new Codex hook has no trust hash")?;
        edit_codex_config(paths, |document| {
            let entry = codex_state_entry(document, &key)?;
            entry.remove("enabled");
            entry.insert("trusted_hash", toml_edit::value(hash));
            Ok(())
        })?;
        return find(paths, &hook.id);
    }
    Ok(hook)
}

/// Removes one hook (a disabled Claude hook is dropped from the store).
pub fn remove(paths: &AgentPaths, id: &str, allow_cmux: bool) -> anyhow::Result<HookEntry> {
    let hook = find(paths, id)?;
    check_editable(&hook, allow_cmux)?;
    if hook.read_only && hook.owner == Owner::User {
        bail!("{} lives in {}; edit that file to remove it", hook.id, hook.file.display());
    }
    if let Some(index) = hook.location.disabled_index {
        edit_disabled_store(paths, |store| {
            if index < store.len() {
                store.remove(index);
            }
            Ok(())
        })?;
        return Ok(hook);
    }
    let mut group_emptied = false;
    edit_json(paths, &hook.file, |root| {
        group_emptied = take_handler(root, &hook, true)?.1;
        Ok(())
    })?;
    if hook.agent == Agent::Codex {
        rekey_codex_states_after_remove(paths, &hook, group_emptied)?;
    }
    Ok(hook)
}

fn event_groups_mut<'a>(root: &'a mut OJson, event: &str) -> anyhow::Result<&'a mut Vec<OJson>> {
    let object = root.as_object_mut().context("the settings file is not a JSON object")?;
    let hooks = object.entry("hooks".to_owned()).or_insert_with(OJson::object);
    let hooks = hooks.as_object_mut().context("`hooks` is not an object")?;
    let groups = hooks.entry(event.to_owned()).or_insert_with(|| OJson::Array(Vec::new()));
    groups.as_array_mut().with_context(|| format!("`hooks.{event}` is not an array"))
}

/// Takes `hook`'s handler out of `root`, checking it is the one listed.
/// Returns the handler and whether its group was emptied (and removed).
/// An emptied event goes; an emptied `hooks` object goes only when
/// `drop_empty_hooks` (a removal; a turned-off hook keeps `"hooks": {}` so
/// turning it back on leaves the file's key order as it was).
fn take_handler(
    root: &mut OJson,
    hook: &HookEntry,
    drop_empty_hooks: bool,
) -> anyhow::Result<(OJson, bool)> {
    let events =
        root.get_mut("hooks").and_then(OJson::as_object_mut).context("the file has no hooks")?;
    let groups = events
        .get_mut(&hook.event)
        .and_then(OJson::as_array_mut)
        .with_context(|| format!("the file has no {} hooks", hook.event))?;
    let group = groups.get_mut(hook.location.group).context("the hook moved; list again")?;
    let handlers = group
        .get_mut("hooks")
        .and_then(OJson::as_array_mut)
        .context("the hook moved; list again")?;
    let handler = handlers.get(hook.location.handler).context("the hook moved; list again")?;
    let command = ["command", "prompt", "url", "tool"]
        .iter()
        .find_map(|key| handler.get(key).and_then(OJson::as_str))
        .unwrap_or_default();
    if command != hook.command {
        bail!("the hook changed on disk since it was listed; list again");
    }
    let handler = handlers.remove(hook.location.handler);
    let emptied = handlers.is_empty();
    if emptied {
        groups.remove(hook.location.group);
    }
    if groups.is_empty() {
        events.shift_remove(&hook.event);
    }
    if drop_empty_hooks
        && events.is_empty()
        && let Some(object) = root.as_object_mut()
    {
        object.shift_remove("hooks");
    }
    Ok((handler, emptied))
}

fn group_matcher(group: &OJson) -> Option<&str> {
    group.get("matcher").and_then(OJson::as_str).filter(|matcher| !matcher.is_empty())
}

fn group_handlers(group: &OJson) -> &[OJson] {
    group.get("hooks").and_then(OJson::as_array).map(Vec::as_slice).unwrap_or_default()
}

/// The layout group `file_group` is: the same matcher and a handler in common.
fn layout_group_of(layout: &[OJson], file_group: &OJson) -> Option<usize> {
    layout.iter().position(|candidate| {
        group_matcher(candidate) == group_matcher(file_group)
            && group_handlers(file_group)
                .iter()
                .any(|handler| group_handlers(candidate).contains(handler))
    })
}

/// The event's groups as they were before cmux turned any of them off: the
/// layout every disabled record of one file and event shares, so turning
/// hooks back on in any order puts each where it was. Starts as the file's
/// groups at the first turn-off; a handler the layout lacks (added since) is
/// placed after the handler before it in the file.
fn claude_layout(store: &[OJson], root: &OJson, hook: &HookEntry, handler: &OJson) -> OJson {
    let file = hook.file.to_string_lossy();
    let shared = store
        .iter()
        .filter(|record| {
            record.get("file").and_then(OJson::as_str) == Some(file.as_ref())
                && record.get("event").and_then(OJson::as_str) == Some(hook.event.as_str())
        })
        .find_map(|record| record.get("layout").cloned());
    let file_groups =
        root.get("hooks").and_then(|hooks| hooks.get(&hook.event)).and_then(OJson::as_array);
    let Some(mut layout) = shared else {
        let events = root
            .get("hooks")
            .and_then(OJson::as_object)
            .map(|events| events.keys().map(|key| OJson::from(key.as_str())).collect())
            .unwrap_or_default();
        let mut map = IndexMap::new();
        map.insert("events".to_owned(), OJson::Array(events));
        map.insert("groups".to_owned(), OJson::Array(file_groups.cloned().unwrap_or_default()));
        return OJson::Object(map);
    };
    let known = layout
        .get("groups")
        .and_then(OJson::as_array)
        .is_some_and(|groups| groups.iter().any(|group| group_handlers(group).contains(handler)));
    if known {
        return layout;
    }
    let file_group = file_groups.and_then(|groups| groups.get(hook.location.group));
    if let Some(groups) = layout.get_mut("groups").and_then(OJson::as_array_mut) {
        match file_group.and_then(|group| layout_group_of(groups, group).map(|at| (group, at))) {
            Some((group, at)) => {
                let before = group_handlers(group).iter().take(hook.location.handler);
                if let Some(handlers) = groups
                    .get_mut(at)
                    .and_then(|group| group.get_mut("hooks"))
                    .and_then(OJson::as_array_mut)
                {
                    let after = before
                        .rev()
                        .find_map(|previous| handlers.iter().position(|item| item == previous))
                        .map_or(0, |index| index + 1);
                    handlers.insert(after, handler.clone());
                }
            }
            None => groups.push(file_group.cloned().unwrap_or_else(|| {
                let mut map = IndexMap::new();
                if let Some(matcher) = &hook.matcher {
                    map.insert("matcher".to_owned(), OJson::from(matcher.as_str()));
                }
                map.insert("hooks".to_owned(), OJson::Array(vec![handler.clone()]));
                OJson::Object(map)
            })),
        }
    }
    layout
}

/// The order of the file's events before cmux turned any of its hooks off:
/// the one its disabled records keep, with any event the file has now and the
/// order lacks placed after the event before it in the file.
fn claude_event_order(store: &[OJson], root: &OJson, file: &str) -> OJson {
    let current: Vec<&str> = root
        .get("hooks")
        .and_then(OJson::as_object)
        .map(|events| events.keys().map(String::as_str).collect())
        .unwrap_or_default();
    let mut order: Vec<String> = store
        .iter()
        .filter(|record| record.get("file").and_then(OJson::as_str) == Some(file))
        .find_map(|record| record.get("layout").and_then(|layout| layout.get("events")))
        .and_then(OJson::as_array)
        .map(|names| names.iter().filter_map(OJson::as_str).map(str::to_owned).collect())
        .unwrap_or_default();
    for (at, name) in current.iter().enumerate() {
        if order.iter().any(|known| known == name) {
            continue;
        }
        let after = current
            .iter()
            .take(at)
            .rev()
            .find_map(|previous| order.iter().position(|known| known == previous))
            .map_or(0, |index| index + 1);
        order.insert(after, (*name).to_owned());
    }
    OJson::Array(order.iter().map(|name| OJson::from(name.as_str())).collect())
}

fn claude_disable(paths: &AgentPaths, hook: &HookEntry) -> anyhow::Result<()> {
    // The store gets the handler first; when the settings write then fails,
    // the store entry is taken back, so a failure never loses the handler.
    // The settings file's lock is held from this read to the write below.
    let _lock = lock(paths, &hook.file)?;
    let original = read_json(&hook.file)?.context("the settings file is gone")?;
    let mut edited = original.clone();
    let (handler, _) = take_handler(&mut edited, hook, false)?;
    let file = hook.file.to_string_lossy().into_owned();
    let mut record = IndexMap::new();
    record.insert("file".to_owned(), OJson::from(file.as_str()));
    record.insert("scope".to_owned(), OJson::from(hook.scope.as_str()));
    record.insert("event".to_owned(), OJson::from(hook.event.as_str()));
    if let Some(matcher) = &hook.matcher {
        record.insert("matcher".to_owned(), OJson::from(matcher.as_str()));
    }
    record.insert("group".to_owned(), OJson::from(hook.location.group as u64));
    record.insert("index".to_owned(), OJson::from(hook.location.handler as u64));
    record.insert("handler".to_owned(), handler.clone());
    edit_disabled_store(paths, |store| {
        let events = claude_event_order(store, &original, &file);
        let mut layout = claude_layout(store, &original, hook, &handler);
        if let Some(map) = layout.as_object_mut() {
            map.insert("events".to_owned(), events.clone());
        }
        // Every record of this file and event shares the one layout, and
        // every record of this file the one order of the events.
        for other in store.iter_mut() {
            if other.get("file").and_then(OJson::as_str) != Some(file.as_str()) {
                continue;
            }
            let same_event =
                other.get("event").and_then(OJson::as_str) == Some(hook.event.as_str());
            let Some(map) = other.as_object_mut() else { continue };
            if same_event {
                map.insert("layout".to_owned(), layout.clone());
            } else if let Some(other_layout) = map.get_mut("layout").and_then(OJson::as_object_mut)
            {
                other_layout.insert("events".to_owned(), events.clone());
            }
        }
        record.insert("layout".to_owned(), layout);
        store.push(OJson::Object(record));
        Ok(())
    })?;
    if let Err(error) = write_json(paths, &hook.file, &edited) {
        // Undo the store append.
        let _ = edit_disabled_store(paths, |store| {
            store.pop();
            Ok(())
        });
        return Err(error);
    }
    Ok(())
}

/// Where a turned-off handler goes back: its layout group's file group (else
/// a new group after the file groups that come before it in the layout), after
/// the last handler that came before it in the layout and is still there.
fn claude_reinsert(
    root: &mut OJson,
    hook: &HookEntry,
    handler: OJson,
    layout: Option<&OJson>,
) -> anyhow::Result<()> {
    let object = root.as_object_mut().context("the settings file is not a JSON object")?;
    let events = object.entry("hooks".to_owned()).or_insert_with(OJson::object);
    let events = events.as_object_mut().context("`hooks` is not an object")?;
    if !events.contains_key(&hook.event) {
        // Back between the events it sat between.
        let order: Vec<&str> = layout
            .and_then(|layout| layout.get("events"))
            .and_then(OJson::as_array)
            .map(|names| names.iter().filter_map(OJson::as_str).collect())
            .unwrap_or_default();
        let at = order
            .iter()
            .position(|name| *name == hook.event)
            .and_then(|mine| {
                order.iter().take(mine).rev().find_map(|previous| events.get_index_of(*previous))
            })
            .map_or(if order.contains(&hook.event.as_str()) { 0 } else { events.len() }, |index| {
                index + 1
            });
        events.shift_insert(at, hook.event.clone(), OJson::Array(Vec::new()));
    }
    let groups = events
        .get_mut(&hook.event)
        .and_then(OJson::as_array_mut)
        .with_context(|| format!("`hooks.{}` is not an array", hook.event))?;
    let new_group = |handler: OJson| {
        let mut group = IndexMap::new();
        if let Some(matcher) = &hook.matcher {
            group.insert("matcher".to_owned(), OJson::from(matcher.as_str()));
        }
        group.insert("hooks".to_owned(), OJson::Array(vec![handler]));
        OJson::Object(group)
    };
    let layout_groups = layout.and_then(|layout| layout.get("groups")).and_then(OJson::as_array);
    let place = layout_groups.and_then(|layout_groups| {
        let mine =
            layout_groups.iter().position(|group| group_handlers(group).contains(&handler))?;
        Some((layout_groups, mine))
    });
    let Some((layout_groups, mine)) = place else {
        // No layout (a record from before layouts): its old group and index.
        let same_matcher = |group: &OJson| group_matcher(group) == hook.matcher.as_deref();
        match groups
            .get_mut(hook.location.group)
            .filter(|group| same_matcher(group))
            .and_then(|group| group.get_mut("hooks"))
            .and_then(OJson::as_array_mut)
        {
            Some(handlers) => {
                let at = hook.location.handler.min(handlers.len());
                handlers.insert(at, handler);
            }
            None => {
                let at = hook.location.group.min(groups.len());
                groups.insert(at, new_group(handler));
            }
        }
        return Ok(());
    };
    let mapped: Vec<Option<usize>> =
        groups.iter().map(|group| layout_group_of(layout_groups, group)).collect();
    match mapped.iter().position(|at| *at == Some(mine)) {
        Some(index) => {
            let layout_handlers = layout_groups.get(mine).map(group_handlers).unwrap_or_default();
            let position = layout_handlers.iter().position(|item| *item == handler).unwrap_or(0);
            let handlers = groups
                .get_mut(index)
                .and_then(|group| group.get_mut("hooks"))
                .and_then(OJson::as_array_mut)
                .context("a hook group has no `hooks` array")?;
            let at = layout_handlers
                .iter()
                .take(position)
                .rev()
                .find_map(|previous| handlers.iter().position(|item| item == previous))
                .map_or(0, |index| index + 1);
            handlers.insert(at, handler);
        }
        None => {
            let at = mapped
                .iter()
                .rposition(|at| at.is_some_and(|at| at < mine))
                .map_or(0, |index| index + 1);
            groups.insert(at, new_group(handler));
        }
    }
    Ok(())
}

fn claude_enable(paths: &AgentPaths, hook: &HookEntry) -> anyhow::Result<()> {
    let index = hook.location.disabled_index.context("this hook is not in the disabled store")?;
    let store = read_disabled_store(&disabled_store_path(paths))?;
    let record = store.get(index).cloned().context("the disabled store changed; list again")?;
    let handler = record.get("handler").cloned().context("the disabled record has no handler")?;
    edit_json(paths, &hook.file, |root| {
        claude_reinsert(root, hook, handler, record.get("layout"))
    })?;
    edit_disabled_store(paths, |store| {
        if store.get(index) == Some(&record) {
            store.remove(index);
        }
        Ok(())
    })
}

/// Codex keys `hooks.state` by position, so taking a handler out moves the
/// handlers after it: within its group when the group stays, or every later
/// group of that event when the group went away. Their state (enabled,
/// trusted_hash) moves with them, and the removed handler's state goes.
fn rekey_codex_states_after_remove(
    paths: &AgentPaths,
    hook: &HookEntry,
    group_emptied: bool,
) -> anyhow::Result<()> {
    let Some(removed_key) = hook.state_key.clone() else { return Ok(()) };
    let label = cmux_tui_hooks::codex_hook_state_label(&hook.event)?;
    let prefix = format!("{}:{label}:", paths.codex_state_key_path(&hook.file).display());
    let (group, handler) = (hook.location.group, hook.location.handler);
    edit_codex_config(paths, |document| {
        let Some(state) = document
            .get_mut("hooks")
            .and_then(|hooks| hooks.as_table_like_mut())
            .and_then(|hooks| hooks.get_mut("state"))
            .and_then(|state| state.as_table_like_mut())
        else {
            return Ok(());
        };
        state.remove(&removed_key);
        let mut moves = Vec::new();
        for (key, _) in state.iter() {
            let Some(rest) = key.strip_prefix(&prefix) else { continue };
            let Some((g, h)) = rest.split_once(':') else { continue };
            let (Ok(g), Ok(h)) = (g.parse::<usize>(), h.parse::<usize>()) else { continue };
            let moved = if group_emptied {
                (g > group).then(|| (g - 1, h))
            } else {
                (g == group && h > handler).then(|| (g, h - 1))
            };
            if let Some((ng, nh)) = moved {
                moves.push((key.to_owned(), format!("{prefix}{ng}:{nh}"), (g, h)));
            }
        }
        // Lowest first, so a move never lands on a key not yet moved.
        moves.sort_by_key(|(_, _, position)| *position);
        for (old, new, _) in moves {
            if let Some(item) = state.remove(&old) {
                state.insert(&new, item);
            }
        }
        Ok(())
    })
}

// ---------------------------------------------------------------- files

pub(super) fn disabled_store_path(paths: &AgentPaths) -> PathBuf {
    paths.store_dir.join(DISABLED_STORE_FILE)
}

pub(super) fn read_disabled_store(path: &Path) -> anyhow::Result<Vec<OJson>> {
    Ok(match read_json(path)? {
        Some(root) => root.get("disabled").and_then(OJson::as_array).cloned().unwrap_or_default(),
        None => Vec::new(),
    })
}

fn edit_disabled_store(
    paths: &AgentPaths,
    edit: impl FnOnce(&mut Vec<OJson>) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let path = disabled_store_path(paths);
    let _lock = lock(paths, &path)?;
    let mut store = read_disabled_store(&path)?;
    edit(&mut store)?;
    let mut root = IndexMap::new();
    root.insert(
        "$comment".to_owned(),
        OJson::from("Claude Code hooks cmux turned off. `cmux agent-config hooks enable ID` puts one back where it was."),
    );
    root.insert("disabled".to_owned(), OJson::Array(store));
    write_json(paths, &path, &OJson::Object(root))
}

pub(super) fn read_json(path: &Path) -> anyhow::Result<Option<OJson>> {
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error).with_context(|| format!("reading {}", path.display())),
    };
    OJson::parse(&text).map(Some).with_context(|| format!("parsing {}", path.display()))
}

fn edit_json(
    paths: &AgentPaths,
    path: &Path,
    edit: impl FnOnce(&mut OJson) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let _lock = lock(paths, path)?;
    let mut root = read_json(path)?.unwrap_or_else(OJson::object);
    edit(&mut root)?;
    write_json(paths, path, &root)
}

/// Holds `path`'s edit lock until it drops: the lock a settings edit of the same file takes
/// ([`crate::write::Store::lock`]), so a hooks edit and a settings edit never both start from
/// the same file and drop each other's change. Each edit takes it once, around its own read and
/// write, never nested for one file (a second lock of a held file waits out its deadline).
fn lock(paths: &AgentPaths, path: &Path) -> anyhow::Result<fs::File> {
    paths.edits.lock(path).with_context(|| format!("waiting to edit {}", path.display()))
}

/// Writes `root` to `path` (the caller holds `path`'s [`lock`]).
/// Members the edit left alone keep their text ([`OJson::render_over`]).
fn write_json(paths: &AgentPaths, path: &Path, root: &OJson) -> anyhow::Result<()> {
    let text = match fs::read_to_string(path) {
        Ok(old) => root.render_over(&old),
        Err(_) => root.to_pretty(),
    };
    write_text(paths, path, &text)
}

/// Replaces `path` with `text` through the shared store: backups of the prior file, then an
/// atomic rename. A file already holding `text` is left alone (no backup churn).
fn write_text(paths: &AgentPaths, path: &Path, text: &str) -> anyhow::Result<()> {
    if fs::read(path).ok().as_deref() == Some(text.as_bytes()) {
        return Ok(());
    }
    paths.edits.replace(path, text).with_context(|| format!("writing {}", path.display()))
}

pub(super) fn edit_codex_config(
    paths: &AgentPaths,
    edit: impl FnOnce(&mut toml_edit::DocumentMut) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let path = paths.codex_home.join("config.toml");
    let _lock = lock(paths, &path)?;
    // The lock every cmux writer of a codex home's config takes (the hook installer, acpmux,
    // the settings part).
    let _codex_lock = cmux_tui_platform::codex_config_lock::lock(
        &paths.codex_home.join(cmux_tui_platform::codex_config_lock::LOCK_FILE),
    );
    let text = match fs::read_to_string(&path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => return Err(error).with_context(|| format!("reading {}", path.display())),
    };
    let mut document: toml_edit::DocumentMut =
        text.parse().with_context(|| format!("parsing {}", path.display()))?;
    edit(&mut document)?;
    write_text(paths, &path, &document.to_string())
}

/// Takes out what `codex_state_entry` made for KEY once it holds nothing:
/// the `[hooks.state."<key>"]` table, then `hooks.state` and `hooks` when
/// they are empty implicit tables (no header of their own in the file), so a
/// turn off and back on of a hook with no state entry gives back the file.
fn drop_empty_codex_state(document: &mut toml_edit::DocumentMut, key: &str) {
    let Some(hooks) = document.get_mut("hooks").and_then(|item| item.as_table_like_mut()) else {
        return;
    };
    if let Some(state) = hooks.get_mut("state").and_then(|item| item.as_table_like_mut())
        && state
            .get(key)
            .and_then(|item| item.as_table_like())
            .is_some_and(|entry| entry.is_empty())
    {
        state.remove(key);
    }
    let empty_implicit = |item: Option<&toml_edit::Item>| {
        item.and_then(|item| item.as_table())
            .is_some_and(|table| table.is_empty() && table.is_implicit())
    };
    if empty_implicit(hooks.get("state")) {
        hooks.remove("state");
    }
    if empty_implicit(document.get("hooks")) {
        document.remove("hooks");
    }
}

/// `hooks.state."<key>"` as a table, created (as a `[hooks.state."<key>"]`
/// header, the shape Codex writes) when absent.
fn codex_state_entry<'a>(
    document: &'a mut toml_edit::DocumentMut,
    key: &str,
) -> anyhow::Result<&'a mut dyn toml_edit::TableLike> {
    let hooks = document
        .entry("hooks")
        .or_insert_with(|| {
            let mut table = toml_edit::Table::new();
            table.set_implicit(true);
            toml_edit::Item::Table(table)
        })
        .as_table_like_mut()
        .context("`hooks` in config.toml is not a table")?;
    let state = hooks
        .entry("state")
        .or_insert_with(|| {
            let mut table = toml_edit::Table::new();
            table.set_implicit(true);
            toml_edit::Item::Table(table)
        })
        .as_table_like_mut()
        .context("`hooks.state` in config.toml is not a table")?;
    state
        .entry(key)
        .or_insert_with(|| toml_edit::Item::Table(toml_edit::Table::new()))
        .as_table_like_mut()
        .with_context(|| format!("`hooks.state.{key:?}` in config.toml is not a table"))
}
