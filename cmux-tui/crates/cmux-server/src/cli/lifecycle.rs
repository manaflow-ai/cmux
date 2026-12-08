//! `install`, `uninstall`, `status`, `upgrade`, `rollback`, `pin`
//! (server.md 4.4).

use std::path::{Path, PathBuf};

use cmux_server_core::InstallMode;
use cmux_server_core::access::access_policy;
use cmux_server_core::layout::{Layout, SYSTEMD_UNIT, ServiceKind};
use cmux_server_core::reexec::{self, ReexecInput, ReexecPlan};
use serde_json::{Value, json};

use super::{Args, Context, Output};
use crate::config::ServerConfig;
use crate::error::{Error, ExitKind, Result};
use crate::exec::ExecRequest;
use crate::pg::{PgOptions, Postgres, WalMethod, utc_stamp};
use crate::service::Services;
use crate::store::fetch::fetch_small;
use crate::store::{
    ApplyEnvelopeRequest, ApplyOutcome, ApplyReport, ApplyRequest, MANIFEST_LIMIT, StagedCmux,
    Store,
};
use crate::{access, fsx, host, sys};

/// The default channel base; `<base>/<channel>/<target>/latest.json` or
/// `<base>/<channel>/<target>/v/<version>.json` (target: `host::TARGET`),
/// each with a `.sig` next to it. The target is in the URL, not in manifest
/// schema 1 (shared with lane 1).
pub const CHANNEL_BASE: &str = "https://cmux.com/server/channel";

/// Why an install fell back to the session service.
const NO_CHANNEL: &str = "the signed cmux server channel has no release for this machine yet, so this keeps your cmux session running with this binary";

/// The machine's roles for package selection (server.md 5 defaults).
pub const ROLES: &[&str] = &["server", "session", "apps", "postgres", "health", "updater"];

pub(super) fn layout(ctx: &Context<'_>, system_flag: bool) -> Result<Layout> {
    host::layout_for(host::resolve_mode(system_flag), &ctx.env)
}

pub(super) fn config(layout: &Layout) -> Result<ServerConfig> {
    ServerConfig::load(&fsx::local(&layout.config_file))
}

pub(super) fn services<'a>(ctx: &'a Context<'_>, layout: &'a Layout) -> Result<Services<'a>> {
    let uid = sys::uid();
    let user = host::current_user()?;
    Ok(Services {
        layout,
        runner: ctx.runner,
        uid,
        user,
        session: None,
        linger: true,
        announce: false,
    })
}

pub(super) fn pg_options(args: &Args) -> PgOptions {
    PgOptions { pg_bin: args.value("pg-bin").map(PathBuf::from), cmux_bin: None }
}

/// Refuses system mode without root and user mode as root; never
/// escalates. Every verb that changes the install calls it with the
/// resolved mode.
fn check_privilege(mode: InstallMode) -> Result<()> {
    match (mode, sys::is_root()) {
        (InstallMode::System, false) => Err(Error::rejected(
            "system mode needs root; this command never escalates. Run it with sudo",
        )),
        (InstallMode::User, true) => Err(Error::rejected(
            "refusing to change a user-mode server as root; use --system or CMUX_SERVER_MODE=system",
        )),
        _ => Ok(()),
    }
}

/// The layout for a verb that changes the install, after the privilege
/// check.
pub(super) fn mutating_layout(ctx: &Context<'_>, system_flag: bool) -> Result<Layout> {
    let mode = host::resolve_mode(system_flag);
    check_privilege(mode)?;
    host::layout_for(mode, &ctx.env)
}

/// A channel name: `[a-z][a-z0-9-]{0,31}` (the manifest's channel rule).
fn valid_channel(channel: &str) -> bool {
    let b = channel.as_bytes();
    !b.is_empty()
        && b.len() <= 32
        && b[0].is_ascii_lowercase()
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
}

