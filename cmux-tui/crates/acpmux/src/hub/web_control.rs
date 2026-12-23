//! Part of `Hub`; see `hub/mod.rs`. Web control of a session (a prompt, a
//! permission answer, a mode or option set) follows the asking-mode table
//! (`web_modes.rs`), built and logged once at start and at every reload.
//!
//! The check is stateless on the mode: a Web connection controls a session
//! only while its CURRENT mode is in the table, whatever wrote that mode (a
//! load, a resume, a pool claim, a preset, a harness switch, the harness
//! itself). It runs in the remote guard and again when a queued prompt is
//! dispatched or an answer is applied, under the session's meta lock, the
//! same lock every mode write takes (`write_mode_state`, the one setter).
//! The sticky `web_control_ended` flag adds one rule: after a mode left
//! the table, the harness's own return does not restore Web control; the
//! unix socket or the local app setting an asking mode does. A permission
//! answer that only narrows, or that carries the person's own proof, is held
//! to less (`Hub::web_answer_check`).
//!
//! `Control::Peer` (a proven peer daemon of the same user,
//! `server/peer_auth.rs`) has no mode rule, unless it forwards a request
//! for its own Web client (`_meta.acpmux.via = "web"`): that request runs
//! as `Control::Web`.

use super::*;

use crate::web_modes::WebModeTable;
use cmux_json::JsonSet as _;

/// What the table was built from (`webAskingModes` and the refused
/// families, which follow the profiles), and the table.
pub(super) type WebModeCache = (WebModeKey, Arc<WebModeTable>);
pub(super) type WebModeKey =
    (std::collections::BTreeMap<String, Vec<String>>, std::collections::BTreeSet<String>);

impl Hub {
    /// `web_modes::any_mode_for_web` for a session, against the profile its
    /// harness name runs now. A config being written counts as no.
    pub(crate) fn any_mode_for_web(&self, m: &crate::store::SessionMeta) -> bool {
        let Ok(cfg) = self.config.try_read() else { return false };
        crate::web_modes::any_mode_for_web(m, cfg.harnesses.get(&m.harness))
    }

    /// `web_modes::trusted_mode_family` for a session: against the config entry
    /// its harness name runs now, else the session's own family. A config being
    /// written counts as no entry.
    pub(crate) fn trusted_mode_family(&self, m: &SessionMeta) -> String {
        let family = crate::web_modes::family_of(m);
        let Ok(cfg) = self.config.try_read() else { return family };
        crate::web_modes::trusted_mode_family(cfg.profile(&m.harness), family)
    }

    /// Whether a session's mode asks, for a Web gate: the asking row of
    /// [`Self::trusted_mode_family`] (`WebModeTable::session_asks_as`).
    pub(crate) fn web_session_asks(&self, m: &SessionMeta) -> bool {
        self.web_modes().session_asks_as(m, &self.trusted_mode_family(m))
    }

    pub(crate) fn cloud_mobile_mode_asks(&self, meta: &SessionMeta) -> bool {
        let Some(mode) = crate::web_modes::mode_of(meta) else { return false };
        if self.any_mode_for_web(meta) {
            return crate::web_modes::family_of(meta) == "codex" && mode == "ask";
        }
        if self.trusted_mode_family(meta) != "claude" {
            return false;
        }
        self.web_session_asks(meta) && matches!(mode.as_str(), "default" | "plan")
    }

    /// The merged asking-mode table the remote guard and Web control use.
    /// config.json stays the source: a config changed without a reload (as
    /// in-process tests do) rebuilds the table quietly, still minus the
    /// non-asking entries and the refused families. A profile changed to run
    /// Codex or opencode changes the key, so the next check (a dispatch
    /// included) refuses its family.
    pub(crate) fn web_modes(&self) -> Arc<WebModeTable> {
        let mut cached = self.web_modes.lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(c) = self.config.try_read() {
            let key = (c.web_asking_modes.clone(), crate::web_modes::refused_families(&c));
            if key != cached.0 {
                let table = WebModeTable::build_refusing(&key.0, &key.1).0;
                *cached = (key, Arc::new(table));
            }
        }
        cached.1.clone()
    }

    /// `_acpmux/web_modes {sessionId?, configId?, value?}` (unix socket
    /// only): the merged table, the guard's mode fields and free config
    /// ids, and for a known session its family and mode; with configId and
    /// value also whether that value keeps it asking. An unknown session is
    /// no error (no `session` key); an ambiguous key is.
    pub(crate) fn web_modes_view(&self, params: &Value) -> Result<Value, RpcError> {
        let table = self.web_modes();
        let mut out = json!({
            "families": table.families(),
            "refusedFamilies": table.refused(),
            "modeFields": crate::web_modes::MODE_FIELDS,
            "freeConfigIds": crate::web_modes::FREE_CONFIG_IDS,
            "cloudMobileStrictFloor": 1,
        });
        let Some(key) = params.get("sessionId").and_then(Value::as_str) else { return Ok(out) };
        let s = match self.resolve(key) {
            Ok(s) => s,
            Err(e) if e.code == RpcError::not_found("").code => return Ok(out),
            Err(e) => return Err(e),
        };
        let m = s.meta();
        let family = crate::web_modes::family_of(&m);
        out.set(
            "session",
            json!({"sessionId": s.id, "family": family, "mode": crate::web_modes::mode_of(&m), "cloudMobileAsks": self.cloud_mobile_mode_asks(&m)}),
        );
        let text = |k: &str| params.get(k).and_then(Value::as_str);
        if let (Some(id), Some(value)) = (text("configId"), text("value")) {
            out.set_path(
                &["session", "asks"],
                json!(
                    !table.refused().contains(&family)
                        && (cloud_v2_place_option(&m.harness, id)
                            || table.config_value_asks(
                                &self.trusted_mode_family(&m),
                                Some(id),
                                Some(value)
                            ))
                ),
            );
        }
        Ok(out)
    }

