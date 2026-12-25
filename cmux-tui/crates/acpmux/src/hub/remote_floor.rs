//! Part of `Hub`; see `hub/mod.rs`. The remote approval floor
//! (decisions.md REMOTE-CHIEF, REMOTE-FLOOR-ENFORCEMENT): a turn a remote
//! device started (`Control::Web`) never runs below it, whatever changed
//! after the remote guard and the dispatch check let it start. The
//! permission step (`handle_permission_for`) is the fail-closed base:
//!
//! - In a Web turn nothing approves itself. A policy or a rule that would
//!   approve (set during the turn, by any client) makes the request ask; a
//!   deny still denies. The chat allowance never applies (`permissions.rs`).
//! - When the session's mode stops asking during a Web turn (the harness
//!   moved itself, also from no declared mode, or any client set it), the
//!   turn is cancelled and every later permission request in it is
//!   cancelled, never shown: a harness in a mode that does not ask runs
//!   tools without a request. A prompt not yet sent is not sent.
//! - An ACP file read (`fs/read_text_file`) outside the session's folder
//!   asks, naming the resolved path; the read then opens that very file
//!   (checked on the open descriptor). A file that is not a regular file or
//!   has other hard links, and a folder that is the home directory or above
//!   it, count as outside. An ACP write never goes through a symlink, its
//!   question names the resolved path, and it writes only that file.
//! - Between turns, a session whose last turn was a Web turn is held to the
//!   floor too (an agent's background request), until a local turn starts.
//!   Both marks are read back when a host is adopted (`hosts.rs`).
//! - A turn the phone the person paired here drives with its Full access on is held to none of
//!   this, as a turn from the Mac app is not (`Hub::held_web_turn`, T45); turned off, or the
//!   phone removed, the floor holds its turn at its next tool.
//!
//! Not covered here: approvals a harness keeps inside its own process
//! (its settings' allow rules). A grant a client gave this process ("allow
//! always") ends Web control (`web_control.rs`).

use super::*;

/// Who sent a Local run acpmux keeps to run later, as its records keep it.
#[path = "phone_sender.rs"]
pub(super) mod phone_sender;
/// A phone's pending work once its Full access ended.
#[path = "phone_sweep.rs"]
pub(super) mod phone_sweep;

