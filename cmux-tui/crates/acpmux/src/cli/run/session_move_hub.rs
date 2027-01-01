//! `acpmux session move SESSION... --machine NAME` to one of the person's machines that no ssh
//! peer names and the team hub lists (a lane VM another lane VM never reaches over ssh): the move
//! of `session_move.rs`, carried by the hub (`hub/transfer_pull.rs`).
//!
//! For each chat: the checks of a move over ssh; the chat frozen here with the target named by
//! its hub `daemonId` (`transfer_begin {to: {hub, host}}`, with `--interrupt` or `--after-turn`
//! as there); its branch pushed (never forced); then this daemon sends op `move` and waits for
//! the target's answer (`_acpmux/transfer_hub`). The target makes the folder itself (a worktree
//! of the branch, the same path under its home, or `--cwd`), pulls the bundle from this machine
//! over the hub carrier and imports it under its own guard. Its answer commits the move here; a
//! refusal gives the chat back. No answer in time leaves it frozen: the move's watch asks the
//! target (`move_forget`) and ends it either way. `--carry-changes` does not go through the hub.

use super::super::transfer::{Staged, refused_as};
use super::*;

/// Why `resolve` of `host` failed, in the move's words: a hub that is failing is not one that
/// does not list the machine (`transfer_pull::HUB_UNAVAILABLE`).
pub(super) fn unlisted(host: &str, e: &anyhow::Error) -> anyhow::Error {
    if format!("{e:#}").contains(crate::hub::transfer_pull::HUB_UNAVAILABLE) {
        return anyhow!("{host} is not an ssh peer of this daemon; {e:#}");
    }
    anyhow!("{host} is neither an ssh peer of this daemon nor a machine the team hub lists ({e:#})")
}

pub(super) async fn resolve(src: &Client, name: &str) -> Result<Value> {
    src.request("_acpmux/transfer_hub", json!({"resolve": name})).await
}

/// A qualified source may also name a local sub-session (PARENT/CHILD). Only a hub
/// machine in this person's address book takes the remote route.
pub(super) async fn holder(
    src: &Client,
    key: &str,
    here: &str,
    peers: &Value,
    resolved: Option<&(String, Value)>,
) -> Result<Option<(String, String)>> {
    let Some((host, session)) = key.split_once('/') else { return Ok(None) };
    if session.is_empty() || names_here(host, here) || peer_ssh(peers, host).is_some() {
        return Ok(None);
    }
    // `--from MACHINE`'s machine, resolved once for the run (`session_move::run`).
    if let Some((_, machine)) = resolved.filter(|(name, _)| name == host) {
        return Ok(Some((machine_id(machine)?.to_owned(), session.to_owned())));
    }
    match resolve(src, host).await {
        Ok(machine) => Ok(Some((machine_id(&machine)?.to_owned(), session.to_owned()))),
        Err(e)
            if e.downcast_ref::<crate::client::DaemonError>().is_some_and(|err| {
                err.0.code == crate::rpc::RpcError::not_found("").code
                    || err.0.code == crate::rpc::RpcError::method_not_found("").code
            }) =>
        {
            Ok(None)
        }
        Err(e) => Err(e),
    }
}

