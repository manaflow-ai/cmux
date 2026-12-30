use super::*;

impl Supervisor {
    /// The storage database, opened on first use. Lock order: `inner`, then
    /// `storage`.
    pub(in crate::apps) fn storage(&self) -> std::sync::MutexGuard<'_, Option<Storage>> {
        let mut guard = self.storage.lock().recover_poison();
        if guard.is_none() {
            let path = self.config.state_dir.as_ref().map(|d| d.join("apps-storage.sqlite"));
            *guard = Storage::open(path.as_deref()).ok();
        }
        guard
    }

    /// Read an installed app's `cmux.keys` overrides only when its catalog
    /// actually declares page keys. Other apps never open storage on list.
    pub(super) fn page_key_overrides(&self, inner: &Inner, app: &str) -> Option<Value> {
        let installed = inner.mirror.apps.get(app).is_some_and(|r| r.installed);
        if !installed || !inner.catalog.packages.get(app).is_some_and(Package::has_page_keys) {
            return None;
        }
        let storage = self.storage();
        let value = storage
            .as_ref()?
            .call(
                app,
                "app.storage.get",
                &json!({ "key": super::super::page_keys::OVERRIDES_KEY }),
                Self::synced_locked(inner, app),
            )
            .ok()?;
        value.is_object().then_some(value)
    }

    /// Refresh every client after an app changes its page-key overrides.
    pub(in crate::apps) fn page_keys_changed(&self, app: &str) {
        let revision =
            self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner).mirror.revision;
        self.emit(vec![Out::Broadcast(json!({
            "event": "apps-changed",
            "revision": revision,
            "transaction": "page-keys",
            "app": app,
        }))]);
    }

    /// Writes `apps.json` durably: temp file, fsync, rename.
    pub(in crate::apps) fn persist(&self, mirror: &Mirror) -> std::io::Result<()> {
        use std::io::Write as _;
        let Some(dir) = &self.config.state_dir else { return Ok(()) };
        // `apps-set` writes off the supervisor lock: two writers never share the temp file.
        let _one = self.persisting.lock().recover_poison();
        #[cfg(test)]
        persist_test_pause(dir);
        // A fresh daemon may not have created its state directory yet.
        std::fs::create_dir_all(dir)?;
        let temp = dir.join("apps.json.tmp");
        let mirror = mirror.to_stored().map_err(std::io::Error::other)?;
        let body = serde_json::to_vec_pretty(&json!({ "version": 1, "mirror": mirror }))
            .map_err(std::io::Error::other)?;
        let mut file = std::fs::File::create(&temp)?;
        file.write_all(&body)?;
        file.sync_all()?;
        std::fs::rename(&temp, dir.join("apps.json"))
    }

    /// The grant a host of `key` runs with.
    pub(in crate::apps) fn grant_for(inner: &Inner, key: &HostKey) -> Grant {
        if key.preview {
            return Grant { preview: true, ..Grant::default() };
        }
        let record = inner.mirror.apps.get(&key.app);
        let requested = inner.catalog.packages.get(&key.app).map(Package::facts);
        let scopes = match (record, requested) {
            // Grants never exceed what the current manifest asks for.
            (Some(record), Some(facts)) => record
                .grants
                .iter()
                .filter(|s| facts.requested.contains(*s) || facts.optional.contains(*s))
                .cloned()
                .collect(),
            _ => BTreeSet::new(),
        };
        Grant { scopes, sandboxed: record.is_none_or(|r| r.sandboxed), ..Grant::default() }
    }
}

impl Drop for Supervisor {
    fn drop(&mut self) {
        self.timers.stop();
        let inner = self.inner.get_mut().recover_poison();
        for host in inner.hosts.values() {
            if let Some(process) = &host.process {
                process.shutdown();
            }
        }
        // Servers are children of the daemon; none outlives the supervisor.
        for server in inner.servers.values() {
            server.process.kill();
        }
    }
}

/// Whether `outs` may change which apps run in the background
/// (`activation.rs`): an `apps-changed` (install, enable, grant, safe mode,
/// local reload) or an `apps-budget` (pause, resume). `Some` holds the apps
/// a local reload saved, which get a new try after a failure.
pub(super) fn background_triggers(outs: &[Out]) -> Option<BTreeSet<String>> {
    let mut triggered = false;
    let mut saved = BTreeSet::new();
    for out in outs {
        let Out::Broadcast(value) = out else { continue };
        match value["event"].as_str() {
            Some("apps-changed") => {
                triggered = true;
                if value["transaction"] == "local-reload"
                    && let Some(app) = value["app"].as_str()
                {
                    saved.insert(app.to_string());
                }
            }
            Some("apps-budget") => triggered = true,
            _ => {}
        }
    }
    triggered.then_some(saved)
}

/// A slow `apps.json` write on demand: an fsync on a busy disk takes seconds.
#[cfg(test)]
static PERSIST_PAUSES: Mutex<Vec<(PathBuf, Duration)>> = Mutex::new(Vec::new());