/// The remote floor's marks on a session.
#[derive(Default)]
pub(crate) struct FloorState {
    /// The last turn was a Web turn: an agent request between turns is
    /// held to the floor.
    pub(super) last_turn_web: AtomicBool,
    /// The paired device that drove the last Web turn (`TurnInfo::device`, set and narrowed
    /// beside `last_turn_web`), read between turns: the owner's phone with Full access keeps the
    /// chat's mode for its agent's background work too (a helper the turn started that runs on
    /// after it), as it does inside the turn (`Hub::remote_floor_breach`). None for a Local turn
    /// and a Web turn more than one client touched; logged with the turn (`turn_started`,
    /// `turn_control` `device`), so a restart reads it back (`hosts.rs`). Leo,
    /// 2026-11-21, after his phone's prompt to a bypass chat refused every helper's tool call:
    /// "i did not mean to pause you. it must be a bug?"
    pub(super) last_turn_device: crate::fast_mutex::FastMutex<Option<String>>,
    /// The active Web turn was started by the native Cloud mobile relay.
    /// Unlike an ordinary Web client, it may not use Codex's any-mode bridge.
    pub(super) cloud_mobile_turn: AtomicBool,
    /// The Web turn the floor cancelled: every later request in it is
    /// cancelled, also after a local restore of an asking mode.
    pub(super) floor_cancelled_turn: crate::fast_mutex::FastMutex<Option<String>>,
    /// A mode the harness reported while it declared no modes; the asking
    /// check reads it. Cleared when the agent exits.
    pub(super) undeclared_mode: crate::fast_mutex::FastMutex<Option<String>>,
    /// Under MDM's off, the log of the host a restart left was read back and found no full
    /// access: what this daemon keeps of it is complete from then on (`full_access_bound.rs`).
    pub(super) left_host_read: AtomicBool,
    /// Values a `set_config_option` took whose answer carried no options: the agent runs them,
    /// though the chat's options do not say so. Read by the full-access bound
    /// (`FullAccessView::of_session`); a later answer that reports an option's value replaces it,
    /// and they go when the agent exits or ends (reviews 60 and 61 of #23322).
    pub(super) asked_options: crate::fast_mutex::FastMutex<Vec<Value>>,
    /// Under MDM's off, the end of this session's agent failed and its host may still run: every
    /// check counts it as full access until the end succeeds or a new host starts (review 51 of
    /// #23322).
    pub(super) full_access_end_pending: AtomicBool,
    /// A host a restart left answered that it cannot speak to this build
    /// (`Attached::Incompatible`): its replay is never read, so what it moved to while no daemon
    /// was attached is unknown. Under MDM's off every check counts it as full access until its
    /// host is proven gone or a new host starts (#26337).
    pub(super) unjudged_host: AtomicBool,
    /// Full-access mode or option reports of the session's own harness that the tap logged and
    /// the inbound loop has not applied yet (`session_tap`, `on_update`). The full-access bound
    /// counts them at once (`FullAccessView::of_session`), so `child_for` never hands out an
    /// agent whose report waits in the queue (review 69 of #23322). None are left once its agent
    /// is ended by MDM's off or a new host starts. Counted, taken back and read under the
    /// session's meta lock, beside the mode it reports (reviews 3 to 5 of #26052).
    pub(super) unapplied_full_access: AtomicU64,
    /// Which agents' taps count their reports in `unapplied_full_access`: each tap counts only
    /// while this is the epoch it was made in, and MDM's end of an agent moves it on, so a report
    /// the ended agent still sends is not counted for the agent after it (review 4 of #26052).
    /// Moved under the session's meta lock, where the tap reads it.
    pub(super) report_epoch: AtomicU64,
    /// The newest agent generation MDM's off ended (`end_managed_full_access`), set under the
    /// agent slot's lock. The inbound loop applies a mode or option report only from an agent
    /// newer than this: a report of an ended agent, however late, is never the next agent's (a
    /// new agent's generation is always newer). Generations only grow, so nothing is kept per
    /// agent and nothing expires (reviews 3, 5 and 6 of #26052).
    pub(super) retired_through: AtomicU64,
    /// `ChildAgent::generation` of the most recently installed child (0 before any install),
    /// updated under `session.child`'s lock by [`Session::set_child`]. Lets `Inbound::Exited` and
    /// `hold_at_exit` fence stale exits even after a replacement child detaches or when a
    /// warm-pooled replacement carries a lower global generation.
    pub(super) installed_child_generation: AtomicU64,
    /// The agent process holds a lasting grant a client gave it ("allow
    /// always"): Web control ends until the agent exits (`web_control.rs`).
    pub(super) harness_grant: AtomicBool,
    /// A remote chain's agent host was adopted with no record that it runs
    /// in the sandbox (it started before the sandbox existed): Web control
    /// ends until the agent exits (`remote_sandbox.rs`).
    pub(super) unsandboxed: AtomicBool,
    /// Its agent runs on a host an earlier daemon started, adopted when this one came up
    /// (`hold_adopted_turn`): what its model said before is in no counter here, so
    /// `last_model_at` 0 does not mean it never answered (`turn_retry.rs`). Cleared when this
    /// daemon starts a host for it (`new_host_here`).
    pub(super) adopted_host: AtomicBool,
    /// Continuations of its cut turns that the phone served as the app sent, waiting for their
    /// retry: woken once that phone's Full access ends (`phone_sweep.rs` `Hub::phone_wait`).
    phone_waits: crate::fast_mutex::FastMutex<Vec<phone_sweep::Wait>>,
}

impl FloorState {
    /// A host this daemon started runs the session's agent: a host this build could not speak
    /// to no longer counts (`unjudged_host`, #26337), and its agent is seen from its start
    /// (`adopted_host`).
    pub(super) fn new_host_here(&self) {
        self.unjudged_host.store(false, Ordering::SeqCst);
        self.adopted_host.store(false, Ordering::SeqCst);
    }