fn machine_id(machine: &Value) -> Result<&str> {
    machine
        .get("daemonId")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .context("the hub returned a machine without a daemon id")
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Row {
    session_id: String,
    name: String,
    host: String,
    cwd: Option<String>,
    moved: bool,
    dry_run: bool,
    via: String,
    there: Option<String>,
    target_session_id: Option<String>,
    error: Option<String>,
    timings: Option<Value>,
    /// The recorded env names a start on the target would lack, as its answer named them
    /// (`hub/transfer_env_ask.rs`, RFD 0181 B7); none from a target older than the question.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    env_lacking: Vec<String>,
    /// When a hub move moved the tail first (`historyLater`), the seq through which earlier
    /// history is streaming in the background on the source daemon.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    history_following: Option<Value>,
    /// This daemon went away under the move (its connection closed, or it answered that it
    /// is restarting): `one_across_restart` sends it again on the next daemon.
    #[serde(skip)]
    daemon_gone: bool,
}

impl Row {
    fn new(key: &str, host: &str, dry_run: bool) -> Self {
        Self {
            session_id: key.to_owned(),
            name: key.to_owned(),
            host: host.to_owned(),
            cwd: None,
            moved: false,
            dry_run,
            via: "hub".into(),
            there: None,
            target_session_id: None,
            error: None,
            timings: None,
            env_lacking: Vec::new(),
            history_following: None,
            daemon_gone: false,
        }
    }

    fn failed(key: &str, host: &str, error: anyhow::Error) -> Self {
        let mut row = Self::new(key, host, false);
        row.error = Some(format!("{error:#}"));
        row
    }

    pub(super) fn into_outcome(self) -> Outcome {
        let mut outcome = Outcome::new(&self.session_id);
        outcome.name = self.name;
        outcome.host = Some(self.host);
        outcome.cwd = self.cwd;
        outcome.moved = self.moved;
        outcome.there = self.there;
        outcome.error = self.error;
        outcome.env_lacking = self.env_lacking;
        outcome
    }
}

/// Both a locally driven move and an authorized move_out use this transaction on the holder.
pub(super) async fn one(
    src: &Client,
    key: &str,
    args: &MoveArgs,
    home: &Path,
    machine: &Value,
) -> Row {
    let host = machine.get("host").and_then(Value::as_str).unwrap_or(&args.host);
    let mut row = Row::new(key, host, args.dry_run);
    let result = async {
        let daemon = machine_id(machine)?;
        steps(src, key, args, home, daemon, host, &mut row).await
    }
    .await;
    if let Err(e) = result {
        row.daemon_gone = crate::output::daemon_closed_error(&e);
        row.error = Some(format!("{e:#}"));
    }
    row
}

/// `one`, sent once more on the next daemon when this one went away under it: a bulk move
/// (a drain) outlives a daemon restart, and every chat after it moves on the new one. A drain,
/// 2026-11-30 10:52Z: an update restarted the daemon mid-drain and the 90 chats after it all
/// failed on the dead connection ("acpmux is restarting", "daemon connection closed"). The
/// second try starts over from `resolve_id`: a chat the restart gave back moves, one still
/// frozen is refused (`transfer.moving`), one already gone is not found; none moves twice.
pub(super) async fn one_across_restart<F, Fut>(
    src: &mut std::sync::Arc<Client>,
    key: &str,
    args: &MoveArgs,
    home: &Path,
    machine: &Value,
    redial: F,
) -> Row
where
    F: FnOnce() -> Fut,
    Fut: std::future::Future<Output = Result<std::sync::Arc<Client>>>,
{
    let row = one(src, key, args, home, machine).await;
    if !row.daemon_gone {
        return row;
    }
    match redial().await {
        Ok(next) => {
            *src = next;
            one(src, key, args, home, machine).await
        }
        Err(e) => {
            let mut row = row;
            row.error = Some(format!("{}; {e:#}", row.error.unwrap_or_default()));
            row
        }
    }
}

/// `sender`: the machine that asked, as the hub stamped it (`{daemonId, host}`), when it asked for
/// the chat to move to itself (`to: "local"`, [`ask_holder`]). That target is taken as stamped, not
/// looked up in this daemon's copy of the hub's machine list: the list is read on its own schedule,
/// and a cold or stale one refused the asker that was talking to it ("this daemon has not read the
/// team hub's machine list since it started", waiting up to 30 s first, or "... is not one of your
/// machines the team hub lists"). On 2026-11-30 a move-ring benchmark's hub moves into one lane
/// host were refused that way for hours, by that host's own key.
pub(crate) async fn move_out(
    hub: &std::sync::Arc<crate::hub::Hub>,
    request: crate::mesh_control::MoveOutParams,
    sender: Option<Value>,
) -> Result<Value> {
    let args = MoveArgs {
        sessions: vec![],
        host: request.to,
        all_idle: false,
        interrupt: request.interrupt,
        after_turn: request.after_turn,
        turn_timeout: std::time::Duration::from_secs(request.timeout_secs),
        leave_dirty: false,
        carry_changes: false,
        cwd: None,
        dry_run: false,
        resume_there: false,
        from: None,
        slow_ok: false,
        from_snapshot: false,
        // A move asked for through the hub keeps the chat's harness.
        as_harness: None,
        send_env: Vec::new(),
    };
    let result = async {
        // Resolve here before the CLI sees the key. A remote name must not expand against
        // the daemon process's current-session environment or select a mirrored chat.
        let session = hub.resolve(&request.session_id)?;
        let src = Client::in_process(hub.clone()).await?;
        let home = dirs::home_dir().context("this machine has no home folder")?;
        let machine = match sender {
            Some(machine) => machine,
            None => resolve(&src, &args.host).await?,
        };
        Ok(one(&src, &session.id, &args, &home, &machine).await)
    }
    .await;
    let row = result.unwrap_or_else(|e| Row::failed(&request.session_id, &args.host, e));
    Ok(serde_json::to_value(row)?)
}

pub(super) async fn ask_holder(
    src: &Client,
    holder: &str,
    session: &str,
    args: &MoveArgs,
    here: &str,
) -> Row {
    let to = if names_here(&args.host, here) { "local" } else { &args.host };
    let params = json!({"moveOut": holder, "sessionId": session, "to": to, "afterTurn": args.after_turn,
                        "interrupt": args.interrupt, "timeoutSecs": args.turn_timeout.as_secs()});
    let result = async {
        let reply = src.request("_acpmux/transfer_hub", params).await?;
        Ok::<Row, anyhow::Error>(serde_json::from_value(reply)?)
    }
    .await;
    result.unwrap_or_else(|e| Row::failed(session, to, e))
}

/// A plain folder moves as the path the chat named under the home folder, not its canonical path.
/// When `~/Projects/x` is a symlink into a versioned folder, the canonical path would put the
/// chat in a folder only this machine has; the path it was named with exists on the target too.
/// `canon` (already under `home`) is kept when the named path is not under the home or is gone.
pub(crate) fn keep_named_folder(
    named: &Path,
    raw_home: &Path,
    home: &Path,
    canon: String,
) -> String {
    match named.strip_prefix(raw_home) {
        Ok(rel) if named.exists() && !rel.as_os_str().is_empty() => {
            home.join(rel).to_string_lossy().into_owned()
        }
        _ => canon,
    }
}

/// The folder op `move` names: `{cwd}` for `--cwd`, `{home}` for a plain folder under the home
/// folder, `{repo, url, branch, subdir}` for a checkout.
fn folder_value(folder: &Folder, home: &Path, named: bool) -> Result<Value> {
    Ok(match folder {
        Folder::Plain { cwd } if named => json!({"cwd": cwd}),
        Folder::Plain { cwd } => {
            let rel = Path::new(cwd)
                .strip_prefix(home)
                .map_err(|_| anyhow!("{cwd} is outside this machine's home: pass --cwd"))?;
            json!({"home": rel.to_string_lossy()})
        }
        Folder::Worktree { branch, snapshot: true, .. } if branch.is_empty() => {
            bail!(
                "a detached HEAD checkout does not move through the team hub yet: check out a \
                 branch, move over ssh, or pass --cwd"
            )
        }
        Folder::Worktree { branch, snapshot: true, .. } => {
            bail!(
                "{branch} is a shared default branch and must not be pushed through the team hub: \
                 check out a feature branch, move over ssh, or pass --cwd"
            )
        }
        Folder::Worktree { repo, url, branch, subdir, .. } => {
            json!({"repo": repo, "url": url, "branch": branch, "subdir": subdir})
        }
        Folder::Bundle { top, .. } => bail!("{}", no_origin_over_the_hub(top)),
    })
}

/// Why a checkout with no owner/name `origin` does not move over the hub: the target makes the folder
/// itself from a remote, and the git bundle that carries such a checkout goes over ssh only.
fn no_origin_over_the_hub(top: &str) -> String {
    format!(
        "{top} has no owner/name origin, and such a checkout does not move through the team hub \
         yet: add a remote and push, or pass --cwd to a folder the target already has"
    )
}

async fn steps(
    src: &Client,
    key: &str,
    args: &MoveArgs,
    home: &Path,
    daemon: &str,
    host: &str,
    o: &mut Row,
) -> Result<()> {
    // The steps before the freeze's clock starts (`Moving::run`): a person waits through them
    // too, so the receipt names each (`prepSteps`) and the whole move (`totalMs`) on this clock.
    let prep = PrepClock::start();
    let id = resolve_id(src, key).await?;
    o.session_id = id.clone();
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await?;
    let resolve_ms = prep.ms();
    o.name = info.get("name").and_then(Value::as_str).unwrap_or(&id).to_owned();
    // The hub's pull (`hub/transfer_pull.rs`) does not carry `--as` to the target: refused
    // before the freeze rather than landed on the old name.
    if let Some(name) = &args.as_harness {
        bail!("--as {name} does not reach a machine over the team hub yet; move it over ssh");
    }
    if info.get("peer").is_some_and(|p| !p.is_null()) {
        bail!("it runs on {}, not here: move it from there", field(&info, "peer"));
    }
    // A running turn moves with the chat, as over ssh (`session_move.rs` `begin_waiting`): the
    // begin stops it between tool calls and its continuation runs on the target.
    if let Some(why) = plan::refusal(&info, hub_running_ok(args)) {
        bail!("{why}");
    }
    let cwd = PathBuf::from(info.get("cwd").and_then(Value::as_str).unwrap_or_default());
    let named_cwd = cwd.clone();
    let raw_home = home.to_path_buf();
    let cwd = if args.cwd.is_some() {
        cwd
    } else {
        cwd.canonicalize().map_err(|_| {
            anyhow!("its folder {} is gone here; there is nothing to carry", cwd.display())
        })?
    };
    let home = home.canonicalize().unwrap_or_else(|_| home.to_path_buf());
    let home_text = home.to_string_lossy().into_owned();
    let leave_dirty = args.leave_dirty;
    // The history's pre-copy to the target (a hub round trip and the log's pages) runs while
    // this machine reads the folder's checkout, not after it: neither needs the other.
    let read = async {
        let checkout = checkout_unless_named(&cwd, args, &Source::Here).await;
        (checkout, prep.ms())
    };
    let history_later = hub_history_later_turns(&info);
    let stage = async {
        let (staged, steps) = precopy(src, &id, daemon, history_later).await;
        staged.map(|s| (s, steps))
    };
    let ((checkout, checkout_ms), staged) = read_while_staging(read, stage, args.dry_run).await;
    let (staged, precopy_steps) = staged.map_or((None, None), |(s, steps)| (Some(s), steps));
    let checkout = checkout?;
    // Planned with this machine's home standing for the target's: a plain folder goes as its
    // path under the home folder, which the target joins to its own.
    let planned = plan::plan_folder(
        &cwd,
        &home,
        checkout.as_ref(),
        &home_text,
        leave_dirty,
        args.cwd.as_deref(),
    )
    .map_err(|e| anyhow!(e))?;
    let planned = match planned {
        Folder::Plain { cwd: canon } if args.cwd.is_none() => {
            Folder::Plain { cwd: keep_named_folder(&named_cwd, &raw_home, &home, canon) }
        }
        other => other,
    };
    // Refused before anything is frozen, and in a dry run too.
    if let Folder::Bundle { top, .. } = &planned {
        bail!("{}", no_origin_over_the_hub(top));
    }
    if let Folder::Worktree { snapshot: true, .. } = &planned {
        let _ = folder_value(&planned, &home, args.cwd.is_some())?;
    }
    if args.dry_run {
        o.cwd = Some(match &planned {
            Folder::Plain { cwd } => cwd.clone(),
            Folder::Worktree { repo, branch, subdir, .. } => {
                format!("a worktree of {repo} {branch}{}", sub_text(subdir))
            }
            Folder::Bundle { top, .. } => top.clone(),
        });
        return Ok(());
    }
    // Pre-copied (above) when the target takes a stage over the hub: the freeze then carries
    // only the log's tail. A target that lost the stage refuses the move as unstaged: made
    // again in full.
    let precopy_ms = prep.ms();
    let lane = super::lane_of(&o.name);
    let lane = lane.as_deref();
    let env_ask = env_ask(&info);
    // `--send-env`: this shell's values, held by the source for the move and given to the target
    // only for names it lacks (`hub/transfer_secrets.rs`).
    let (offer, refused) =
        super::secret_offer::offered(&args.send_env, None, |k| std::env::var(k).ok());
    refused.iter().for_each(|r| eprintln!("{}: {r}", o.name));
    let offered: Vec<String> = offer.names().map(str::to_owned).collect();
    let moving = Moving {
        src,
        id: &id,
        lane,
        args,
        home: &home,
        home_text: &home_text,
        cwd: &cwd,
        checkout: checkout.as_ref(),
        env_ask: env_ask.as_ref(),
        offer: &offer,
    };
    let (sent, answer, timing, history_after) =
        match moving.run(daemon, host, staged.as_ref()).await {
            Err(e) if staged.is_some() && refused_as(&e, "transfer.unstaged") => {
                moving.run(daemon, host, None).await?
            }
            done => done?,
        };
    let moved = field(&answer, "moved");
    let mut to_meta = json!({"host": host, "via": "hub", "daemonId": daemon,
                             "sessionId": moved.get("sessionId").cloned().unwrap_or(json!(id)),
                             "cwd": moved["cwd"]});
    for key in ["branch", "commit", "uncommittedLeftOn"] {
        if let Some(v) = sent.get(key) {
            to_meta.set(key, v.clone());
        }
    }
    src.request(
        "_acpmux/transfer_commit",
        json!({"sessionId": id, "transferId": field(&sent, "transferId"), "to": to_meta,
               "epoch": field(&sent, "epoch")}),
    )
    .await?;
    // The chat is now live on the target. When the move used `historyLater`, tell the source
    // daemon to stream the packed earlier history in the background so this command returns as
    // soon as the tail is usable.
    if let Some(through) = history_after {
        let ask = json!({
            "sessionId": id,
            "historyFollow": {"daemon": daemon, "throughSeq": through},
        });
        match src.request("_acpmux/transfer_hub", ask).await {
            Ok(_) => {
                o.history_following = Some(json!({"throughSeq": through}));
            }
            Err(e) => {
                eprintln!(
                    "acpmux: the chat moved, but its history through seq {through} did not start following: {e:#}; it is still on the source"
                );
            }
        }
    }
    let commit_ms = elapsed_ms(timing.started);
    let mut timings = timing.value(commit_ms);
    // The freeze ended; the move ends once the target's heartbeat lists the chat, so `HOST/NAME`
    // resolves the moment this returns (a target that listed it before answering says no
    // `listPending`). A failed ask leaves the next timed heartbeat to list it.
    if moved.get("listPending") == Some(&Value::Bool(true)) {
        let ask = json!({"listed": field(&sent, "transferId"), "daemonId": daemon});
        let listed = src.request("_acpmux/transfer_hub", ask).await;
        if let Some(out) = timings.as_object_mut() {
            out.insert("listedAfterMs".into(), json!(elapsed_ms(timing.started)));
            if let Some(ms) = listed.as_ref().ok().and_then(|l| l.get("listedMs")) {
                out.insert("listedMs".into(), ms.clone());
            }
        }
    }
    prep.finish(&mut timings, [resolve_ms, checkout_ms, precopy_ms], staged.is_some());
    if let (Some(out), Some(steps)) = (timings.as_object_mut(), precopy_steps) {
        out.insert("precopySteps".into(), steps);
    }
    o.timings = Some(timings);
    o.moved = true;
    o.cwd = moved["cwd"].as_str().map(str::to_owned);
    o.there = moved["sessionId"].as_str().map(str::to_owned);
    o.target_session_id = o.there.clone();
    o.env_lacking = super::target_ask::lacking(moved);
    for line in super::secret_offer::not_taken(&offered, moved) {
        eprintln!("{}: {line}", o.name);
    }
    Ok(())
}

/// What op `move` asks the target about the chat's env (RFD 0181 B7): the names its first start
/// had that it does not carry, and its preset, as the chat's info gives them (`manifestEnv`, only
/// with the manifest on). None sends nothing, and the target says nothing.
fn env_ask(info: &Value) -> Option<Value> {
    info.get("manifestEnv")
        .filter(|e| e.get("names").and_then(Value::as_array).is_some_and(|n| !n.is_empty()))
        .cloned()
}

/// What one chat's move needs to be made: the chat, its folder, and the move's flags.
struct Moving<'a> {
    src: &'a Client,
    id: &'a str,
    /// The chat's lane, its pushes name ([`super::lane_of`]).
    lane: Option<&'a str>,
    args: &'a MoveArgs,
    home: &'a Path,
    home_text: &'a str,
    cwd: &'a Path,
    /// The folder's checkout as read before the freeze; the freeze reads again only what can
    /// change in those seconds ([`frozen_checkout`]).
    checkout: Option<&'a Checkout>,
    /// The env names the target is asked about ([`env_ask`]).
    env_ask: Option<&'a Value>,
    /// `--send-env`'s values, for the source to hold for the move: never in the `sent` this
    /// returns, only in the local request (`hub/transfer_secrets.rs`).
    offer: &'a crate::chat_secrets::Offered,
}