/// The channel base: `--channel-url` when the person gave one (the egress gate then lets its
/// host through), else [`CHANNEL_BASE`].
fn channel_base(flag: Option<&str>) -> &str {
    let Some(flag) = flag else { return CHANNEL_BASE };
    // The person named this host (--channel-url); a redirect off it is still checked.
    cmux_egress::allow_named(flag);
    flag
}

fn manifest_url(base: &str, channel: &str, version: Option<&str>) -> Result<String> {
    if !valid_channel(channel) {
        return Err(Error::usage(format!("invalid channel {channel:?}")));
    }
    if host::TARGET == "unsupported" {
        return Err(Error::rejected("this build's OS and architecture have no release channel"));
    }
    let base = format!("{}/{channel}/{}", base.trim_end_matches('/'), host::TARGET);
    match version {
        None => Ok(format!("{base}/latest.json")),
        Some(v)
            if !v.is_empty()
                && v.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-+".contains(&b)) =>
        {
            Ok(format!("{base}/v/{v}.json"))
        }
        Some(v) => Err(Error::usage(format!("invalid version {v:?}"))),
    }
}

fn no_keys() -> Error {
    Error::verification(
        "this build has no baked release keys (CMUX_SERVER_RELEASE_KEYS at build time); refusing",
    )
}

fn envelope_url(manifest_url: &str) -> String {
    if let Some(stem) = manifest_url.strip_suffix(".json") {
        format!("{stem}.envelope.json")
    } else {
        format!("{manifest_url}.envelope.json")
    }
}

/// Fetches and applies the channel manifest (or `version`), preferring the hybrid
/// `cmux-signed-envelope` sibling (`*.envelope.json`) and falling back to legacy detached `.sig`
/// only on HTTP 404 before the one-way envelope ratchet arms.
fn apply_channel(
    ctx: &Context<'_>,
    args: &Args,
    layout: &Layout,
    cfg: &ServerConfig,
) -> Result<ApplyReport> {
    let version = args.value("version").map(str::to_owned).or_else(|| cfg.pinned_version());
    let base = channel_base(args.value("channel-url"));
    let channel = cfg.channel();
    let url = manifest_url(base, &channel, version.as_deref())?;
    if ctx.keys.is_empty() {
        return Err(no_keys());
    }
    ctx.with_fetcher(|fetcher| {
        let store = Store::new(layout);
        let env_url = envelope_url(&url);
        let outcome = match fetch_small(fetcher, &env_url, MANIFEST_LIMIT) {
            Ok(envelope) => {
                let request = ApplyEnvelopeRequest {
                    envelope: &envelope,
                    keys: &ctx.keys,
                    partners: &[],
                    channel: &channel,
                    running_cmux: &ctx.running_cmux,
                    roles: ROLES,
                    now_ms: ctx.now_ms,
                };
                store.apply_envelope_outcome(&request, fetcher)?
            }
            Err(err) if err.kind == ExitKind::NotFound => {
                store.require_legacy_allowed(&channel)?;
                let manifest = fetch_small(fetcher, &url, MANIFEST_LIMIT)?;
                let signature = fetch_small(fetcher, &format!("{url}.sig"), 1024)?;
                let request = ApplyRequest {
                    manifest: &manifest,
                    signature: &signature,
                    keys: &ctx.keys,
                    channel: &channel,
                    running_cmux: &ctx.running_cmux,
                    roles: ROLES,
                    now_ms: ctx.now_ms,
                };
                store.apply_outcome(&request, fetcher)?
            }
            Err(err) => return Err(err),
        };
        match outcome {
            ApplyOutcome::Applied(report) => Ok(report),
            ApplyOutcome::NeedsNewerCmux(staged) => Err(reexec_newer(ctx, args, layout, &staged)),
        }
    })
}