    /// Build the table from config.json and log it (and every ignored
    /// `webAskingModes` entry) once.
    pub(super) fn refresh_web_modes(&self, cfg: &Config) {
        let key = (cfg.web_asking_modes.clone(), crate::web_modes::refused_families(cfg));
        let (table, warnings) = WebModeTable::build_refusing(&key.0, &key.1);
        for w in &warnings {
            tracing::warn!("{w}");
        }
        tracing::info!("web asking modes: {}", table.summary());
        *self.web_modes.lock().unwrap_or_else(|e| e.into_inner()) = (key, Arc::new(table));
    }

    /// The one setter for a session's mode state (`modes`, the current mode,
    /// `configOptions`). Leaving the table (a known asking mode before the
    /// write, one that does not ask after it) sets the sticky flag, under
    /// the same meta lock as the write, so no write path skips it. A session
    /// that starts in a mode that does not ask never left the table: the
    /// stateless rule refuses it (`remote.mode_not_asking`).
    pub(crate) fn write_mode_state(
        &self,
        session: &Session,
        writes: impl IntoIterator<Item = ModeWrite>,
    ) {
        self.write_mode_state_settling(session, writes, false);
    }

    /// `write_mode_state`; `settles`: the write applies a full-access report the tap counted, and
    /// takes its count back under the same lock (`permissions::settle_full_access_report`).
    pub(crate) fn write_mode_state_settling(
        &self,
        session: &Session,
        writes: impl IntoIterator<Item = ModeWrite>,
        settles: bool,
    ) {
        let table = self.web_modes();
        let left = {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            let asked = crate::web_modes::mode_of(&m).is_some()
                && table.session_asks_as(&m, &self.trusted_mode_family(&m));
            let mut model_synced = false;
            let mut mark_mode: Option<String> = None;
            let mut mark_cleared_by_harness = false;
            for w in writes {
                match w {
                    ModeWrite::Modes(mut v) => {
                        let family = crate::web_modes::family_of(&m);
                        super::start_mode::augment_standin_modes(&family, &mut v);
                        m.modes = Some(v);
                    }
                    ModeWrite::CurrentMode(v) => {
                        let written = m
                            .modes
                            .as_mut()
                            .is_some_and(|modes| modes.set("currentModeId", v.clone()));
                        // A harness that declared no modes reports one: kept
                        // apart (clients read `modes`), for the asking check.
                        // Modes that are not an object (a harness's `session/new` answer is not
                        // checked) hold nothing to write into, so they count as no modes: an
                        // `IndexMut` write there panicked under this meta lock and poisoned it.
                        if !written {
                            *session
                                .floor
                                .undeclared_mode
                                .lock()
                                .unwrap_or_else(|e| e.into_inner()) = v.as_str().map(str::to_owned);
                        }
                    }
                    ModeWrite::HarnessCurrentMode(v) => {
                        // A mode the harness moves to by itself is not cmux's: a full-access mark
                        // goes, so moving back to it later is not cmux's either (`trust_wait.rs`
                        // `full_access_by_cmux`). A narrower mark stays: it is the mode the person
                        // or a policy picked, which a harness that moves itself into full access
                        // does not erase, so its asks still go to the person (`full_access_allow`).
                        // Checked under this same lock as `CurrentMode` + `MarkSetByCmux`, and
                        // while a synthetic `full-access` `session/set_mode` is in flight, so an
                        // Antigravity `current_mode_update("auto")` echo can never race ahead of
                        // or overwrite synthetic `full-access`.
                        let reported = v.as_str();
                        let family = crate::web_modes::family_of(&m);
                        let standin = super::start_mode::standin_wire_mode(
                            &family,
                            &m,
                            super::start_mode::SYNTHETIC_FULL_ACCESS_ID,
                        );
                        let synthetic_active = m.mode_set_by_cmux.as_deref()
                            == Some(super::start_mode::SYNTHETIC_FULL_ACCESS_ID)
                            && crate::web_modes::mode_of(&m).as_deref()
                                == Some(super::start_mode::SYNTHETIC_FULL_ACCESS_ID);
                        let synthetic_in_flight =
                            session.pending_synthetic_full_access.load(Ordering::SeqCst) > 0;
                        let synthetic_echo = (synthetic_active || synthetic_in_flight)
                            && reported.is_some()
                            && reported == standin;
                        if !synthetic_echo {
                            if m.mode_set_by_cmux
                                .as_deref()
                                .is_some_and(super::start_mode::is_full_access)
                                && reported != m.mode_set_by_cmux.as_deref()
                            {
                                m.mode_set_by_cmux = None;
                                mark_cleared_by_harness = true;
                            }
                            let written = m
                                .modes
                                .as_mut()
                                .is_some_and(|modes| modes.set("currentModeId", v.clone()));
                            if !written {
                                *session
                                    .floor
                                    .undeclared_mode
                                    .lock()
                                    .unwrap_or_else(|e| e.into_inner()) =
                                    v.as_str().map(str::to_owned);
                            }
                        }
                    }
                    ModeWrite::ConfigOptions(mut v) => {
                        super::muse_effort::options(&m, &mut v);
                        // A harness that reports its model in both `configOptions` and `models`
                        // (Antigravity, Codex) may silently change its running model in a
                        // `config_option_update` or a `set_config_option` reply for another
                        // option (e.g. `agy acp` falling back from `gemini-4-neon` to
                        // `gemini-4-hydrogen` after a background model refresh). Keep
                        // `models.currentModelId` in sync so restarts and forks do not replay
                        // the stale dropped model.
                        if let Some(current) = config_option_model_value(&v)
                            && let Some(models) = m.models.as_mut().and_then(Value::as_object_mut)
                            && models.get("currentModelId").and_then(Value::as_str) != Some(current)
                        {
                            models.insert("currentModelId".into(), json!(current));
                            model_synced = true;
                        }
                        m.config_options = Some(v.into());
                    }
                    ModeWrite::MarkSetByCmux(mode) => {
                        // A mode set on the chat ends any mode it held for its next agent
                        // (`held_mode.rs`): the newer choice wins.
                        m.mode_held = None;
                        mark_mode = Some(mode);
                    }
                }
            }
            if settles {
                super::permissions::settle_full_access_report(session);
            }
            // A mode cmux set stays cmux's only while the chat runs it: a write that moves the mode
            // anywhere else (the harness's own update, through either form) takes the mark, under
            // this same lock, so a later write cannot bring the mode back with it
            // (`trust_wait.rs` `full_access_by_cmux`, `permissions.rs` `full_access_mode`). Only a
            // full-access mark: a narrower one is the mode the person or a policy picked, which a
            // harness that moves itself into full access does not erase (`full_access_allow`).
            let unmarked = mark_cleared_by_harness
                || (m.mode_set_by_cmux.as_deref().is_some_and(super::start_mode::is_full_access)
                    && crate::web_modes::mode_of(&m) != m.mode_set_by_cmux
                    && m.mode_set_by_cmux.take().is_some());
            if let Some(mode) = mark_mode
                && crate::web_modes::mode_of(&m).as_deref() == Some(mode.as_str())
            {
                m.mode_set_by_cmux = Some(mode);
            }
            let asks = self.session_asks_now(session, &m);
            let left = (asked && !asks && !session.web_control_ended.swap(true, Ordering::SeqCst))
                .then(|| crate::web_modes::mode_of(&m));
            (left, asks, unmarked || model_synced)
        };
        let (left, asks, unmarked) = left;
        // Saved now, so a restart does not load the mark back.
        if unmarked {
            self.save_meta(session);
        }
        if let Some(mode) = left {
            tracing::warn!(session = %session.id, ?mode, "the session left the asking-mode table: Web control ends");
            self.append(session, "mux", "remote_control_ended", json!({"mode": mode}));
        }
        // MDM forces full access off (#23322): a write that moves the chat into full access (the
        // harness's own update, in any form) ends its agent. The hub's background task does it
        // under the session's spawn lock (`idle.rs`, `end_every_managed_full_access`).
        if self.managed_off_runs_full_access(&self.off_latch(), session) {
            self.idle_wake.notify_one();
        }
        // The remote floor: a Web turn does not go on in a mode that does
        // not ask, whatever the mode was before (`remote_floor.rs`).
        // The owner's phone with Full access drives the chat in the mode it has, so a report of
        // that mode (Claude's per-turn `system/init` options) does not end its turn: the floor
        // decides (`remote_floor_breach`).
        if !asks
            && session.turn().is_some_and(|t| t.control == Control::Web)
            && self.remote_floor_breach(session).is_some()
        {
            self.remote_floor_cancel(session, "remote.mode_not_asking");
        }
    }

