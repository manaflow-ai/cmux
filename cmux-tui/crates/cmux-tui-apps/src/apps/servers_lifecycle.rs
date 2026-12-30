use super::*;
use crate::panic_free::RecoverPoison;

impl Supervisor {
    pub(in crate::apps) fn server_exit(&self, app: &str, generation: u64, exit: Exit) {
        // The path is read under the lock; the folder goes after it is released.
        let (outs, gone) = {
            let mut inner = self.inner.lock().recover_poison();
            if inner.servers.get(app).is_none_or(|s| s.generation != generation) {
                return;
            }
            let Some(mut server) = inner.servers.remove(app) else {
                return;
            };
            for timer in [server.idle.take(), server.kill.take()].into_iter().flatten() {
                self.timers.cancel(timer);
            }
            let queued: Vec<(String, Vec<u8>)> = std::mem::take(&mut server.queued);
            // Calls this process received fail; queued ones go to the next one.
            let (keep, sent): (HashMap<String, Responder>, HashMap<String, Responder>) =
                server.pending.drain().partition(|(id, _)| queued.iter().any(|(q, _)| q == id));
            let mut outs: Vec<Out> = sent
                .into_values()
                .map(|respond| {
                    Out::Respond(respond, Err(ApiError::new("apps.server_exited", exit.describe())))
                })
                .collect();
            outs.extend(self.terminal_server_gone_locked(&mut inner, app));
            outs.extend(self.cancel_relay_calls_locked(&mut inner, app));
            let level = if server.stopping { "info" } else { "error" };
            outs.extend(self.log_locked(
                &mut inner,
                app,
                level,
                format!("server {}", exit.describe()),
            ));
            outs.push(Out::Broadcast(
                json!({ "event": "apps-server", "app": app, "state": "stopped" }),
            ));
            let active = inner.mirror.apps.get(app).is_some_and(|r| r.installed && r.enabled);
            // Its temporary and socket folder goes with the process, unless a next process starts
            // now or by a restart timer (that start empties and checks the folder itself).
            let mut gone = None;
            if !queued.is_empty() {
                // Calls that arrived while it stopped: start the next process.
                outs.extend(self.restart_with_queued_locked(
                    &mut inner,
                    app,
                    keep,
                    queued,
                    server.next_id,
                    active,
                ));
            } else if !server.stopping && server.spec.always && active {
                outs.extend(self.schedule_server_restart_locked(&mut inner, app));
            } else {
                gone = self.server_dirs(app).ok().map(|(_, tmp)| tmp);
            }
            (outs, gone)
        };
        if let Some(tmp) = gone {
            super::super::server_tmp::remove_server_tmp(&tmp);
        }
        self.emit(outs);
    }

    fn restart_with_queued_locked(
        &self,
        inner: &mut Inner,
        app: &str,
        mut pending: HashMap<String, Responder>,
        queued: Vec<(String, Vec<u8>)>,
        next_id: u64,
        active: bool,
    ) -> Vec<Out> {
        let started = if active {
            self.start_server_locked(inner, app)
        } else {
            Err(ApiError::new("apps.disabled", "the app is disabled"))
        };
        match started {
            Ok(mut outs) => {
                let Some(server) = inner.servers.get_mut(app) else {
                    return outs;
                };
                // Queued calls keep their wire ids; new ones never reuse them.
                server.next_id = next_id;
                for (id, message) in queued {
                    if let Some(respond) = pending.remove(&id) {
                        server.pending.insert(id, respond);
                        server.process.send(message);
                    }
                }
                outs.extend(pending.into_values().map(|respond| {
                    Out::Respond(
                        respond,
                        Err(ApiError::new("apps.server_exited", "server restarted")),
                    )
                }));
                outs
            }
            Err(error) => pending
                .into_values()
                .map(|respond| Out::Respond(respond, Err(error.clone())))
                .collect(),
        }
    }