/// Decision SV-R2: exec the verified staged `cmux` once with the same
/// arguments, so an upgrade that needs a newer `cmux` goes on in it. The
/// staged binary was checked under the store lock, which is released now
/// (and every file is `O_CLOEXEC`). Returns
/// only when there is no exec: the "needs newer cmux" refusal (exit 4), or
/// the exec's own failure.
fn reexec_newer(ctx: &Context<'_>, args: &Args, layout: &Layout, staged: &StagedCmux) -> Error {
    let input = ReexecInput {
        layout,
        package: &staged.package,
        min_cmux_version: &staged.min_cmux_version,
        sequence: staged.sequence,
        manifest_sha256: &staged.manifest_sha256,
        guard: ctx.reexec_guard.as_deref(),
        args: &args.to_argv(),
    };
    let (binary, exec_args, marker) = match reexec::plan(&input) {
        ReexecPlan::Exec { binary, args, marker } => (binary, args, marker),
        ReexecPlan::Refuse(why) => return Error::rejected(why),
    };
    // Only a file of the package that passed the streaming SHA-256 and the
    // signed manifest runs; it was checked under the store lock, so GC
    // could not swap it in between.
    let program = match &staged.program {
        Ok(path) => path.clone(),
        Err(why) => return staged.refusal(&format!(" ({why}; expected {})", binary.as_str())),
    };
    // The canonical file runs, but argv[0] keeps the `…/bin/cmux` name: the
    // `cmux` binary picks its surface from argv[0], and a symlink target
    // named otherwise would flip `server` to the daemon lifecycle.
    let request = ExecRequest {
        program,
        arg0: binary.as_str().to_owned(),
        args: exec_args,
        env: vec![(reexec::GUARD_ENV.to_owned(), marker)],
    };
    ctx.exec.exec(&request)
}

/// `~/.local/bin/cmux` -> `<current>/bin/cmux`, unless something else is
/// there (then a warning; never clobbered).
fn ensure_shim(layout: &Layout, warnings: &mut Vec<String>) -> Result<()> {
    let shim = fsx::local(&layout.cli_shim);
    let target = fsx::local(&layout.current_cmux);
    match std::fs::read_link(&shim) {
        Ok(existing) if existing == target => return Ok(()),
        Ok(_) | Err(_) if fsx::exists_no_follow(&shim) => {
            warnings.push(format!("{} exists and is not our shim; left as is", shim.display()));
            return Ok(());
        }
        _ => {}
    }
    if let Some(dir) = shim.parent() {
        fsx::ensure_dir(dir, 0o755)?;
    }
    fsx::swap_symlink(&shim, &target)
}

fn report_json(report: &ApplyReport) -> Value {
    json!({
        "from": report.from, "to": report.to, "changed": report.changed,
        "reapply": report.reapply, "fetched": report.fetched, "store_hits": report.store_hits,
        "removed_profiles": report.removed_profiles, "removed_packages": report.removed_packages,
    })
}