/// The source-side timing split for one hub move. Values are milliseconds elapsed from the
/// beginning of this client's move request. The target's transfer timings are copied into the
/// same object by `Moving::run`.
fn elapsed_ms(start: std::time::Instant) -> u64 {
    start.elapsed().as_millis().try_into().unwrap_or(u64::MAX)
}

/// The clock over a hub move's whole `steps`, from resolving the chat to the target listing it.
struct PrepClock(std::time::Instant);

impl PrepClock {
    fn start() -> Self {
        Self(std::time::Instant::now())
    }

    fn ms(&self) -> u64 {
        elapsed_ms(self.0)
    }

    /// Adds `prepSteps` (each step's own ms: `resolve` the chat and read it, `checkout` its
    /// folder, `precopy` its history to the target), `staged`, and `totalMs` (the whole move,
    /// prep included) to TIMINGS. The 2026-11-29 00:52Z round-trip probe's moves took 2987 ms
    /// and 5850 ms against freezes of 807 ms and 2121 ms, and no field named the rest.
    fn finish(&self, timings: &mut Value, [resolve, checkout, precopy]: [u64; 3], staged: bool) {
        let total = self.ms();
        if let Some(out) = timings.as_object_mut() {
            out.insert(
                "prepSteps".into(),
                json!({"resolve": resolve,
                       "checkout": checkout.saturating_sub(resolve),
                       "precopy": precopy.saturating_sub(checkout)}),
            );
            out.insert("prepMs".into(), json!(precopy));
            out.insert("staged".into(), json!(staged));
            out.insert("totalMs".into(), json!(total));
        }
    }
}