    /// Who drove the last turn: whether it was a Web turn and, for one, the one paired device
    /// that sent every Web prompt and steer in it (`TurnInfo::device`). The device goes with the
    /// mark, so a Local turn or another client's never leaves an earlier phone's behind.
    pub(super) fn mark_last_turn(&self, web: bool, device: Option<String>) {
        *self.last_turn_device.lock().unwrap_or_else(|e| e.into_inner()) = device.filter(|_| web);
        self.last_turn_web.store(web, Ordering::SeqCst);
    }

    /// The device `mark_last_turn` kept (between turns).
    pub(super) fn last_turn_device(&self) -> Option<String> {
        self.last_turn_device.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

impl Hub {
    /// The device a new turn records as its sender (`TurnInfo::device`): a Web turn's paired
    /// device, or the phone served as the app's pane (`server/pairing.rs` `origin_of`) that sent
    /// a Local one, so its Full access going off or its removal holds that turn as it holds the
    /// phone's Web turn (`hold_policies_again`, T45). Kept for a phone removed meanwhile: only
    /// such a phone gives a Local request a device (`Hub::phone_as_app_ended`), and a turn that
    /// dropped it would read as the Mac's own. None for any other turn.
    pub(super) fn turn_device(&self, control: Control, device: Option<&str>) -> Option<String> {
        device.filter(|_| matches!(control, Control::Web | Control::Local)).map(str::to_owned)
    }

    /// Why a turn past its dispatch check sends no prompt now, if it does not: a Web turn the
    /// floor fired for in the gap (a mode write), or whose machine's Full access ended since
    /// (`full_access_hold`); a Local one from the phone served as the app whose Full access ended
    /// or that was removed since (`Hub::phone_as_app_ended`), with that refusal. The phone's is
    /// logged as `prompt_refused` too, so its reason outlives a connection it lost meanwhile. After
    /// its prompt went out, the floor's cancel reaches the agent after the prompt.
    pub(super) fn floor_refusal(
        &self,
        session: &Session,
        control: Control,
        device: Option<&str>,
        prompt_id: &str,
        turn_id: &str,
    ) -> Option<RpcError> {
        let full_access_ended = || {
            let held = self.full_access_hold(&session.meta(), control, device).is_err();
            held.then_some("remote.full_access_device")
        };
        if control == Control::Web {
            let reason = self.remote_floor_breach(session).or_else(full_access_ended)?;
            let e = "the remote floor cancelled this turn before its prompt";
            return Some(RpcError::new(-32000, e).with_data(json!({"reason": reason})));
        }
        let e = self.phone_as_app_ended(control, device)?;
        let msg =
            json!({"promptId": prompt_id, "turnId": turn_id, "error": e.message, "data": e.data});
        self.append(session, "mux", "prompt_refused", msg);
        Some(e)
    }

    /// Whether `session`'s current turn was started or steered by a remote
    /// device. A turn adopted after a restart keeps its recorded control.
    pub(super) fn web_turn(session: &Session) -> bool {
        match session.turn() {
            Some(t) => t.control == Control::Web,
            None => session.floor.last_turn_web.load(Ordering::SeqCst),
        }
    }

    /// Whether `session`'s turn (or, between turns, its last one) is held to the floor's answers:
    /// a Web turn ([`Self::web_turn`]), but one the owner's phone with Full access drives
    /// ([`Hub::owner_phone_as_app`], T45). That turn is answered as a turn from the Mac app is:
    /// the chat's policy, rules, allowance, reviewer and full access answer what they would, and
    /// its reads and writes are the agent's own.
    pub(super) fn held_web_turn(&self, session: &Session) -> bool {
        Self::web_turn(session) && !self.owner_phone_as_app(Self::floor_device(session).as_deref())
    }

    /// Whether `session` runs a turn and that turn is held to no Web rule: a Local or Peer turn,
    /// or one the owner's phone with Full access drives ([`Hub::owner_phone_as_app`]).
    pub(super) fn turn_as_local(&self, session: &Session) -> bool {
        session.turn().is_some_and(|t| !self.held_to_web(t.control, t.device.as_deref()))
    }

    /// The control and device a family prompt, a retry or an answer between `a` and `b` runs
    /// under: Web when either one's turn (or last turn) is a Web one ([`Self::web_turn`]), so it
    /// never runs, or lets the receiver run, below the floor; Local else. Its device is the
    /// owner's paired phone that drove those Web turns, when one phone drove them all, so the
    /// helper's turn is answered as the phone's own is: as the Mac app's while the phone's Full
    /// access is on, and held again ([`Self::held_web_turn`], `hold_policies_again`) once it is
    /// turned off or the phone removed (T45). Any other Web turn's helper runs held, no device.
    pub(super) fn family_control(&self, a: &Session, b: &Session) -> (Control, Option<String>) {
        let mut devices = [a, b].into_iter().filter(|s| Self::web_turn(s)).map(Self::floor_device);
        let Some(first) = devices.next() else { return (Control::Local, None) };
        let device = first.filter(|d| {
            self.pairing.paired_phone(d) && devices.all(|o| o.as_deref() == Some(d.as_str()))
        });
        (Control::Web, device)
    }

    /// Why a Web turn of `session` may not go on, or None: the floor
    /// cancelled this turn, its Web control ended (the sticky flag), or its
    /// current mode does not ask.
    pub(super) fn remote_floor_breach(&self, session: &Session) -> Option<&'static str> {
        let turn = session.turn().map(|t| t.turn_id);
        let device = Self::floor_device(session);
        if turn.is_some()
            && *session.floor.floor_cancelled_turn.lock().unwrap_or_else(|e| e.into_inner()) == turn
        {
            return Some("remote.turn_cancelled");
        }
        if session.floor.unsandboxed.load(Ordering::SeqCst)
            && !self.owner_phone_as_app(device.as_deref())
        {
            return Some("remote.unsandboxed_agent");
        }
        // The owner's own phone with Full access on drives the chat in the mode it has
        // (`Hub::owner_phone_full_access`), read again here, so removing the phone or turning
        // its setting off holds the turn at its next request. The device is the turn's own,
        // read with its id (`TurnInfo::device`).
        if self.owner_phone_full_access(device.as_deref()) {
            return None;
        }
        if session.web_control_ended.load(Ordering::SeqCst) {
            return Some("remote.mode_left_asking_table");
        }
        let meta = session.meta();
        (!self.session_asks_now(session, &meta)).then_some("remote.mode_not_asking")
    }

    /// The paired device the floor reads for `session`: the running turn's (`TurnInfo::device`)
    /// or, between turns (an agent's background request, a helper the last turn started), the
    /// one that drove the last turn. Without the latter the owner's phone's own turn left every
    /// later tool call of its helpers refused `remote.mode_not_asking` until a local turn.
    pub(super) fn floor_device(session: &Session) -> Option<String> {
        match session.turn() {
            Some(t) => t.device,
            None => session.floor.last_turn_device(),
        }
    }

    /// What the agent and the person read when the floor refuses a tool (the preToolUse
    /// gate's reason, shown in the chat on the phone too): the reason code, then the one thing
    /// that lifts it. A mode that does not ask runs from a paired device only when it is the
    /// owner's own phone with Full access on, so that refusal names the switch (Mac: Settings >
    /// Devices, where each paired phone's Full access switch is) instead of a bare code.
    pub(super) fn floor_refusal_text(&self, session: &Session, reason: &str) -> String {
        let device = Self::floor_device(session);
        let own_phone = device.as_deref().is_some_and(|d| self.pairing.own_phone(d));
        let cloud_mobile_owner = device.as_deref() == Some(crate::pairing::CLOUD_MOBILE_OWNER);
        match reason {
            "remote.mode_not_asking" if cloud_mobile_owner => format!(
                "{reason}: this chat runs in a mode that does not ask, and a chat from your phone runs only in a mode that asks. Set default or plan, or prompt it from the Mac."
            ),
            "remote.mode_not_asking" if own_phone => format!(
                "{reason}: this chat runs in a mode that does not ask, and Full access is off for this phone. Turn on Full access for it on the Mac (Settings > Devices), or set an asking mode."
            ),
            "remote.mode_not_asking" => format!(
                "{reason}: this chat runs in a mode that does not ask, and a paired device runs it only from your own phone with Full access on (Mac: Settings > Devices). Prompt it from the Mac, or set an asking mode."
            ),
            "remote.mode_left_asking_table" => format!(
                "{reason}: this chat's mode left the asking modes during a turn from a paired device; set an asking mode on the Mac, or turn on Full access for your own phone (Mac: Settings > Devices)."
            ),
            _ => reason.to_owned(),
        }
    }

    /// Whether the session's mode asks: the declared one (`web_modes.rs`),
    /// and a mode the harness reported without declaring any.
    pub(super) fn session_asks_now(&self, session: &Session, meta: &SessionMeta) -> bool {
        // An authenticated remote connection runs the bridge in any mode.
        if self.any_mode_for_web(meta) && !session.floor.cloud_mobile_turn.load(Ordering::SeqCst) {
            return true;
        }
        if session.floor.cloud_mobile_turn.load(Ordering::SeqCst) {
            return self.cloud_mobile_mode_asks(meta);
        }
        let table = self.web_modes();
        let modes_of = self.trusted_mode_family(meta);
        if !table.session_asks_as(meta, &modes_of) {
            return false;
        }
        if crate::web_modes::mode_of(meta).is_some() {
            return true;
        }
        match session.floor.undeclared_mode.lock().unwrap_or_else(|e| e.into_inner()).as_deref() {
            Some(mode) => table.modes(&modes_of).iter().any(|m| m == mode),
            None => true,
        }
    }

    /// End the running Web turn of `session`: log why, cancel its pending
    /// permissions (which bumps the epoch, so a request already on its way
    /// is cancelled too) and send the harness `session/cancel` when its
    /// prompt went out (`turnSeq` set; a prompt not yet sent is not sent).
    pub(super) fn remote_floor_cancel(&self, session: &Session, reason: &str) {
        let Some(turn) = session.turn() else { return };
        {
            let mut cancelled =
                session.floor.floor_cancelled_turn.lock().unwrap_or_else(|e| e.into_inner());
            if cancelled.as_deref() == Some(turn.turn_id.as_str()) {
                return;
            }
            *cancelled = Some(turn.turn_id.clone());
        }
        tracing::warn!(session = %session.id, reason, "remote floor: the Web turn is cancelled");
        self.append(
            session,
            "mux",
            "remote_floor_cancel",
            json!({"reason": reason, "turnId": turn.turn_id}),
        );
        self.cancel_pending_permissions(session);
        if turn.turn_seq == 0 {
            return;
        }
        let Some(s) = self.session_get(&session.id) else {
            return;
        };
        let Ok(rt) = tokio::runtime::Handle::try_current() else { return };
        let cut = super::cut_cause::remote_floor(reason);
        #[cfg(test)]
        let cancel_write_seam = self.cancel_write_seam.clone();
        rt.spawn(async move {
            // A session-wide cancel has no turn id. Share the prompt/Stop handoff gate so a
            // delayed policy cancellation cannot overtake the next prompt's transport write.
            let input_handoff = s.input_handoff.clone().lock_owned().await;
            #[cfg(test)]
            {
                let seam = cancel_write_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
                if let Some((arrived, release)) = seam {
                    let _ = arrived.send(());
                    let _ = release.await;
                }
            }
            let child = s.child.lock().await.clone();
            // Only the turn the floor cancelled, never a newer one.
            if s.turn().map(|t| t.turn_id) != Some(turn.turn_id) {
                return;
            }
            if let (Some(c), Some(sid)) = (child, s.read_meta(|m| m.agent_session_id.clone())) {
                super::cut_cause::set(&s, cut);
                let _ = c.notify(method::SESSION_CANCEL, json!({"sessionId": sid})).await;
            }
            drop(input_handoff);
        });
    }
}

/// Where an ACP read in a Web turn lands, found without opening it.
pub(super) struct ReadTarget {
    /// The resolved path (symlinks and `..` resolved).
    pub(super) real: PathBuf,
    /// Its device and inode, checked again on the opened descriptor.
    id: (u64, u64),
    /// Inside the folder: a regular file with one link, in a folder below
    /// the home directory.
    pub(super) inside: bool,
}

/// The read target of `path` for `folder`; None when it cannot be resolved
/// (outside).
#[cfg(unix)]
pub(super) fn read_target(path: &Path, folder: &Path) -> Option<ReadTarget> {
    use std::os::unix::fs::MetadataExt;
    let real = std::fs::canonicalize(path).ok()?;
    let m = std::fs::metadata(&real).ok()?;
    let root = std::fs::canonicalize(folder).ok();
    let home = dirs::home_dir().and_then(|h| std::fs::canonicalize(h).ok());
    let inside = m.is_file()
        && m.nlink() == 1
        && root.as_ref().is_some_and(|r| {
            real.starts_with(r) && !home.as_ref().is_some_and(|h| h.starts_with(r))
        });
    Some(ReadTarget { real, id: (m.dev(), m.ino()), inside })
}
/// Windows port: the device, inode and link checks are file IDs there (a
/// later landing); until then nothing resolves, so every read is outside
/// (fail closed).
#[cfg(not(unix))]
pub(super) fn read_target(_path: &Path, _folder: &Path) -> Option<ReadTarget> {
    None
}

/// Open the checked read target: never blocks (a FIFO), only a regular
/// file, only the very file that was checked (same device and inode), and
/// one that was inside still has one link.
#[cfg(unix)]
pub(super) fn open_read_target(t: &ReadTarget) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let file =
        std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK).open(&t.real)?;
    let m = file.metadata()?;
    if !m.is_file() {
        return Err(std::io::Error::other("not a regular file"));
    }
    if (m.dev(), m.ino()) != t.id || (t.inside && m.nlink() != 1) {
        return Err(std::io::Error::other("the file changed since it was checked"));
    }
    Ok(file)
}
/// Windows port: see `read_target`; nothing opens (fail closed).
#[cfg(not(unix))]
pub(super) fn open_read_target(_t: &ReadTarget) -> std::io::Result<std::fs::File> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "remote reads are not supported on Windows yet",
    ))
}

