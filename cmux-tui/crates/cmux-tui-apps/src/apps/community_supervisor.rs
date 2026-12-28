use super::*;

impl Supervisor {
    /// The Community source, made on first use.
    pub(in crate::apps) fn community(&self) -> Arc<Community> {
        self.community
            .get_or_init(|| {
                Community::new(
                    self.config.state_dir.as_deref(),
                    &registry_base(),
                    Arc::new(HttpRegistryFetch),
                )
            })
            .clone()
    }

    /// Runs a Community op (see the module doc).
    pub(in crate::apps) fn community_call(&self, op: &str, args: Value) -> Result<Value, ApiError> {
        match op.strip_prefix("cmux.").unwrap_or(op) {
            "apps.catalog.list" => params(args).and_then(|p| to_value(self.community_list(p)?)),
            "apps.catalog.get" => params(args).and_then(|p| to_value(self.community_get(p)?)),
            "apps.community.installs" => {
                params::<InstallsParams>(args).and_then(|_| to_value(self.community_installs()))
            }
            "apps.community.synced.put" => params(args).and_then(|p| self.community_synced_put(p)),
            other => {
                Err(ApiError::new("apps.op.unknown", format!("{other} is not a Community op")))
            }
        }
    }

    /// The cache's status, starting a background refresh when one is due.
    fn community_status(&self, force: bool) -> Status {
        let community = self.community();
        let (status, start) = community.status(force, true);
        if start {
            let me = self.me.clone();
            let worker = community.clone();
            let spawned =
                std::thread::Builder::new().name("apps-community".into()).spawn(move || {
                    let _ = worker.refresh();
                    if let Some(supervisor) = me.upgrade() {
                        supervisor.community_changed();
                    }
                });
            if spawned.is_err() {
                community.state.lock().recover_poison().refreshing = false;
            }
        }
        status
    }

    /// Tells clients (and the App Store page) to read the catalog again; an
    /// `apps-changed` with no app, so nothing reconciles or activates.
    pub(in crate::apps) fn community_changed(&self) {
        let (sinks, revision) = {
            let inner = self.inner.lock().recover_poison();
            (inner.sinks.clone(), inner.mirror.revision)
        };
        let event =
            json!({ "event": "apps-changed", "revision": revision, "transaction": "community" });
        for sink in sinks.values() {
            sink(&event);
        }
    }

    pub(in crate::apps) fn community_installed(&self) -> (Installed, Vec<SyncRecord>) {
        let sources = git_sources(self.config.state_dir.as_deref());
        let apps: BTreeSet<String> = {
            let inner = self.inner.lock().recover_poison();
            inner
                .mirror
                .apps
                .iter()
                .filter(|(_, r)| r.installed)
                .map(|(id, _)| id.clone())
                .collect()
        };
        let index = self.community().status(false, false).0.index;
        let kind_of = |reference: &str| -> (String, Option<String>) {
            index
                .as_ref()
                .and_then(|i| {
                    i.items.iter().find(|item| {
                        reference_lower(item).is_some_and(|r| r == reference.to_lowercase())
                    })
                })
                .map_or(("extension".into(), None), |item| {
                    (
                        string(item, "kind").unwrap_or_else(|| "extension".into()),
                        string(item, "name"),
                    )
                })
        };
        let mut here = Vec::new();
        let mut refs = BTreeSet::new();
        for (id, source) in &sources {
            if !apps.contains(id) {
                continue;
            }
            let (Some(reference), Some(commit)) =
                (source_ref(source), string(source, "commit").filter(|c| is_commit(c)))
            else {
                continue;
            };
            refs.insert(reference.to_lowercase());
            let (kind, name) = kind_of(&reference);
            here.push(SyncRecord {
                reference,
                kind,
                tag: string(source, "tag"),
                commit,
                app: Some(id.clone()),
                name,
            });
        }
        (Installed { apps, refs }, here)
    }