    /// A crashed `always` server restarts after a backoff, at most
    /// [`MAX_CRASHES`] times in a row (a successful call resets the count).
    fn schedule_server_restart_locked(&self, inner: &mut Inner, app: &str) -> Vec<Out> {
        let crashes = inner.server_crashes.entry(app.to_string()).or_default();
        crashes.count += 1;
        if crashes.count > MAX_CRASHES {
            let count = crashes.count - 1;
            return self.log_locked(
                inner,
                app,
                "error",
                format!("server crashed {count} times in a row; not restarting until the app is enabled again"),
            );
        }
        let delay = crashes
            .backoff
            .get_or_insert_with(|| {
                Backoff::new(Duration::from_millis(500), Duration::from_secs(30))
            })
            .next_delay();
        let (me, app_id) = (self.me.clone(), app.to_string());
        crashes.restart = Some(self.timers.schedule(delay, move || {
            let Some(me) = me.upgrade() else { return };
            let outs = {
                let mut inner = me.inner.lock().recover_poison();
                if let Some(crashes) = inner.server_crashes.get_mut(&app_id) {
                    crashes.restart = None;
                }
                me.sync_server_locked(&mut inner, &app_id)
            };
            me.emit(outs);
        }));
        vec![]
    }
}

impl Supervisor {
    /// The data and temporary directories of `app`'s server:
    /// `<state>/apps-data/<namespace>`, and the temporary (and socket) folder
    /// of server_tmp.rs, or why there is none (cx-wmd8x).
    /// A daemon without a state directory (an in-memory session) runs no app
    /// server: there is no private place for its data or sockets (fail closed).
    pub(in crate::apps) fn server_dirs(&self, app: &str) -> Result<(PathBuf, PathBuf), String> {
        let base = self.config.state_dir.clone().ok_or_else(|| {
            "this daemon has no state directory, so app servers do not run here".to_string()
        })?;
        let namespace = cmux_app_manifest::app_namespace(app);
        let tmp = super::super::server_tmp::server_tmp_dir(&base, &namespace)?;
        Ok((base.join("apps-data").join(&namespace), tmp))
    }

    /// Creates the server's directories and returns its environment (the
    /// allowlist in the module docs).
    pub(super) fn prepare_server_env(
        &self,
        inner: &Inner,
        app: &str,
    ) -> Result<Vec<(String, String)>, ApiError> {
        use std::os::unix::fs::DirBuilderExt;
        let failed = |e: std::io::Error| {
            ApiError::new("apps.server_failed", format!("server directories: {e}"))
        };
        let fresh = |dir: &Path| -> std::io::Result<()> {
            match std::fs::remove_dir_all(dir) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
            std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)
        };
        let (data, tmp) = self
            .server_dirs(app)
            .map_err(|e| ApiError::new("apps.server_failed", format!("server directories: {e}")))?;
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&data).map_err(failed)?;
        let entries = inner
            .catalog
            .packages
            .get(app)
            .and_then(|p| p.manifest.pointer("/server/data").and_then(Value::as_array).cloned())
            .unwrap_or_default();
        for entry in entries {
            // The schema limits names to a local id, so a name stays inside.
            let Some(name) = entry.get("name").and_then(Value::as_str) else { continue };
            let dir = data.join(name);
            if entry.get("class").and_then(Value::as_str) == Some("ephemeral") {
                fresh(&dir).map_err(failed)?;
            } else {
                std::fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(&dir)
                    .map_err(failed)?;
            }
        }
        // The socket folder is a trust boundary: checked before it is emptied and after it is made.
        super::super::server_tmp::fresh_server_tmp(&tmp)
            .map_err(|e| ApiError::new("apps.server_failed", format!("server directories: {e}")))?;
        let mut env = vec![
            ("CMUX_APP_ID".to_string(), app.to_string()),
            ("CMUX_APP_DATA_DIR".to_string(), data.to_string_lossy().into_owned()),
            ("TMPDIR".to_string(), tmp.to_string_lossy().into_owned()),
        ];
        if let Ok(lang) = std::env::var("LANG") {
            env.push(("LANG".to_string(), lang));
        }
        Ok(env)
    }

    /// Uninstall: the server's data and temporary directories go with the
    /// app's storage.
    pub(in crate::apps) fn remove_server_dirs(&self, app: &str) {
        if let Ok((data, tmp)) = self.server_dirs(app) {
            let _ = std::fs::remove_dir_all(data);
            super::super::server_tmp::remove_server_tmp(&tmp);
        }
    }
}