pub fn install(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    if !args.positionals.is_empty() {
        return Err(Error::usage(
            "cmux server install ssh://HOST runs from the cmux CLI; this binary installs only here",
        ));
    }
    if args.has("user") && args.has("system") {
        return Err(Error::usage("--user and --system do not go together"));
    }
    if args.has("label") {
        return Err(Error::usage(
            "--label names a machine set up over ssh://; it does not go with an install here",
        ));
    }
    let layout = mutating_layout(ctx, args.has("system"))?;
    let mode = layout.mode;
    // Flags that ask for the signed store keep its refusals; without them a
    // machine with no published channel gets the session service.
    let store_flags = ["version", "channel", "channel-url", "system"].iter().any(|f| args.has(f));
    if args.has("yes") || args.has("nightly") {
        return Err(Error::usage("--yes and --nightly go with an ssh://HOST endpoint"));
    }
    if args.has("binary") || args.has("session-name") {
        if store_flags {
            return Err(Error::usage("--binary installs this binary; it takes no store flags"));
        }
        return super::session_service::install(ctx, args, &layout, None);
    }
    if ctx.keys.is_empty() {
        if store_flags {
            return Err(no_keys());
        }
        return super::session_service::install(ctx, args, &layout, Some(NO_CHANNEL));
    }
    if let Some(channel) = args.value("channel")
        && !valid_channel(channel)
    {
        return Err(Error::usage(format!("invalid channel {channel:?}")));
    }
    access::ensure(&access_policy(&layout), ctx.runner)?;
    // One service command at a time, for the whole install (Services::lock).
    let _service_lock = services(ctx, &layout)?.lock()?;
    // Every refusal (a foreign unit, an unsafe directory) before the store changes.
    services(ctx, &layout)?.preflight()?;
    let mut cfg = config(&layout)?;
    let (_, new_id) = cfg.ensure_install_id()?;
    let channel_changed = args.value("channel").is_some_and(|c| c != cfg.channel());
    if let Some(channel) = args.value("channel") {
        cfg.set_channel(channel);
    }
    let report = match apply_channel(ctx, args, &layout, &cfg) {
        Err(e) if e.kind == ExitKind::NotFound && !store_flags => {
            return super::session_service::install(ctx, args, &layout, Some(NO_CHANNEL));
        }
        result => result?,
    };
    // A rejected download or package cannot commit identity/channel intent.
    // Keep the previous configuration until the signed profile is installed.
    if new_id || channel_changed {
        cfg.save()?;
    }
    let mut warnings = Vec::new();
    ensure_shim(&layout, &mut warnings)?;
    let svc = Services { linger: !args.has("user"), ..services(ctx, &layout)? };
    // The service restarts for a new generation here, and for a changed
    // unit inside `install`.
    let service = svc.install(report.changed)?;
    warnings.extend(service.warnings.iter().cloned());
    let changed = report.changed || service.changed;
    let json = json!({
        "installed": true, "generation": report.to, "unit": service.unit, "changed": changed,
        "mode": host::mode_str(mode), "store": report_json(&report), "linger": service.linger,
        "restarted": service.restarted, "warnings": warnings,
    });
    let mut human = format!(
        "cmux server: generation {} ({}), unit {}{}\n",
        report.to,
        if changed { "changed" } else { "no change" },
        service.unit.display(),
        if service.restarted { ", restarted" } else { "" }
    );
    for w in &warnings {
        human.push_str(&format!("warning: {w}\n"));
    }
    Ok(Output::new(json, human))
}

/// The final backup before `--purge` (server.md 4.4): self-contained
/// (`-X stream`), because the WAL archive is deleted with the state.
fn final_backup(ctx: &Context<'_>, args: &Args, layout: &Layout) -> Result<Option<PathBuf>> {
    let cfg = config(layout)?;
    if !fsx::local(&layout.postgres_data()).join("PG_VERSION").is_file() {
        return Ok(None);
    }
    let pg = Postgres::open_existing(layout, ctx.runner, &cfg, &pg_options(args)).map_err(|e| {
        Error::new(
            e.kind,
            format!("cannot take the final backup ({e}); pass --no-backup to skip it"),
        )
    })?;
    let cwd = std::env::current_dir().map_err(|e| Error::io("current directory", e))?;
    let dest = final_backup_dest(&cwd, &fsx::local(&layout.state), ctx.now_ms)?;
    pg.ensure_cluster()?;
    let path = pg.basebackup(&dest, WalMethod::Stream)?;
    Ok(Some(path))
}

/// `<cwd>/cmux-server-final-backup-<stamp>`, refused when `cwd` is inside
/// the state directory that `--purge` is about to delete.
pub(super) fn final_backup_dest(cwd: &Path, state: &Path, now_ms: u64) -> Result<PathBuf> {
    let real = |p: &Path| std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    if real(cwd).starts_with(real(state)) {
        return Err(Error::rejected(format!(
            "the final backup would land in {}, which --purge deletes; run from another directory",
            cwd.display()
        )));
    }
    Ok(cwd.join(format!("cmux-server-final-backup-{}", utc_stamp(now_ms))))
}