    fn community_elsewhere(&self, installed: &Installed) -> (Vec<ElsewhereRow>, Option<u64>) {
        let synced: Synced = self
            .community()
            .synced_file()
            .and_then(|path| std::fs::read(path).ok())
            .and_then(|raw| serde_json::from_slice(&raw).ok())
            .unwrap_or_default();
        let at = (synced.updated_at > 0).then_some(synced.updated_at);
        let rows = synced
            .items
            .into_iter()
            .filter(|r| r.check().is_ok())
            .filter(|r| {
                !installed.refs.contains(&r.reference.to_lowercase())
                    && !r.app.as_ref().is_some_and(|a| installed.apps.contains(a))
            })
            .map(|record| ElsewhereRow {
                install_app: format!("{}@{}", record.reference, record.commit),
                record,
                action: "install_on_this_mac",
            })
            .collect();
        (rows, at)
    }

    fn community_list(&self, p: ListParams) -> Result<ListResult, ApiError> {
        let offset = match p.cursor.as_deref() {
            None => 0,
            Some(cursor) => cursor.parse::<usize>().map_err(|_| bad_request("bad cursor"))?,
        };
        let limit = p.limit.map_or(DEFAULT_LIMIT, |l| l as usize).clamp(1, MAX_LIMIT);
        let status = self.community_status(p.refresh == Some(true));
        let (installed, _) = self.community_installed();
        let query = p.query.as_deref().map(str::to_lowercase).filter(|q| !q.trim().is_empty());
        let mut rows: Vec<CommunityRow> = status
            .index
            .as_ref()
            .map(|index| index.items.iter().filter_map(|item| row(item, &installed)).collect())
            .unwrap_or_default();
        rows.retain(|row| {
            p.kind.as_deref().is_none_or(|kind| row.kind == kind)
                && p.category.as_deref().is_none_or(|c| row.categories.iter().any(|x| x == c))
                && query.as_deref().is_none_or(|q| matches(row, q))
        });
        match p.sort.unwrap_or(Sort::Featured) {
            Sort::Featured => {}
            Sort::Downloads => rows.sort_by_key(|r| std::cmp::Reverse(r.downloads)),
            Sort::Stars => rows.sort_by_key(|r| std::cmp::Reverse(r.stars)),
            Sort::Updated => rows.sort_by(|a, b| b.updated_at.cmp(&a.updated_at)),
            Sort::Name => rows.sort_by_key(|r| r.name.to_lowercase()),
        }
        let total = rows.len();
        let listings: Vec<CommunityRow> = rows.into_iter().skip(offset).take(limit).collect();
        let end = offset.saturating_add(limit);
        let (on_other_devices, _) = self.community_elsewhere(&installed);
        Ok(ListResult {
            source: "community",
            listings,
            next_cursor: (end < total).then(|| end.to_string()),
            fetched_at: status.index.as_ref().map(|i| i.fetched_at),
            stale: status.stale,
            refreshing: status.refreshing,
            error: status.error,
            on_other_devices,
        })
    }

    fn community_get(&self, p: GetParams) -> Result<CommunityDetail, ApiError> {
        let status = self.community_status(false);
        let (installed, _) = self.community_installed();
        let wanted = p.reference.to_lowercase();
        status
            .index
            .as_ref()
            .and_then(|index| {
                index.items.iter().find(|item| {
                    reference_lower(item).is_some_and(|r| r == wanted)
                        || string(item, "id").is_some_and(|id| id == p.reference)
                })
            })
            .and_then(|item| detail(item, &installed))
            .ok_or_else(|| ApiError::new("apps.community.unknown", "no such community item"))
    }

    pub(in crate::apps) fn community_installs(&self) -> InstallsResult {
        let (installed, here) = self.community_installed();
        let (elsewhere, synced_at) = self.community_elsewhere(&installed);
        InstallsResult { here, elsewhere, synced_at }
    }