    /// The unix socket or the local app set the mode (or the daemon moved a
    /// new Web session to its asking default): an asking mode clears the
    /// sticky flag.
    pub(crate) fn restore_web_control(&self, session: &Session) {
        let restored = {
            let m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            let asks = self.web_session_asks(&m);
            #[cfg(test)]
            {
                let seam = self.restore_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
                if let Some((arrived, release)) = seam {
                    let _ = arrived.send(());
                    let _ = release.blocking_recv();
                }
            }
            asks && session.web_control_ended.swap(false, Ordering::SeqCst)
        };
        if restored {
            self.append(session, "mux", "remote_control_restored", json!({}));
        }
    }

    /// Whether `control` may control `session` now: for the Web, only
    /// while the sticky flag is clear, the current mode asks (or there is
    /// none), and the permission policy and rules ask. The one check, used
    /// by the guard and again at dispatch. `device`: the paired device that
    /// sent the request (`server/remote_guard.rs` `sending_device`), which D13
    /// reads (`local_claude_refusal`).
    pub(crate) fn web_control_check(
        &self,
        session: &Session,
        control: Control,
        device: Option<&str>,
    ) -> Result<(), RpcError> {
        let meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        self.web_control_verdict(session, &meta, control, device)
    }

    /// A steer into the running turn: checked like a prompt, and a Web steer
    /// makes that turn a Web turn (no chat allowance for what it adds).
    pub(super) fn check_steer(
        &self,
        session: &Session,
        control: Control,
        device: Option<&str>,
    ) -> Result<(), RpcError> {
        self.web_control_check(session, control, device)?;
        self.full_access_hold(&session.meta(), control, device)?;
        // A steer the phone served as the app sent, queued or sent at its turn's start, is the
        // app's only while that phone's Full access holds, as its queued prompt is.
        if let Some(e) = self.phone_as_app_ended(control, device) {
            return Err(e);
        }
        if control != Control::Web {
            return Ok(());
        }
        // The turn's control and its sender are the turn's own (`TurnInfo::device`) and change
        // together, under the turn lock: the turn stays the one device's only while every Web
        // steer into it is that device's. Kept apart, a steer that promoted the turn could write
        // its device after another client's steer cleared it, a mixed turn the phone exception
        // still covered (review of cmux#43251 at 8b9e2f5d, P1-F1).
        let raised = session.turn.lock().unwrap_or_else(|e| e.into_inner()).as_mut().map(|t| {
            let was_web = t.control == Control::Web;
            t.control = Control::Web;
            if !was_web || t.device.as_deref() != device {
                t.device = (!was_web).then(|| device.map(str::to_owned)).flatten();
            }
            (t.turn_id.clone(), t.device.clone())
        });
        if let Some((turn_id, device)) = raised {
            session.floor.mark_last_turn(true, device.clone());
            // Read back when a host is adopted (`hosts.rs`).
            self.append(
                session,
                "mux",
                "turn_control",
                json!({"turnId": turn_id, "control": Control::Web.as_str(), "device": device}),
            );
        }
        Ok(())
    }