struct Timing {
    started: std::time::Instant,
    begin_ms: u64,
    /// The source's begin answered: the chat frozen and its manifest (the log's tail) made.
    begun_ms: u64,
    /// The move's body made (the folder planned, a worktree's branch pushed) and sent.
    sent_ms: u64,
    answer_ms: u64,
    /// The begin cut a running turn whose continuation moved with the chat (`continues`).
    carried: bool,
    /// What each begin that was asked again answered (`Begun::waits`).
    waits: Vec<&'static str>,
    target: Value,
}

impl Timing {
    fn value(&self, commit_ms: u64) -> Value {
        let mut value = json!({
            "beginMs": self.begin_ms,
            "begunMs": self.begun_ms,
            "sentMs": self.sent_ms,
            "answerMs": self.answer_ms,
            "commitMs": commit_ms,
            "freezeMs": commit_ms.saturating_sub(self.begin_ms),
            "carriedRunningTurn": self.carried,
            "beginWaits": self.waits.len(),
        });
        if !self.waits.is_empty() {
            let mut answers = serde_json::Map::new();
            for reason in &self.waits {
                let n = answers.get(*reason).and_then(Value::as_u64).unwrap_or(0);
                answers.insert((*reason).to_owned(), json!(n + 1));
            }
            value.set("beginWaitAnswers", Value::Object(answers));
        }
        if let (Some(out), Some(target)) = (value.as_object_mut(), self.target.as_object()) {
            for key in [
                "dialMs",
                "pages",
                "pageBytes",
                "pageReads",
                "inlinePages",
                "pagesMs",
                "finishMs",
                "finishSteps",
                "listedMs",
                "guardMs",
                "folderMs",
                "envMs",
                "receiveMs",
                "targetMs",
                "via",
            ] {
                if let Some(value) = target.get(key) {
                    out.insert(key.to_owned(), value.clone());
                }
            }
        }
        value
    }
}