/// The pid in `postmaster.pid` when that process is alive.
fn live_postmaster(layout: &Layout) -> Option<u32> {
    let text =
        std::fs::read_to_string(fsx::local(&layout.postgres_data()).join("postmaster.pid")).ok()?;
    let pid: u32 = text.lines().next()?.trim().parse().ok()?;
    sys::process_alive(pid).then_some(pid)
}

/// Runs before anything is removed. A live postmaster that this command
/// cannot stop (no Postgres binaries, or system mode) blocks `--purge`,
/// which would delete its data directory under it; without `--purge` it is
/// left running and reported.
fn postgres_guard(
    ctx: &Context<'_>,
    args: &Args,
    layout: &Layout,
    purge: bool,
) -> Result<Option<String>> {
    let Some(pid) = live_postmaster(layout) else { return Ok(None) };
    let cfg = config(layout)?;
    let Err(e) = Postgres::open_existing(layout, ctx.runner, &cfg, &pg_options(args)) else {
        return Ok(None);
    };
    let message = format!("Postgres (pid {pid}) is running and this command cannot stop it ({e})");
    if purge {
        return Err(Error::rejected(format!("{message}; stop it first or pass --pg-bin <dir>")));
    }
    Ok(Some(format!("{message}; it is left running")))
}

fn stop_postgres(ctx: &Context<'_>, args: &Args, layout: &Layout) -> Result<()> {
    if !fsx::local(&layout.postgres_data()).join("PG_VERSION").is_file() {
        return Ok(());
    }
    let cfg = config(layout)?;
    match Postgres::open_existing(layout, ctx.runner, &cfg, &pg_options(args)) {
        Ok(pg) => pg.stop().map(|_| ()),
        // `postgres_guard` already refused or reported a live cluster that
        // this command cannot stop.
        Err(_) => Ok(()),
    }
}