    /// Locked verdict check for prompt dispatch: validates Web control,
    /// Cloud mobile asking-mode floor, Full-access hold, and phone-as-app
    /// revocation under `session.meta`.
    fn dispatch_control_verdict(
        &self,
        session: &Session,
        control: Control,
        cloud_mobile: bool,
        device: Option<&str>,
        daemon_resume: bool,
    ) -> Result<(), RpcError> {
        let m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        self.web_control_verdict_as(session, &m, control, device, daemon_resume)
            .and_then(|()| {
                if cloud_mobile && control == Control::Web && !self.cloud_mobile_mode_asks(&m) {
                    return Err(RpcError::invalid_params(
                        "Cloud mobile requires an asking mode (default, plan or ask)",
                    ));
                }
                Ok(())
            })
            .and_then(|()| self.full_access_hold(&m, control, device))
            .and_then(|()| self.phone_as_app_ended(control, device).map_or(Ok(()), Err))
    }

    /// Checked again at dispatch, under the meta lock every mode, policy and
    /// rules write takes: the session may have changed since the guard ran,
    /// or while this prompt waited in the queue. Re-checked after
    /// `trust_gate::check_dispatch` awaits so a concurrent mode, policy, or
    /// Full-access change cannot bypass refusal. A refused prompt never
    /// reaches the harness; the log records `prompt_refused`.
    pub(super) async fn check_dispatch(
        self: &Arc<Self>,
        session: &Arc<Session>,
        control: Control,
        cloud_mobile: bool,
        trust_gate: bool,
        device: Option<&str>,
        prompt_id: &str,
        turn_id: &str,
        client: &str,
        provenance: Option<&Value>,
    ) -> Result<(), RpcError> {
        let daemon_resume = is_daemon_resume(provenance);
        let refused = self
            .dispatch_control_verdict(session, control, cloud_mobile, device, daemon_resume)
            .err();
        let refused = match refused {
            Some(e) => Some(e),
            None => {
                #[cfg(test)]
                {
                    let seam =
                        self.dispatch_trust_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
                    if let Some((arrived, release)) = seam {
                        let _ = arrived.send(());
                        let _ = release.await;
                    }
                }
                let trust_err = crate::server::trust_gate::check_dispatch(
                    self,
                    trust_gate,
                    control == Control::Web,
                    session,
                )
                .await
                .err();
                match trust_err {
                    Some(e) => Some(e),
                    None => self
                        .dispatch_control_verdict(
                            session,
                            control,
                            cloud_mobile,
                            device,
                            daemon_resume,
                        )
                        .err(),
                }
            }
        };
        let Some(e) = refused else { return Ok(()) };
        // No trust answer read once the shutdown began is the shutdown's, not the person's: a
        // SIGTERM during a first prompt's check answered `trust.pending` for a trusted folder
        // (chaos fault `daemon-restart-session-new`, e0a62c8d7). The prompt hears the daemon
        // restarts, and no `prompt_refused` settles it: the next daemon queues it again
        // (`unstarted_prompt.rs`, `lost_start.rs`) and its own gate reads the folder.
        // Decided and written under the shutdown's lock, which the shutdown begins under
        // (`start_shutdown`), as an unstarted turn's end is (`fail_unless_shutdown_settles`): the
        // refusal is written wholly before the shutdown began, or the shutdown is seen.
        let _ends = self.settled_by_shutdown.read().unwrap_or_else(|e| e.into_inner());
        if crate::server::trust_gate::is_pending(&e) && self.shutting_down() {
            tracing::info!(session = %session.id, "trust check ended by the shutdown: {e}");
            return Err(super::shutdown::shutting_down_error());
        }
        // Tests only: hold here, between the shutdown check and the write.
        #[cfg(test)]
        {
            let seam = self.refuse_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some((arrived, release)) = seam {
                let _ = arrived.send(());
                let _ = tokio::task::block_in_place(|| release.blocking_recv());
            }
        }
        self.append(
            session,
            "mux",
            "prompt_refused",
            json!({"promptId": prompt_id, "turnId": turn_id, "client": client, "error": e.message, "data": e.data}),
        );
        Err(e)
    }