    /// The Community updates of the installed git apps against `index`, and
    /// the install mirror revision they reflect.
    fn community_updates(&self, index: Option<&Index>) -> (Vec<UpdateRow>, u64) {
        let sources = git_sources(self.config.state_dir.as_deref());
        let (installed, revision) = {
            let inner = self.inner.lock().recover_poison();
            let installed: BTreeSet<String> = inner
                .mirror
                .apps
                .iter()
                .filter(|(_, r)| r.installed)
                .map(|(id, _)| id.clone())
                .collect();
            (installed, inner.mirror.revision)
        };
        let mut updates = updates_from(index, &sources, &installed);
        self.merge_git_offers(&mut updates, &sources, &installed);
        (updates, revision)
    }

    /// The updates the cached index knows of, by app id; never starts a
    /// fetch (`installed.list` fills `state.update` from it).
    pub(in crate::apps) fn community_updates_cached(&self) -> BTreeMap<String, UpdateRow> {
        let index = self.community().status(false, false).0.index;
        let (updates, _) = self.community_updates(index.as_deref());
        updates.into_iter().map(|update| (update.app.clone(), update)).collect()
    }

    /// `apps.updates.list`: from the cached index; a due refresh runs off
    /// the request and `apps-changed {transaction: "community"}` follows it.
    pub(in crate::apps) fn community_updates_list(
        &self,
        p: UpdatesListParams,
    ) -> Result<UpdatesListResult, ApiError> {
        let checked_at = (p.check == Some(true)).then(|| {
            self.check_extension_updates_now();
            now_ms()
        });
        let status = self.community_status(p.refresh == Some(true));
        let (updates, revision) = self.community_updates(status.index.as_deref());
        Ok(UpdatesListResult {
            checked_at,
            revision,
            updates,
            fetched_at: status.index.as_ref().map(|i| i.fetched_at),
            stale: status.stale,
            refreshing: status.refreshing,
            error: status.error,
        })
    }

    /// `apps.update`: installs the app's update (`install_app`, the row's
    /// reviewed commit) through `apps.install`'s path, its user-origin check
    /// and its answer. An app with no update (current, not a Community app,
    /// not installed, or no cached index) is refused.
    pub(in crate::apps) fn community_update(
        &self,
        client: u64,
        p: UpdateParams,
        origin: Origin,
    ) -> Result<Value, ApiError> {
        if origin != Origin::User {
            return Err(ApiError::new("apps.origin", "updating an app needs a user action"));
        }
        let Some(update) = self.community_updates_cached().remove(&p.app) else {
            return Err(ApiError::new(
                "apps.update.none",
                format!("{} has no update: it is current or not a Community app", p.app),
            ));
        };
        let install = InstallParams {
            app: update.install_app,
            idempotency_key: p.idempotency_key,
            grant_optional: p.grant_optional,
            ..InstallParams::default()
        };
        self.store_install_deploy(client, install, origin)
    }

    fn community_synced_put(&self, p: SyncedPutParams) -> Result<Value, ApiError> {
        // Synced items are not capped by count: the account sends its whole list in this one
        // request, which the request line bound already bounds, and each item costs one check.
        for item in &p.items {
            item.check().map_err(bad_request)?;
        }
        let community = self.community();
        let (Some(dir), Some(file)) = (community.dir.clone(), community.synced_file()) else {
            return Err(ApiError::new("operation.failed", "no state directory"));
        };
        write_atomic(&dir, &file, &Synced { updated_at: now_ms(), items: p.items })
            .map_err(|e| ApiError::new("operation.failed", e.to_string()))?;
        to_value(self.community_installs())
    }
}

pub(super) fn reference_lower(item: &Value) -> Option<String> {
    reference(item).map(|r| r.to_lowercase())
}

/// A case-insensitive substring of the name, tagline, description, author,
/// ref or a category.
pub(super) fn matches(row: &CommunityRow, query: &str) -> bool {
    [&row.name, &row.description, &row.author, &row.reference]
        .into_iter()
        .chain(row.tagline.as_ref())
        .chain(row.categories.iter())
        .any(|field| field.to_lowercase().contains(query))
}