pub fn uninstall(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    if !args.positionals.is_empty() {
        return Err(Error::usage(
            "cmux server uninstall ssh://HOST runs from the cmux CLI; this binary uninstalls only here",
        ));
    }
    let layout = mutating_layout(ctx, false)?;
    let mut svc = services(ctx, &layout)?;
    // One service command at a time, for the whole uninstall, store and
    // state removal included (Services::lock).
    let _service_lock = svc.lock()?;
    let session = super::session_service::installed(&svc);
    // A session service is checked, renewed and stopped as the session unit
    // cmux renders, not the store's unit (the same file name).
    svc.session = super::session_service::installed_host(ctx, &svc);
    // Uninstall ends the session's terminals: in one of them, it would end
    // its own shell, and itself (SIGHUP), halfway through.
    if let (Some(host), Some(socket)) = (&svc.session, &ctx.terminal_socket) {
        use crate::service::TerminalSession;
        match crate::service::terminal_session(socket, &host.session) {
            TerminalSession::Other => {}
            TerminalSession::This => {
                return Err(Error::rejected(format!(
                    "this command runs in a terminal of session {:?}, and uninstall ends that session's terminals (this one too, before it could finish); nothing was changed. Run it from a terminal outside that session (another app's terminal, or a plain ssh login)",
                    host.session
                )));
            }
            TerminalSession::Unknown => {
                return Err(Error::rejected(format!(
                    "this command runs in a cmux terminal whose daemon listens on {} (not a default socket path), so cmux cannot tell whether it is a terminal of session {:?}, whose terminals uninstall ends (this one too, before it could finish); nothing was changed. Run it from a terminal outside cmux (another app's terminal, or a plain ssh login)",
                    socket.display(),
                    host.session
                )));
            }
        }
    }
    // A unit cmux did not write (or one systemd loads from elsewhere): stop,
    // disable, remove and purge nothing, not even the store or state a
    // service of that name might use.
    if let Some(path) = svc.foreign_units()?.first() {
        return Err(Error::rejected(format!(
            "{} was not written by cmux, so cmux leaves it, and everything it may use, alone; nothing was changed. Remove that unit yourself first if you want cmux server uninstalled",
            path.display()
        )));
    }
    let purge = args.has("purge");
    let warning = postgres_guard(ctx, args, &layout, purge)?;
    let backup =
        if purge && !args.has("no-backup") { final_backup(ctx, args, &layout)? } else { None };
    let warnings: Vec<String> = warning.into_iter().collect();
    let mut removed: Vec<PathBuf> = svc.uninstall()?;
    let notes = match &session {
        Some(unit) => super::session_service::uninstall_notes(&svc, unit),
        None => Vec::new(),
    };
    stop_postgres(ctx, args, &layout)?;
    let shim = fsx::local(&layout.cli_shim);
    if std::fs::read_link(&shim).is_ok_and(|t| t == fsx::local(&layout.current_cmux)) {
        fsx::remove_tree(&shim)?;
        removed.push(shim);
    }
    let store = Store::new(&layout);
    store.remove_all()?;
    removed.extend([store.store, store.profiles, store.current]);
    let state = fsx::local(&layout.state);
    let kept_state = if purge {
        fsx::remove_tree(&state)?;
        fsx::remove_tree(&fsx::local(&layout.config_file))?;
        removed.push(state);
        None
    } else {
        Some(state)
    };
    let json = json!({
        "removed": removed, "kept_state": kept_state, "backup": backup, "warnings": warnings,
        "notes": notes,
    });
    let mut human = String::from("cmux server: uninstalled\n");
    for w in &warnings {
        human.push_str(&format!("warning: {w}\n"));
    }
    for note in &notes {
        human.push_str(&format!("  {note}\n"));
    }
    if let Some(path) = &kept_state {
        human.push_str(&format!("kept state: {}\n", path.display()));
    }
    if let Some(path) = &backup {
        human.push_str(&format!("final backup: {}\n", path.display()));
    }
    Ok(Output::new(json, human))
}

fn postgres_state(layout: &Layout) -> &'static str {
    let data = fsx::local(&layout.postgres_data());
    match (data.join("PG_VERSION").is_file(), data.join("postmaster.pid").is_file()) {
        (false, _) => "absent",
        (true, true) => "running",
        (true, false) => "stopped",
    }
}

pub fn status(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    if args.has("binary-only") {
        return Ok(super::binary::status(ctx));
    }
    let layout = layout(ctx, false)?;
    let cfg = config(&layout)?;
    let store = Store::new(&layout);
    let generation = store.current_generation();
    let entries = store.current_entries().unwrap_or_default();
    let version = entries.iter().find(|e| e.name == "cmux").map(|e| e.version.clone());
    let svc = services(ctx, &layout)?;
    let service = svc.state();
    let session = super::session_service::installed(&svc);
    let last = store.last_applied()?.map(|a| a.sequence);
    let json = json!({
        "enabled": service.installed && service.active != Some(false), "mode": host::mode_str(layout.mode),
        "store": {"generation": generation, "version": version, "channel": cfg.channel(),
            "pinned": cfg.pinned_version(), "generations": store.generations(),
            "last_applied_sequence": last, "packages": entries},
        "service": {"installed": service.installed, "active": service.active, "enabled": service.enabled,
            "session": session.as_ref().map(|u| json!({"binary": u.binary, "session": u.session}))},
        "postgres": {"port": cfg.postgres_port(), "state": postgres_state(&layout)},
        "roles": [], "apps": [], "alerts": [], "pairing": super::pairing::app_view(ctx),
    });
    let mut human = format!(
        "cmux server ({})\n  generation: {}\n  version:    {}\n  channel:    {}{}\n  service:    {}\n  postgres:   {} (port {})\n",
        host::mode_str(layout.mode),
        generation.map_or("none".to_owned(), |g| g.to_string()),
        version.as_deref().unwrap_or("-"),
        cfg.channel(),
        cfg.pinned_version().map(|v| format!(" (pinned {v})")).unwrap_or_default(),
        match service.active {
            Some(true) => "active",
            Some(false) => "inactive",
            None => "unknown",
        },
        postgres_state(&layout),
        cfg.postgres_port().map_or("-".to_owned(), |p| p.to_string()),
    );
    if let Some(unit) = &session {
        human.push_str(&format!("  session:    {} ({})\n", unit.session, unit.binary));
    }
    Ok(Output::new(json, human))
}