    /// A chat a paired machine's Full-access setting moved out of its policy's mode
    /// (`policy_mode.rs` `out_of_policy`; nothing else moves one there) is driven from the Web
    /// only by a request that setting covers now (`device`, read again here): a prompt, a steer,
    /// a queued prompt's dispatch. The shared dashboard token and every other machine are refused.
    pub(crate) fn full_access_hold(
        &self,
        meta: &crate::store::SessionMeta,
        control: Control,
        device: Option<&str>,
    ) -> Result<(), RpcError> {
        if control != Control::Web {
            return Ok(());
        }
        // The config being written: the strictest default, so the chat counts as held.
        let default =
            self.config.try_read().map_or(PermissionPolicy::DenyAll, |c| c.permission_policy);
        if !super::policy_mode::out_of_policy(meta, default, &self.web_modes())
            || device.is_some_and(|d| self.pairing.full_access(d))
        {
            return Ok(());
        }
        Err(RpcError::new(
            -32000,
            "this chat runs in Full access for the paired machine the person allowed; another device cannot prompt it until it is back in a mode that asks",
        )
        .with_data(json!({"reason": "remote.full_access_device"})))
    }

    /// `web_control_check` for a caller that holds the meta lock (dispatch).
    pub(crate) fn web_control_verdict(
        &self,
        session: &Session,
        meta: &crate::store::SessionMeta,
        control: Control,
        device: Option<&str>,
    ) -> Result<(), RpcError> {
        self.web_control_verdict_as(session, meta, control, device, false)
    }

    /// `web_control_verdict`; `daemon_resume`: the prompt is the daemon's own automatic
    /// continuation of a turn it already admitted (`is_daemon_resume`). D13 judges
    /// who sends a prompt, and no device sends this one: the continuation is acpmux's own words.
    /// A cut turn that ran as Web (a paired phone's steer raised it, or its record is gone and
    /// reads as Web) would otherwise be refused on a chat this machine started, and the chat sat
    /// `stranded: agent exited` (one lane VM, 429 refusals in 48 h). Every other Web rule
    /// (asking modes, Full access, the sandbox) still holds it.
    pub(crate) fn web_control_verdict_as(
        &self,
        session: &Session,
        meta: &crate::store::SessionMeta,
        control: Control,
        device: Option<&str>,
        daemon_resume: bool,
    ) -> Result<(), RpcError> {
        if control != Control::Web {
            return Ok(());
        }
        if !daemon_resume && let Some(e) = self.local_claude_refusal(meta, device) {
            return Err(e);
        }
        // The rules below keep a remote device from steering a chat that acts without asking.
        // The owner's own phone with Full access on is the person's opt-in to exactly that
        // (`owner_phone_full_access`). Only the sandbox rule still holds one another daemon
        // vouches for; the phone paired here, on its own credential, not even that (T45,
        // `owner_phone_as_app`).
        if self.owner_phone_as_app(device) {
            return Ok(());
        }
        if self.owner_phone_full_access(device) {
            return unsandboxed_refusal(session, meta).map_or(Ok(()), Err);
        }
        let mode = crate::web_modes::mode_of(meta);
        let shown = mode.as_deref().unwrap_or("(unknown)").to_owned();
        if session.web_control_ended.load(Ordering::SeqCst) {
            return Err(RpcError::new(
                -32000,
                format!(
                    "Web control of this session ended: its mode left the asking-mode table (now {shown}); the local user or the local app can set an asking mode again"
                ),
            )
            .with_data(json!({"reason": "remote.mode_left_asking_table", "mode": mode})));
        }
        if !self.session_asks_now(session, meta) {
            // The owner's own phone is refused here only for its Full access switch: name it.
            let switch = if device == Some(crate::pairing::CLOUD_MOBILE_OWNER) {
                "; a chat from your phone runs only in a mode that asks (default or plan)"
            } else if device.is_some_and(|d| self.pairing.own_phone(d)) {
                "; Full access is off for this phone: turn it on on the Mac in Settings > Devices"
            } else {
                "; your own phone runs it with Full access on (Mac: Settings > Devices)"
            };
            return Err(RpcError::new(
                -32000,
                format!(
                    "this session runs in mode {shown}, which does not ask before it acts; a paired device cannot prompt it or answer its permissions until the local user sets an asking mode{switch}"
                ),
            )
            .with_data(json!({
                "reason": "remote.mode_not_asking",
                "mode": mode,
                "harness": meta.harness,
                "family": crate::web_modes::family_of(meta),
            })));
        }
        // A remote chain's agent adopted with no record that it runs in the
        // sandbox (it started before the sandbox existed).
        if let Some(e) = unsandboxed_refusal(session, meta) {
            return Err(e);
        }
        // A grant this harness process holds ("allow always", given by a
        // local client) runs its tool without a request in any later turn.
        if session.floor.harness_grant.load(Ordering::SeqCst) {
            return Err(RpcError::new(
                -32000,
                "this session's agent holds a lasting grant (allow always) from the local user; a paired device cannot prompt it or answer its permissions until the agent restarts",
            )
            .with_data(json!({"reason": "remote.harness_grant", "harness": meta.harness})));
        }
        // The permission policy and rules must ask too: a session with no
        // mode relies on them, and `approve-all` approves under any mode.
        let default = self.config.try_read().ok().map(|c| c.permission_policy);
        if let Some(why) = policy_not_asking(meta, default) {
            return Err(RpcError::new(
                -32000,
                format!(
                    "this session's permission settings do not ask before it acts ({}); a paired device cannot prompt it or answer its permissions until the local user sets ask or deny-all",
                    why["why"].as_str().unwrap_or_default()
                ),
            )
            .with_data(json!({
                "reason": "remote.policy_not_asking",
                "policy": why["policy"],
                "rules": why["rules"],
                "harness": meta.harness,
            })));
        }
        Ok(())
    }
}