/// The chat's history staged on the hub target `daemon` before the freeze, when it can be; None
/// (a whole move) on any failure: an old target refuses the stage, and an old source daemon
/// refuses the ask (no `stage` there: a move with no `transferId`, which it refuses). It asks
/// no `_acpmux/status` first: that read (host pressure over every live chat, the update
/// inventory, each in a 1 s budget) took up to seconds of a move on a busy lane VM, only to
/// read a capability the refusal says as well. With the stage, the source daemon's `steps`
/// (its prepare, the control round trip and the target's own `pullSteps`).
/// Logs at least this big (or forked chats, whose flattened ancestor history can dwarf their
/// local segment size) move tail-first over the hub automatically when both daemons support
/// `transfer-history-later-v1`.
const AUTO_HISTORY_LATER_BYTES: u64 = 4 * 1024 * 1024;

/// Recent turns carried upfront in the freeze when `historyLater` triggers automatically.
const AUTO_HISTORY_LATER_KEEP_TURNS: u64 = 4;

/// How many recent turns to keep upfront on a hub move: `ACPMUX_MOVE_HISTORY_LATER` overrides
/// (0 disables); when unset, large chats (`>= 4 MiB`) and forked chats (`forkSeq > 0`)
/// automatically use `historyLater` so the move lands in `<2 s` while history streams behind.
fn hub_history_later_turns(info: &Value) -> Option<u64> {
    hub_history_later_turns_with(info, std::env::var("ACPMUX_MOVE_HISTORY_LATER").ok().as_deref())
}