/// `server up`: starts the installed service and keeps it started across logins and
/// boots. A server that is not installed is refused: `server install` writes the units.
pub fn up(ctx: &Context<'_>, _args: &Args) -> Result<Output> {
    set_running(ctx, true)
}

/// `server down`: stops the service and keeps it stopped across logins and boots; the
/// install, its state and its databases stay. `server up` starts it again.
pub fn down(ctx: &Context<'_>, _args: &Args) -> Result<Output> {
    set_running(ctx, false)
}

fn set_running(ctx: &Context<'_>, on: bool) -> Result<Output> {
    let layout = mutating_layout(ctx, false)?;
    let svc = services(ctx, &layout)?;
    if !svc.state().installed {
        return Err(Error::rejected(
            "the server is not installed; run `cmux server install` first",
        ));
    }
    if on {
        svc.start()?;
    } else {
        svc.stop()?;
    }
    let state = svc.state();
    let json = json!({"enabled": on, "service": {"installed": state.installed, "active": state.active,
        "enabled": state.enabled}});
    Ok(Output::new(json, if on { "cmux server: started\n" } else { "cmux server: stopped\n" }))
}

fn restart_if(ctx: &Context<'_>, layout: &Layout, changed: bool) -> Result<Vec<String>> {
    if !changed {
        return Ok(Vec::new());
    }
    let svc = services(ctx, layout)?;
    if !svc.state().installed {
        return Ok(Vec::new());
    }
    svc.restart()?;
    Ok(vec!["cmux-server".to_owned()])
}

pub fn upgrade(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    let layout = mutating_layout(ctx, false)?;
    if args.has("generation") && args.has("version") {
        return Err(Error::usage("pass --version or --generation, not both"));
    }
    let (from, to, changed) = match args.number("generation")? {
        Some(g) => {
            let flip = Store::new(&layout).switch_to(g)?;
            (flip.from, flip.to, flip.from != Some(flip.to))
        }
        None => {
            // The store root and the state directory (`updater.json`) with
            // their modes, or refused when wider (decision SV-R4).
            access::ensure(&access_policy(&layout), ctx.runner)?;
            let report = apply_channel(ctx, args, &layout, &config(&layout)?)?;
            (report.from, report.to, report.changed)
        }
    };
    let restarted = restart_if(ctx, &layout, changed)?;
    let json = json!({"from": from, "to": to, "restarted": restarted});
    let human = format!(
        "cmux server: generation {} -> {to}{}\n",
        from.map_or("none".to_owned(), |g| g.to_string()),
        if restarted.is_empty() { "" } else { " (restarted)" }
    );
    Ok(Output::new(json, human))
}

pub fn rollback(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    let layout = mutating_layout(ctx, false)?;
    let flip = Store::new(&layout).rollback(args.number("generation")?)?;
    restart_if(ctx, &layout, flip.from != Some(flip.to))?;
    let json = json!({"from": flip.from, "to": flip.to});
    let human = format!(
        "cmux server: rolled back {} -> {}\n",
        flip.from.map_or("none".to_owned(), |g| g.to_string()),
        flip.to
    );
    Ok(Output::new(json, human))
}