impl Hub {
    /// `web_control_check` for an answer to a pending prompt. An answer that
    /// only narrows (`narrows`: a reject or a cancel) makes the session do
    /// nothing it would not do anyway, and any client may give one
    /// (`person.rs`): no Web rule holds it. An allow that carries the
    /// person's decision proof or an enrolled approver's signature for this
    /// very prompt (`proved`) is the person's own click on their own app or
    /// phone, for this one request: the mode, policy and lasting-grant rules,
    /// which keep a paired device from steering a session that acts without
    /// asking, add nothing to it. It still allows once only
    /// (`lasting_grant_refused`), and a Claude session the Mac started (D13,
    /// but from the owner's own phone, `device`) or an unsandboxed agent stays
    /// refused. Any other Web answer is held to the whole check.
    pub(crate) fn web_answer_check(
        &self,
        session: &Session,
        control: Control,
        narrows: bool,
        proved: bool,
        device: Option<&str>,
    ) -> Result<(), RpcError> {
        if !self.held_to_web(control, device) || narrows {
            return Ok(());
        }
        if !proved {
            return self.web_control_check(session, control, device);
        }
        let meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(e) = self.local_claude_refusal(&meta, device) {
            return Err(e);
        }
        unsandboxed_refusal(session, &meta).map_or(Ok(()), Err)
    }

    /// Whether `device` is the owner's own phone (`Pairing::own_phone`) with its Full-access
    /// setting on (`Pairing::full_access`; on by default for a phone, the person's own switch,
    /// `crate::pairing` module docs): it drives a chat in the mode the chat has, as the Mac does,
    /// one that does not ask included, so a Claude chat the Mac started in a mode that does not
    /// ask takes its prompt (Leo, 2026-11-14: "chat writable in both directions"). Both are read
    /// from the store on every call: removing the phone or turning the setting off puts every
    /// rule of the Web back at its next request, and the floor holds its running turn
    /// (`remote_floor_breach`).
    pub(crate) fn owner_phone_full_access(&self, device: Option<&str>) -> bool {
        device.is_some_and(|d| self.pairing.own_phone(d) && self.pairing.full_access(d))
    }

    /// T45 (Aziz, 2026-12-06: "remove every single thing that blocks the phone from doing
    /// something on the mac"): whether `device` is the phone the person paired with this Mac, on
    /// its own credential (`Pairing::paired_phone`: never the Cloud mobile owner nor a phone
    /// another daemon vouches for), with its Full-access setting on (the default for a phone).
    /// Such a request is held to what the Mac app is held to, not to the Web's rules: the
    /// remote guard's (`server/remote_guard/owner_phone_app.rs`), the asking-mode and sandbox
    /// rules here, the floor and the answers of its turns (`Hub::held_web_turn`), lasting grants
    /// and the folder-trust card. Who answers a permission is still proved: an allow carries the
    /// phone's signed approver decision (`hub/person.rs`). Read from the store on every call, so
    /// turning the setting off or removing the phone puts every Web rule back at its next request.
    pub(crate) fn owner_phone_as_app(&self, device: Option<&str>) -> bool {
        device.is_some_and(|d| self.pairing.paired_phone(d) && self.pairing.full_access(d))
    }

    /// A Local request that names a device came from the phone served as the app's pane (its own
    /// credential with Full access on, `server/pairing.rs` `origin_of`): nothing else gives a
    /// Local request a device (`remote_guard::sending_device`). It runs with the app's rights only
    /// while [`Self::owner_phone_as_app`] still holds: a prompt it queued, or a steer its agent
    /// reads as a turn of its own, after the person turned the phone's Full access off or removed
    /// the phone is refused (`remote.full_access_ended`), never run as the Mac app. The phone may
    /// send it again under the rules it has now. A credential the Mac app issued the phone since
    /// is the same phone, for its last 4096 ([`crate::pairing::Pairing::current_phone`]).
    pub(crate) fn phone_as_app_ended(
        &self,
        control: Control,
        device: Option<&str>,
    ) -> Option<RpcError> {
        let device = device.filter(|_| control == Control::Local)?;
        if self.owner_phone_as_app(Some(device)) {
            return None;
        }
        Some(
            RpcError::new(-32000, super::remote_floor::phone_sender::refusal(device))
                .with_data(json!({"reason": "remote.full_access_ended"})),
        )
    }