fn hub_history_later_turns_with(info: &Value, env_override: Option<&str>) -> Option<u64> {
    if let Some(raw) = env_override {
        return raw.trim().parse::<u64>().ok().filter(|turns| *turns > 0);
    }
    let bytes = info.get("historyBytes").and_then(Value::as_u64).unwrap_or(0);
    let forked = info.get("forkSeq").and_then(Value::as_u64).is_some_and(|s| s > 0);
    (bytes >= AUTO_HISTORY_LATER_BYTES || forked).then_some(AUTO_HISTORY_LATER_KEEP_TURNS)
}

async fn precopy(
    src: &Client,
    id: &str,
    daemon: &str,
    history_later: Option<u64>,
) -> (Option<Staged>, Option<Value>) {
    let mut ask = json!({"sessionId": id, "stage": {"daemon": daemon}});
    if let Some(keep) = history_later {
        ask.set("historyLater", json!({"keepTurns": keep}));
    }
    let Ok(staged) = src.request("_acpmux/transfer_hub", ask).await else {
        return (None, None);
    };
    (staged_of(&staged), staged.get("steps").filter(|s| s.is_object()).cloned())
}

/// The stage a source daemon's `transfer_hub` answer names, when it names one whole.
fn staged_of(staged: &Value) -> Option<Staged> {
    Some(Staged {
        prepare_id: field(staged, "prepareId").as_str()?.to_owned(),
        after_seq: field(staged, "afterSeq").as_u64()?,
        stage_id: field(staged, "stageId").as_str()?.to_owned(),
        history_later: *field(staged, "historyLater") == true,
    })
}