pub fn pin(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    let layout = mutating_layout(ctx, false)?;
    let mut cfg = config(&layout)?;
    let pinned = match (args.positionals.first(), args.has("clear")) {
        (Some(_), true) | (None, false) => {
            return Err(Error::usage("usage: cmux server pin <version> | --clear"));
        }
        (Some(v), false) => {
            cmux_server_core::manifest::SemVer::parse(v)
                .ok_or_else(|| Error::usage(format!("invalid version {v:?}")))?;
            Some(v.clone())
        }
        (None, true) => None,
    };
    cfg.set_pinned_version(pinned.as_deref());
    cfg.save()?;
    let human = match &pinned {
        Some(v) => format!("cmux server: pinned {v}\n"),
        None => "cmux server: pin cleared\n".to_owned(),
    };
    Ok(Output::new(json!({"pinned": pinned}), human))
}

/// `cmux server logs [--lines N | -n N] [--follow | -f]`: the service's log. On Linux
/// the unit's journal (`journalctl`), on macOS the LaunchAgent's log file.
pub fn logs(ctx: &Context<'_>, args: &Args) -> Result<Output> {
    let layout = layout(ctx, false)?;
    let lines: u32 = match args.value("lines") {
        None => 100,
        Some(text) => {
            text.parse().ok().filter(|n| (1..=1_000_000).contains(n)).ok_or_else(|| {
                Error::usage(format!("--lines takes a number from 1 to 1000000, not {text:?}"))
            })?
        }
    };
    let follow = args.has("follow");
    let lines_text = lines.to_string();
    let (program, mut argv): (PathBuf, Vec<String>) = match &layout.service {
        ServiceKind::SystemdUser { .. } | ServiceKind::SystemdSystem { .. } => {
            let program = find_program("journalctl").ok_or_else(|| {
                Error::rejected(
                    "journalctl is not on PATH; the service logs to the systemd journal",
                )
            })?;
            let mut argv = Vec::new();
            if matches!(layout.service, ServiceKind::SystemdUser { .. }) {
                argv.push("--user".to_owned());
            }
            argv.extend(
                ["--unit", SYSTEMD_UNIT, "--lines", &lines_text, "--no-pager"].map(str::to_owned),
            );
            if follow {
                argv.push("--follow".to_owned());
            }
            (program, argv)
        }
        ServiceKind::LaunchAgent { .. } => {
            let log = fsx::local(&layout.logs().join("server.log"));
            if !follow {
                let text = match std::fs::read_to_string(&log) {
                    Ok(text) => text,
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
                    Err(e) => return Err(Error::io(log.display(), e)),
                };
                let all: Vec<&str> = text.lines().collect();
                let tail = all.get(all.len().saturating_sub(lines as usize)..).unwrap_or_default();
                let mut human = tail.join("\n");
                if !human.is_empty() {
                    human.push('\n');
                }
                return Ok(Output::new(json!({"log": log, "lines": tail}), human));
            }
            let program = PathBuf::from("/usr/bin/tail");
            (program, vec!["-n".to_owned(), lines_text, "-F".to_owned(), log.display().to_string()])
        }
        other => {
            return Err(Error::rejected(format!("no service log for {other:?} on this build")));
        }
    };
    if args.json {
        argv.retain(|a| a != "--follow");
        argv.extend(["--output".to_owned(), "cat".to_owned()]);
        let out = ctx.runner.check(&crate::process::Cmd::new(&program).args(&argv))?;
        let text = out.stdout_text();
        let lines: Vec<&str> = text.lines().collect();
        return Ok(Output::new(json!({"unit": SYSTEMD_UNIT, "lines": lines}), String::new()));
    }
    let arg0 = program.display().to_string();
    Err(ctx.exec.exec(&ExecRequest { program, arg0, args: argv, env: Vec::new() }))
}

fn find_program(name: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .chain(["/usr/bin", "/bin"].map(PathBuf::from))
        .map(|dir| dir.join(name))
        .find(|candidate| candidate.is_file())
}

#[cfg(test)]
#[path = "lifecycle_egress_tests.rs"]
mod egress_tests;