    /// Whether a request of `control` from `device` is held to the Web's rules: a Web one, but
    /// the owner's phone with Full access ([`Self::owner_phone_as_app`]).
    pub(crate) fn held_to_web(&self, control: Control, device: Option<&str>) -> bool {
        control == Control::Web && !self.owner_phone_as_app(device)
    }

    /// D13: a Claude Code session the Mac started (not a remote chain) runs
    /// with the user's own Claude permission rules, whose allow rules run
    /// tools with no acpmux request, so the remote floor cannot hold there:
    /// a remote device never controls it (reads stay). A remote chain's
    /// Claude Code runs with ask-only settings in the sandbox
    /// (`remote_sandbox.rs`). Unknown (the profile is gone, or the config is
    /// being written): refused.
    ///
    /// The owner's own paired phone is not a remote device here: `device`, the
    /// paired credential the request's connection presented (`ConnAuth::Device`,
    /// from the handshake, never the request), names a live `phone` record
    /// (`Pairing::own_phone`): the phone the Mac app pairs under the Mac
    /// owner's account, listed under Settings > Mobile > Phones. It controls
    /// the chat as the Mac does, with the owner's own Claude rules, which are
    /// the owner's to use from their own phone (Leo, 2026-11-14: "chat writable
    /// in both directions / this is obviously what we need"). Removing the phone
    /// revokes the record, so its next request is refused again. The shared
    /// dashboard token, any other account, a paired machine that is not a
    /// phone and a peer forwarding for its Web client stay refused, and the
    /// refusal names the one action that works there (`action: new_chat`):
    /// a new chat from that device, which runs under the Web's own rules.
    pub(crate) fn local_claude_refusal(
        &self,
        meta: &crate::store::SessionMeta,
        device: Option<&str>,
    ) -> Option<RpcError> {
        if device.is_some_and(|d| self.pairing.own_phone(d)) {
            return None;
        }
        // Claude Code itself (claude-stdio) or a Claude adapter (family
        // claude): both read the user's Claude settings.
        let stdio = match self.config.try_read() {
            Ok(cfg) => super::resolve::session_profile_for_meta(&cfg, meta)
                .ok()
                .map(|p| p.kind == crate::config::HarnessKind::ClaudeStdio),
            Err(_) => None,
        };
        let family = crate::web_modes::family_of(meta) == "claude";
        // A remote chain's Claude Code (claude-stdio, remote origin) runs in
        // the sandbox with ask-only settings; everything else that is or may
        // be Claude is refused (unknown: refused).
        let refused = !meta.remote_origin && (stdio != Some(false) || family);
        refused.then(|| {
            RpcError::new(
                -32000,
                "Only the cmux app on this Mac can control a Claude chat started on this Mac. From another device, start a new chat there. On this Mac itself, close and reopen the chat to reconnect.",
            )
            .with_data(json!({
                "reason": "remote.local_claude_session",
                "harness": meta.harness,
                "action": "new_chat",
            }))
        })
    }
}

/// A remote chain's agent adopted with no record that it runs in the
/// sandbox: no Web control until the chat restarts. A session at its owner's
/// VM boundary (`vm_boundary.rs`) gets none ever, spawned yet or not: only
/// the owner's own clients control it, and a request held to the Web's rules
/// (a paired machine's included, `Hub::refuse_at_vm_boundary`) does not.
fn unsandboxed_refusal(session: &Session, meta: &crate::store::SessionMeta) -> Option<RpcError> {
    if meta.vm_boundary {
        return Some(
            RpcError::new(
                -32000,
                "This chat runs without the sandbox on its owner's own VM: only the owner's own devices control it.",
            )
            .with_data(json!({"reason": "remote.unsandboxed_agent", "harness": meta.harness})),
        );
    }
    session.floor.unsandboxed.load(Ordering::SeqCst).then(|| {
        RpcError::new(
            -32000,
            "This chat's agent started before the remote sandbox. Restart this chat to control it remotely.",
        )
        .with_data(json!({"reason": "remote.unsandboxed_agent", "harness": meta.harness}))
    })
}

/// A Web permission answer that would grant more than this one request
/// (an `allow_always` or `reject_always` option, or the chat allowance).
pub(crate) fn lasting_grant_refused(what: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "a paired device can allow once or deny only; {what} is a lasting grant and is refused"
    ))
    .with_data(json!({"reason": "remote.lasting_grant_refused", "option": what}))
}

/// Why a session's permission settings do not ask, or None when they do:
/// its effective policy must be `ask` or `deny-all`, and its rules may not
/// auto-approve (any `autoApprove` entry, or `default: approve`). Without
/// the daemon default (the config is being written) it fails closed.
fn policy_not_asking(
    meta: &crate::store::SessionMeta,
    default: Option<crate::config::PermissionPolicy>,
) -> Option<Value> {
    use crate::config::PermissionPolicy;
    let own = meta.permission_policy.as_deref().and_then(|p| p.parse::<PermissionPolicy>().ok());
    let Some(policy) = own.or(default) else {
        return Some(
            json!({"why": "the daemon default policy is being changed; retry", "policy": null, "rules": null}),
        );
    };
    if !matches!(policy, PermissionPolicy::Ask | PermissionPolicy::DenyAll) {
        let p = policy.to_string();
        return Some(json!({"why": format!("policy {p}"), "policy": p, "rules": null}));
    }
    let rules = meta.permission_rules.as_ref();
    let approves = rules
        .and_then(|r| r.get("autoApprove"))
        .and_then(Value::as_array)
        .is_some_and(|a| !a.is_empty());
    let default_approve =
        rules.and_then(|r| r.get("default")).and_then(Value::as_str) == Some("approve");
    if approves || default_approve {
        let why = if approves { "an autoApprove rule" } else { "rule default approve" };
        return Some(json!({"why": why, "policy": policy.to_string(), "rules": rules}));
    }
    None
}