/// Write `content` to the path `write_target` resolved, after approval:
/// never through a symlink (`O_NOFOLLOW`, and the path still resolves to
/// itself), only to a regular file with one link, and only to the file the
/// path names now.
#[cfg(unix)]
pub(super) fn write_approved(target: &Path, content: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::MetadataExt;
    let mut file = crate::home_fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(target)?;
    let m = file.metadata()?;
    if !m.is_file() || m.nlink() != 1 {
        return Err(std::io::Error::other("not a regular file with one link"));
    }
    let named = std::fs::symlink_metadata(target)?;
    if std::fs::canonicalize(target)? != target || (named.dev(), named.ino()) != (m.dev(), m.ino())
    {
        return Err(std::io::Error::other("the file changed since it was approved"));
    }
    file.set_len(0)?;
    file.write_all(content)
}
/// Windows port: the no-link, one-link and same-file checks come in a later
/// landing; nothing is written (fail closed).
#[cfg(not(unix))]
pub(super) fn write_approved(_target: &Path, _content: &[u8]) -> std::io::Result<()> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "remote writes are not supported on Windows yet",
    ))
}

/// Where an ACP write in a Web turn lands: never through a symlink (an
/// existing link is refused), and with the parent folder resolved, so the
/// question names the real path.
pub(super) fn write_target(path: &Path) -> Result<PathBuf, String> {
    if std::fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(format!(
            "{} is a symlink; a remote turn never writes through one",
            path.display()
        ));
    }
    let (Some(parent), Some(name)) = (path.parent(), path.file_name()) else {
        return Err(format!("{} has no parent folder", path.display()));
    };
    // A parent that does not exist yet is created by the write; its nearest
    // existing ancestor is resolved.
    let mut existing = parent.to_path_buf();
    let mut rest = Vec::new();
    // A dangling link counts as existing: resolving it then fails.
    while std::fs::symlink_metadata(&existing).is_err() {
        let Some(last) = existing.file_name().map(|n| n.to_owned()) else { break };
        rest.push(last);
        if !existing.pop() {
            break;
        }
    }
    let mut out =
        std::fs::canonicalize(&existing).map_err(|e| format!("{}: {e}", existing.display()))?;
    out.extend(rest.into_iter().rev());
    out.push(name);
    Ok(out)
}