/// The next `apps.json` write into `dir` takes `pause` longer.
#[cfg(test)]
pub(in crate::apps) fn pause_next_persist(dir: &std::path::Path, pause: Duration) {
    PERSIST_PAUSES.lock().recover_poison().push((dir.to_path_buf(), pause));
}

#[cfg(test)]
pub(super) fn persist_test_pause(dir: &std::path::Path) {
    let pause = {
        let mut pauses = PERSIST_PAUSES.lock().recover_poison();
        let index = pauses.iter().position(|(d, _)| d == dir);
        index.map(|i| pauses.remove(i).1)
    };
    if let Some(pause) = pause {
        std::thread::sleep(pause);
    }
}

pub(super) fn load_mirror(state_dir: Option<&std::path::Path>) -> Mirror {
    let Some(dir) = state_dir else { return Mirror::default() };
    let path = dir.join("apps.json");
    let Ok(raw) = std::fs::read(&path) else { return Mirror::default() };
    // A record or field of a newer build is kept, not a reason to set the file aside.
    match serde_json::from_slice::<Value>(&raw)
        .ok()
        .and_then(|mut v| v.get_mut("mirror").map(Value::take).and_then(Mirror::from_stored))
    {
        Some(mirror) => mirror,
        None => {
            // Keep the unreadable file for diagnosis; start from an empty mirror.
            let _ = std::fs::rename(&path, dir.join("apps.json.corrupt"));
            Mirror::default()
        }
    }
}

/// `{scope: class}` for the manifest's scopes and optionalScopes; a scope
/// the class table does not know is `unknown`.
pub(super) fn scope_classes(facts: &mirror::Facts) -> serde_json::Map<String, Value> {
    use cmux_app_manifest::ScopeClass;
    facts
        .requested
        .iter()
        .chain(&facts.optional)
        .map(|scope| {
            let class = match cmux_app_manifest::scope_info(scope).map(|info| info.class) {
                Some(ScopeClass::Standard) => "standard",
                Some(ScopeClass::Sensitive) => "sensitive",
                Some(ScopeClass::Restricted) => "restricted",
                Some(ScopeClass::Elevated) => "elevated",
                None => "unknown",
            };
            (scope.clone(), json!(class))
        })
        .collect()
}

/// One `apps-list` entry.
pub(in crate::apps) fn entry(
    id: &str,
    package: Option<&Package>,
    record: Option<&Record>,
    key_overrides: Option<&Value>,
) -> Value {
    let facts = package.map(Package::facts);
    let source =
        record.map(|r| r.source).or(package.map(|p| p.source)).unwrap_or(mirror::Source::User);
    let fallback = mirror::absent(source, facts.as_ref());
    let record = record.unwrap_or(&fallback);
    json!({
        "id": id,
        "version": package.map(|p| p.version.as_str()).unwrap_or(""),
        "tier": package.map(|p| p.tier).unwrap_or(mirror::Tier::Unverified),
        "installed": record.installed,
        "enabled": record.enabled,
        "hidden": record.hidden,
        "hidden_access": record.hidden_access,
        "source": record.source,
        "grants": record.grants,
        // The class of every scope the manifest asks for, so the
        // confirmation sheet can warn on sensitive, restricted and elevated.
        "scope_classes": facts.as_ref().map(scope_classes).unwrap_or_default(),
        "sandboxed": record.sandboxed,
        // First-party apps offer Hide and Show only, never Remove.
        "hide_only": package.is_some_and(|p| p.tier == mirror::Tier::FirstParty),
        "available": package.is_some(),
        // Local connections only (apps commands refuse remote ones), so the
        // client may read icons and images straight from the package.
        "bundle_dir": package.map(|p| p.dir.to_string_lossy().into_owned()),
        // Palette entries (`apps-run {app, op}` runs them).
        "commands": package.map(|p| p.palette_commands(key_overrides)).unwrap_or_default(),
        // `contributes.keybindings` in keybindings.json form, for the
        // client's app binding layer (an own op runs as `app.command.run`).
        "keybindings": package.map(Package::keybindings).unwrap_or_default(),
        "manifest": package.map(|p| p.manifest.clone()).unwrap_or(Value::Null),
        // The web panes the client may host (`render: web`): each page's
        // file root inside `bundle_dir` and its entry file, as the manifest
        // rules accepted them (cmux_app_manifest::web_pages).
        "web_pages": package.map(|p| web_pages_json(&p.manifest)).unwrap_or_default(),
    })
}

pub(super) fn web_pages_json(manifest: &Value) -> Vec<Value> {
    cmux_app_manifest::web_pages(manifest)
        .into_iter()
        .map(|page| {
            json!({ "interface": page.interface, "root": page.root, "entry": page.entry, "symbol": page.symbol })
        })
        .collect()
}