impl Moving<'_> {
    /// Freezes the chat (after `staged`, when the source still holds it as staged), sends op
    /// `move` and waits for the target's answer: the request sent and its answer. A refusal or a
    /// failure before the send gives the chat back.
    async fn run(
        &self,
        daemon: &str,
        host: &str,
        staged: Option<&Staged>,
    ) -> Result<(Value, Value, Timing, Option<u64>)> {
        let Moving { src, id, lane, args, home, home_text, cwd, checkout: before, env_ask, offer } =
            *self;
        let (id, leave_dirty) = (id.to_owned(), args.leave_dirty);
        let started = std::time::Instant::now();
        let started_at = crate::store::now_ms();
        let to = json!({"hub": daemon, "host": host});
        let running = (args.interrupt, args.after_turn);
        use super::super::transfer as t;
        // The hub carries the move: this end is the source's daemon here, asked on one
        // connection. A staged prefix the source no longer holds as staged is sent whole
        // (`begin_staged`).
        let turn_bound = args.after_turn.then_some(args.turn_timeout);
        let src_end = &mut MoveEnd::new("source", src, None);
        let begun = if args.interrupt || args.after_turn {
            t::begin_staged(src_end, &id, Some(to), running, staged, turn_bound).await?
        } else {
            t::begin_move_live(src_end, &id, Some(to), t::TOOL_WAIT, staged).await?
        };
        let carried = begun.begin.get("continues").is_some_and(|c| !c.is_null());
        let begun_ms = elapsed_ms(started);
        let made = async {
            // Read again now that the chat is frozen: its branch and changes may have moved
            // before the freeze (two git calls, not the whole read).
            let checkout = frozen_checkout(before).await?;
            let mut folder = plan::plan_folder(
                cwd,
                home,
                checkout.as_ref(),
                home_text,
                leave_dirty,
                args.cwd.as_deref(),
            )
            .map_err(|e| anyhow!(e))?;
            // The target lists the chat on the mesh after this commits (`listAfter`): the
            // freeze holds no hub round trip for its address book.
            let mut sent = json!({"sessionId": id, "transferId": begun.transfer_id,
                                  "epoch": begun.epoch, "manifest": begun.begin,
                                  "folder": folder_value(&folder, home, args.cwd.is_some())?,
                                  "host": host, "listAfter": true});
            if let Some(stage_id) = &begun.stage_id {
                sent.set("stageId", json!(stage_id));
            }
            if let Some(ask) = env_ask {
                sent.set("envAsk", ask.clone());
            }
            // No files and no uncommitted changes go over the hub: only a clean checkout is the
            // chat's own folder there, which its namespace manifest rebinds to.
            if plan::same_folder(&folder, args.cwd.is_some(), false, false) {
                sent.set("sameFolder", json!(true));
            }
            if let (Folder::Worktree { branch, dirty, .. }, Some(c)) = (&mut folder, &checkout) {
                let (dest, commit) = tokio::task::spawn_blocking({
                    let (top, dest, lane) =
                        (c.top.clone(), format!("refs/heads/{branch}"), lane.map(str::to_owned));
                    let prefix = branch_prefix();
                    move || {
                        push_or_prefixed(&dest, prefix.as_deref(), |to| {
                            push_branch(&top, to, lane.as_deref())
                        })
                    }
                })
                .await??;
                // Origin took it only under ACPMUX_MOVE_BRANCH_PREFIX: the target checks that out.
                if let Some(lane_branch) =
                    dest.strip_prefix("refs/heads/").filter(|b| *b != branch.as_str())
                {
                    sent.set("pushedAs", json!(lane_branch));
                    *branch = lane_branch.to_owned();
                }
                let branch = branch.clone();
                let dirty = *dirty;
                sent.set("folder", folder_value(&folder, home, args.cwd.is_some())?);
                sent.set("branch", json!(branch));
                sent.set("commit", json!(commit));
                if dirty {
                    sent.set("uncommittedLeftOn", json!(crate::pairing::machine_name()));
                }
            }
            Ok::<Value, anyhow::Error>(sent)
        }
        .await;
        let sent = match made {
            Ok(sent) => sent,
            Err(e) => {
                super::super::transfer::abort_move(src_end, &id, &begun).await;
                return Err(e);
            }
        };
        let sent_ms = elapsed_ms(started);
        let mut request = sent.clone();
        if let Some(values) = offer.to_finish() {
            request.set(crate::chat_secrets::MOVE_FIELD, values);
        }
        match src.request("_acpmux/transfer_hub", request).await {
            Ok(answer) => {
                let answer_ms = elapsed_ms(started);
                let moved = field(&answer, "moved");
                let target_timings = moved.get("timings").cloned().unwrap_or_else(|| json!({}));
                let begin_ms = begun
                    .begin
                    .get("freezeStartedAtMs")
                    .and_then(Value::as_u64)
                    .map(|at| at.saturating_sub(started_at))
                    .map(|at| at.min(answer_ms))
                    // Older daemons do not expose the fence marker. The move request's
                    // beginning is the only honest lower bound in that case. Do not report the
                    // target answer as the freeze boundary.
                    .unwrap_or(0);
                Ok((
                    sent,
                    answer,
                    Timing {
                        started,
                        begin_ms,
                        begun_ms,
                        sent_ms,
                        answer_ms,
                        carried,
                        waits: begun.waits.clone(),
                        target: target_timings,
                    },
                    begun.history_after,
                ))
            }
            Err(e) => {
                let data =
                    e.downcast_ref::<crate::client::DaemonError>().and_then(|d| d.0.data.clone());
                if data.as_ref().is_some_and(|d| d["refused"] == true) {
                    super::super::transfer::abort_move(src_end, &id, &begun).await;
                    return Err(e);
                }
                bail!(
                    "{e:#}; the chat stays frozen here until {host} answers (its move ends on its own if it never does)"
                );
            }
        }
    }
}