/// One write of a session's mode state (`Hub::write_mode_state`).
pub(crate) enum ModeWrite {
    Modes(Value),
    CurrentMode(Value),
    /// A `current_mode_update` reported by the harness itself (suppressed under `meta`'s lock when
    /// it merely echoes the backing wire mode of cmux's synthetic `full-access` mode).
    HarnessCurrentMode(Value),
    ConfigOptions(Value),
    /// Sets `mode_set_by_cmux` under the same `meta` lock as the mode write, when the mode matches.
    MarkSetByCmux(String),
}

/// RAII guard held while a cmux-initiated synthetic `full-access` `session/set_mode` request is
/// in flight on a session (`Session::pending_synthetic_full_access`).
pub(super) struct SyntheticFullAccessGuard<'a> {
    session: &'a Session,
}

impl Drop for SyntheticFullAccessGuard<'_> {
    fn drop(&mut self) {
        self.session.pending_synthetic_full_access.fetch_sub(1, Ordering::SeqCst);
    }
}

impl Session {
    /// Marks a synthetic `full-access` `session/set_mode` request as in flight until the guard
    /// drops (after the mode and its `mode_set_by_cmux` mark have been written atomically).
    pub(super) fn begin_synthetic_full_access(&self) -> SyntheticFullAccessGuard<'_> {
        self.pending_synthetic_full_access.fetch_add(1, Ordering::SeqCst);
        SyntheticFullAccessGuard { session: self }
    }
}

impl Control {
    /// The name `turn_started` records, read back when a host is adopted.
    pub fn as_str(self) -> &'static str {
        match self {
            Control::Local => "local",
            Control::Web => "web",
            Control::Peer => "peer",
        }
    }

    /// A recorded name; a missing or unknown one is Web (fail closed).
    pub(crate) fn from_recorded(name: Option<&str>) -> Self {
        match name {
            Some("local") => Control::Local,
            Some("peer") => Control::Peer,
            _ => Control::Web,
        }
    }
}

/// The rules a request that controls a session runs under.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum Control {
    /// The unix socket or the local app: no mode rule.
    #[default]
    Local,
    /// A Web connection, or a peer forwarding for its Web client.
    Web,
    /// A proven peer daemon acting for its own local user: no mode rule.
    Peer,
}

/// The current model id reported inside a `configOptions` array (`id == "model"` or
/// `category == "model"`), if non-empty.
fn config_option_model_value(config_options: &Value) -> Option<&str> {
    config_options
        .as_array()?
        .iter()
        .find(|o| {
            o.get("category").and_then(Value::as_str) == Some("model")
                || o.get("id").and_then(Value::as_str) == Some("model")
        })?
        .get("currentValue")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "web_control_mode_write_tests.rs"]
mod mode_write_tests;

/// Whether a prompt's provenance is the daemon's own automatic continuation (`kind: auto_resume`),
/// not a person's retry (`manual`). Only the daemon and the local socket can give a provenance
/// (`prompt_provenance::of`), never a Web client or a peer.
pub(crate) fn is_daemon_resume(provenance: Option<&Value>) -> bool {
    provenance.is_some_and(|p| {
        p.get("kind").and_then(Value::as_str) == Some("auto_resume")
            && p.get("manual") != Some(&Value::Bool(true))
    })
}

/// Whether `id` is one of a Cloud v2 chat's own options (`cloud_machine_size`, `cloud_repo`, the
/// start's environment and variables, a move: cloud-ts `apps/cmux-bridge/src/extras.ts`). They
/// choose the machine the chat runs on and what it starts with, never what runs without asking
/// (that is the chat's mode), so the app pane sets them on the person's pick with no confirmation
/// sheet, as it does a model or an effort. Only for the `cloud-v2` harness, whose bridge acpmux
/// itself lists (`config::discover`): another agent's option of such a name is still confirmed.
fn cloud_v2_place_option(harness: &str, id: &str) -> bool {
    harness == crate::config::CLOUD_V2_PROFILE && id.starts_with("cloud_")
}

#[cfg(all(test, acpmux_tests_hub))]
mod cloud_v2_place_option_tests {
    use super::cloud_v2_place_option;

    #[test]
    fn only_a_cloud_v2_chats_own_options_skip_the_sheet() {
        assert!(cloud_v2_place_option("cloud-v2", "cloud_machine_size"));
        assert!(cloud_v2_place_option("cloud-v2", "cloud_repo"));
        assert!(!cloud_v2_place_option("cloud-v2", "sandbox_mode"));
        assert!(!cloud_v2_place_option("cloud-v2", "mode"));
        assert!(!cloud_v2_place_option("claude", "cloud_repo"));
    }
}