/// `read` and `stage` run together, both answers kept; a dry run stages nothing (`stage` is
/// never polled, so it sends nothing).
async fn read_while_staging<R, S>(
    read: impl std::future::Future<Output = R>,
    stage: impl std::future::Future<Output = Option<S>>,
    dry_run: bool,
) -> (R, Option<S>) {
    if dry_run { (read.await, None) } else { tokio::join!(read, stage) }
}

/// The checkout `before` (read before the freeze) read again inside it: only its branch and
/// whether it has uncommitted changes ([`checkout_refreshed`]); its top folder, origin and
/// default branch stay as read. A folder that was no checkout (or a named `--cwd`) is not read
/// again.
async fn frozen_checkout(before: Option<&Checkout>) -> Result<Option<Checkout>> {
    let Some(before) = before.cloned() else {
        return Ok(None);
    };
    Ok(Some(tokio::task::spawn_blocking(move || checkout_refreshed(before)).await??))
}

/// Whether a hub move takes a running turn along: always for a real move (the begin stops it
/// between tool calls, `--after-turn` waits for it, `--interrupt` stops it now), as the ssh
/// route does; a dry run only reports it.
fn hub_running_ok(args: &MoveArgs) -> bool {
    args.interrupt || args.after_turn || !args.dry_run
}

/// `v[k]` without the indexing lint: Null when absent.
fn field<'a>(v: &'a Value, k: &str) -> &'a Value {
    v.get(k).unwrap_or(&Value::Null)
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_hub_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_cli, unix))]
mod keep_named_tests {
    use super::*;

    #[test]
    fn a_symlinked_folder_moves_by_the_path_it_was_named_with() {
        let base = tempfile::tempdir().unwrap();
        let rel = base.path().join("versions/abc");
        std::fs::create_dir_all(&rel).unwrap();
        let named = base.path().join("Projects/ws");
        std::fs::create_dir_all(named.parent().unwrap()).unwrap();
        std::os::unix::fs::symlink(&rel, &named).unwrap();
        let home = base.path().to_path_buf();
        let canon = rel.canonicalize().unwrap().to_string_lossy().into_owned();
        let got = keep_named_folder(&named, &home, &home, canon);
        assert!(got.ends_with("/Projects/ws"), "{got}");
    }
}
