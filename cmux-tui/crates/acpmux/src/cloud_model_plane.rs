//! A Cloud machine's model route for every agent acpmux starts there.
//!
//! The image bakes `/etc/cmux/model-plane.env` (root-owned, the same bytes on every machine,
//! web/services/coderouter/vmGuestEnv.ts): base URLs at the coderouter edge alias
//! (`https://coderouter.cmux.internal`) and the public placeholder key. The machine's edge rule
//! (cmux-platform CoderouterEdge) adds the per-machine token, so the guest holds no provider
//! login and the Mac copies none to it.
//!
//! A login shell sources that file (agent-config.sh), but it sets Claude's pair aside for its
//! terminal launcher, and acpmux's own process (a systemd user unit) never sources it. A
//! remote-origin launch (`apply_remote_tokio`) gets no provider variables at all. So an agent
//! acpmux started had no base URL and no key: Claude said "Not logged in" and never reached the
//! edge. Every harness spawn on a Cloud machine therefore gets the file's variables for each name
//! it does not already have: the daemon's own env, the login shell, a profile, preset, session
//! or bound route still win, and a route's unset list still removes them.
//!
//! Only the file's fixed names are read, never a token: a value that looks like one (a route
//! token or a JWT) drops the file, as does a file that is not root's or is writable by others.

use std::collections::BTreeMap;
use std::net::ToSocketAddrs as _;
use std::path::Path;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Where the image keeps the model route.
pub const PLANE_FILE: &str = "/etc/cmux/model-plane.env";
/// The public placeholder agents send; the edge swaps in the machine's token.
pub const PLACEHOLDER: &str = "cmux-vm-edge-placeholder";
/// The names the file may set; anything else in it is ignored.
pub const KEYS: [&str; 5] = [
    "OPENAI_BASE_URL",
    "OPENAI_API_KEY",
    "CMUX_CODEROUTER_URL",
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_API_KEY",
];

/// Why the file gave no route.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Problem {
    Missing,
    /// Not a regular file owned by root and writable only by it.
    Untrusted,
    /// A token-shaped value, a base URL that is not https, or no base URL at all.
    Invalid,
}

impl Problem {
    pub fn word(self) -> &'static str {
        match self {
            Problem::Missing => "missing",
            Problem::Untrusted => "untrusted",
            Problem::Invalid => "invalid",
        }
    }
}

/// `export NAME='value'` lines as `renderVmGuestModelPlaneEnvFile` writes them (a `'\''` inside
/// a value is a quote). Lines in any other shape, and names outside [`KEYS`], are skipped.
pub fn parse(text: &str) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for line in text.lines() {
        let line = line.trim();
        let Some(rest) = line.strip_prefix("export ") else { continue };
        let Some((name, quoted)) = rest.split_once('=') else { continue };
        if !KEYS.contains(&name) {
            continue;
        }
        let Some(value) = unquote(quoted) else { continue };
        if !value.is_empty() {
            out.insert(name.to_owned(), value);
        }
    }
    out
}

fn unquote(quoted: &str) -> Option<String> {
    let inner = quoted.strip_prefix('\'')?.strip_suffix('\'')?;
    // A quote other than the `'\''` escape is not this file's shape.
    (!inner.replace("'\\''", "").contains('\'')).then(|| inner.replace("'\\''", "'"))
}

fn token_shaped(value: &str) -> bool {
    let jwt = value.split('.').count() == 3 && value.starts_with("eyJ");
    value.contains("crt_") || jwt || value.contains("sk-ant-") || value.contains("sk-proj-")
}

/// The file's variables, checked: every base URL https, no token-shaped value, both base URLs there.
pub fn validate(vars: BTreeMap<String, String>) -> Result<BTreeMap<String, String>, Problem> {
    if vars.values().any(|v| token_shaped(v)) {
        return Err(Problem::Invalid);
    }
    let https = |k: &str| vars.get(k).is_some_and(|v| v.starts_with("https://"));
    if !https("ANTHROPIC_BASE_URL") || !https("OPENAI_BASE_URL") {
        return Err(Problem::Invalid);
    }
    if vars.get("CMUX_CODEROUTER_URL").is_some_and(|v| !v.starts_with("https://")) {
        return Err(Problem::Invalid);
    }
    Ok(vars)
}

/// The route in `path`. `require_root`: the file must be root's and writable only by root (the
/// image's), never a symlink.
pub fn read_at(path: &Path, require_root: bool) -> Result<BTreeMap<String, String>, Problem> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(_) => return Err(Problem::Missing),
    };
    if !meta.is_file() || meta.len() > 64 * 1024 {
        return Err(Problem::Untrusted);
    }
    #[cfg(unix)]
    if require_root {
        use std::os::unix::fs::MetadataExt as _;
        if meta.uid() != 0 || meta.mode() & 0o022 != 0 {
            return Err(Problem::Untrusted);
        }
    }
    #[cfg(not(unix))]
    let _ = require_root;
    let text = std::fs::read_to_string(path).map_err(|_| Problem::Untrusted)?;
    validate(parse(&text))
}

/// This machine's route: the image file's on a Cloud VM where its host resolves, nothing
/// elsewhere. Read on every call (a few hundred bytes), so a `cmux host update` that rewrites it
/// applies to the next spawn.
///
/// Every image bakes the file, but `coderouter.cmux.internal` resolves only where the backend
/// installs the machine's edge rule: development. Staging and production install none, so there
/// the route pointed every agent at a host that does not exist and took over from the person's
/// own sign-in (every Cloud journey on staging after #40159, cmux-platform#1442). A route whose
/// host does not resolve is therefore no route, the rule `claude_cloud_auth::team_pair` and
/// `codex_cloud_auth::own_reason` already apply to the team origin.
pub fn machine_plane() -> BTreeMap<String, String> {
    if !crate::cloud_host::is_cloud_vm() {
        return BTreeMap::new();
    }
    let plane = read_at(Path::new(PLANE_FILE), true).unwrap_or_default();
    where_resolves(plane, plane_host_resolves)
}

/// `plane` whole when every host its base URLs name resolves (`resolves`, asked once per host),
/// else nothing.
pub fn where_resolves(
    plane: BTreeMap<String, String>,
    resolves: impl Fn(&str) -> bool,
) -> BTreeMap<String, String> {
    let hosts = plane_hosts(&plane);
    if hosts.is_empty() || hosts.iter().any(|host| !resolves(host)) {
        return BTreeMap::new();
    }
    plane
}

/// The names in [`KEYS`] that hold a base URL.
const BASE_URLS: [&str; 3] = ["ANTHROPIC_BASE_URL", "OPENAI_BASE_URL", "CMUX_CODEROUTER_URL"];

/// The host (with its port, if any) of an `https://` URL, as `claude_cloud_auth::team_pair`
/// reads the team origin's.
fn origin_host(url: &str) -> &str {
    url.trim_start_matches("https://").split(['/', '?', '#']).next().unwrap_or("")
}

/// Whether two `https://` URLs name the same non-empty host (and port), whatever their paths.
pub fn same_host(a: &str, b: &str) -> bool {
    a.starts_with("https://")
        && b.starts_with("https://")
        && !origin_host(a).is_empty()
        && origin_host(a).eq_ignore_ascii_case(origin_host(b))
}

/// How long one spawn waits for the resolver before it starts without the route.
const RESOLVE_WAIT: Duration = Duration::from_secs(5);
/// How long "it resolves" is reused, so a burst of spawns asks the resolver once.
const ANSWER_REUSE: Duration = Duration::from_secs(60);
/// How long "it does not resolve" is reused: a burst only. The edge's name can start resolving a
/// moment after the machine binds (cmux-platform CloudCore.ts checkEdgeDns resets and kicks the
/// guest's resolver then), and an agent started without the route keeps none for its whole life,
/// so a "no" held for a minute signed out every agent started in that minute (production
/// 2026-11-26 21:46 UTC, vm_c2229ccc0ebaabe2a575: both agents not edge-routed on a fresh create;
/// cloud-chat-replies: "This Cloud machine's Claude has no model route").
const NO_REUSE: Duration = Duration::from_secs(2);
/// How long "the resolver did not answer" is reused: a hung resolver costs one wait per burst of
/// spawns, not one per spawn.
const NO_ANSWER_REUSE: Duration = Duration::from_secs(10);

/// One remembered resolver answer for one host.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Answer {
    host: String,
    until: Instant,
    resolves: bool,
}

impl Answer {
    /// `resolved`: the resolver's answer, `None` when it gave none within [`RESOLVE_WAIT`].
    fn new(host: &str, now: Instant, resolved: Option<bool>) -> Self {
        let (resolves, reuse) = match resolved {
            Some(true) => (true, ANSWER_REUSE),
            Some(false) => (false, NO_REUSE),
            None => (false, NO_ANSWER_REUSE),
        };
        Answer { host: host.to_owned(), until: now + reuse, resolves }
    }

    /// The answer for `host` at `now`, while it is still reused.
    fn reused(&self, host: &str, now: Instant) -> Option<bool> {
        (self.host == host && now < self.until).then_some(self.resolves)
    }
}

static CACHE: Mutex<Option<Answer>> = Mutex::new(None);

fn cache() -> std::sync::MutexGuard<'static, Option<Answer>> {
    CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// One lookup of `host`, never from the cache, waiting at most [`RESOLVE_WAIT`]; its answer is
/// kept for the next spawns ([`Answer`]). The target is `codex_cloud_auth::lookup_target`'s; the
/// lookup is blocking (spawns fill their env synchronously), so it runs on its own thread.
fn lookup_now(host: &str) -> bool {
    let target = crate::codex_cloud_auth::lookup_target(host.to_owned());
    let (tx, rx) = std::sync::mpsc::channel();
    let lookup = std::thread::Builder::new().name("model-plane-resolve".into()).spawn(move || {
        let ok = target.to_socket_addrs().is_ok_and(|mut addrs| addrs.next().is_some());
        let _ = tx.send(ok);
    });
    if lookup.is_err() {
        return false;
    }
    let now = Instant::now();
    let answer = Answer::new(host, now, rx.recv_timeout(RESOLVE_WAIT).ok());
    let ok = answer.resolves;
    *cache() = Some(answer);
    let mut since = missing_since();
    *since = missing_after(*since, ok);
    ok
}

/// When something that waits for the route first found it missing (a start, [`start_host_resolves`],
/// or a turn that failed with no route, [`route_arrives`]), cleared once any lookup resolves. The
/// [`ROUTE_WAIT`] runs from here: once per outage, not once per failed turn.
///
/// A lookup that does not wait (a spawn's fill, a model probe as the daemon starts) never starts it:
/// a Cloud spare probes its agents at boot, hours before it is claimed and gets its edge rule, and
/// that boot-time "no" spent the whole wait, so the first Codex start after the claim made one
/// lookup and was refused `team-unreachable`, while the next start a few seconds later resolved
/// (Cloud move matrix runs 48478844216 and 48526461356, move #1 only, on two Macs).
static MISSING_SINCE: Mutex<Option<Instant>> = Mutex::new(None);

fn missing_since() -> std::sync::MutexGuard<'static, Option<Instant>> {
    MISSING_SINCE.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The route's missing-since after a lookup: a "yes" clears it, a "no" leaves it as it was (only
/// a wait starts it, [`MISSING_SINCE`]).
fn missing_after(since: Option<Instant>, resolves: bool) -> Option<Instant> {
    if resolves { None } else { since }
}

/// What is left at `now` of a `wait` that began when the route was first found missing (`since`,
/// or `now` when this is the first sign): the whole wait once, then less, then none. Production
/// app-chat-production 2026-11-27 (runs 46003837951, vm_fbec1b5f122f8fb9017b): the moved chat's
/// first prompt answered "has no model route" after 20.8 s (24.3 s at 12:44Z), the fresh 20 s
/// wait again on a machine whose route had been missing since its first chat minutes before,
/// while the same failure on the Mac answered in 2.5 s.
pub fn wait_left(since: Option<Instant>, now: Instant, wait: Duration) -> Duration {
    (since.unwrap_or(now) + wait).saturating_duration_since(now)
}

/// Whether `host` resolves here, from a short cache ([`Answer`]), else [`lookup_now`].
pub(crate) fn plane_host_resolves(host: &str) -> bool {
    if let Some(ok) = cache().as_ref().and_then(|answer| answer.reused(host, Instant::now())) {
        return ok;
    }
    lookup_now(host)
}

/// How long a turn that failed with no model route waits for the machine's route to resolve
/// ([`route_arrives`]) on a machine up less than [`YOUNG_MACHINE`]: the provider's edge rule for a
/// machine made a moment ago. On an older machine the route is asked once: one that has not come
/// by then is not coming, and its Sign in shows at once.
pub const ROUTE_WAIT: Duration = Duration::from_secs(20);
/// A machine up less than this may still be getting its edge rule.
pub const YOUNG_MACHINE: Duration = Duration::from_secs(10 * 60);
/// The pause between two lookups of [`route_arrives`].
const ROUTE_STEP: Duration = Duration::from_secs(2);

/// The hosts the image's route names (`/etc/cmux/model-plane.env`, trusted only as root's), or
/// none: this machine was given no route to wait for.
pub fn image_plane_hosts() -> Vec<String> {
    if !crate::cloud_host::is_cloud_vm() {
        return Vec::new();
    }
    plane_hosts(&read_at(Path::new(PLANE_FILE), true).unwrap_or_default())
}

/// The base URL hosts of `plane`, each once; empty when one names no host.
pub fn plane_hosts(plane: &BTreeMap<String, String>) -> Vec<String> {
    let mut hosts: Vec<String> = BASE_URLS
        .iter()
        .filter_map(|key| plane.get(*key))
        .map(|url| origin_host(url).to_owned())
        .collect();
    hosts.sort_unstable();
    hosts.dedup();
    if hosts.iter().any(String::is_empty) {
        return Vec::new();
    }
    hosts
}

/// How long this machine has been up (`/proc/uptime`), or None where that does not read.
pub fn machine_uptime() -> Option<Duration> {
    let text = std::fs::read_to_string("/proc/uptime").ok()?;
    let secs: f64 = text.split_whitespace().next()?.parse().ok()?;
    secs.is_finite().then(|| Duration::from_secs_f64(secs.max(0.0)))
}

/// How long [`route_arrives`] may wait on a machine up `uptime`: [`ROUTE_WAIT`] while young, else
/// none (one round of lookups).
pub fn route_wait_for(uptime: Option<Duration>) -> Duration {
    match uptime {
        Some(up) if up < YOUNG_MACHINE => ROUTE_WAIT,
        _ => Duration::ZERO,
    }
}

/// Whether every one of `hosts` resolves within `wait`: `resolves` asked for each until all do,
/// `sleep` between rounds, `clock` the time since the first. No hosts: false (no route to wait for).
pub fn arrives_within(
    hosts: &[String],
    wait: Duration,
    mut resolves: impl FnMut(&str) -> bool,
    mut sleep: impl FnMut(Duration),
    clock: impl Fn() -> Duration,
) -> bool {
    if hosts.is_empty() {
        return false;
    }
    loop {
        if hosts.iter().all(|host| resolves(host)) {
            return true;
        }
        let spent = clock();
        if spent >= wait {
            return false;
        }
        sleep(ROUTE_STEP.min(wait - spent));
    }
}

/// What the provider wrote about this machine's edge rule (`CMUX_EDGE_RULE` in the delivered
/// `~/.config/cmux/machine.env`, cmux-platform CoderouterEdge): `none` means no rule is coming
/// (production gives a route only to gateway-mode teams), so a missing route is asked once, not
/// waited [`ROUTE_WAIT`] for. Unset, `pending` or any other word keeps today's wait.
///
/// Production move-to-cloud probe 2026-12-04 (run 47328022991): the moved chat's first prompt
/// answered "model route is unavailable" after 22.8 s, 20 s of it this wait for a rule the
/// machine was never going to get.
pub fn edge_rule_refused(machine_env: &str) -> bool {
    machine_env
        .lines()
        .filter_map(|line| line.trim().strip_prefix("export CMUX_EDGE_RULE="))
        .filter_map(unquote)
        .last()
        .is_some_and(|rule| rule.trim() == "none")
}

/// [`edge_rule_refused`] for this machine's delivered file; false where it does not read (a
/// file not owned by the home's owner, or open to others, is not trusted to say anything).
fn no_edge_rule_coming() -> bool {
    let Some(home) =
        std::env::var_os("HOME").map(std::path::PathBuf::from).filter(|path| path.is_absolute())
    else {
        return false;
    };
    let path = home.join(".config/cmux/machine.env");
    let Ok(meta) = std::fs::symlink_metadata(&path) else { return false };
    if !meta.is_file() || meta.len() > 64 * 1024 {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt as _;
        let Ok(home_meta) = std::fs::metadata(&home) else { return false };
        if meta.uid() != home_meta.uid() || meta.mode() & 0o077 != 0 {
            return false;
        }
    }
    std::fs::read_to_string(&path).is_ok_and(|text| edge_rule_refused(&text))
}

/// The wait a missing route gets: `wait`, or none once the provider said no rule is coming.
pub fn wait_unless_refused(wait: Duration, refused: bool) -> Duration {
    if refused { Duration::ZERO } else { wait }
}

/// Whether the image's model route resolves now, waiting for it as [`route_wait_for`] says:
/// fresh lookups ([`lookup_now`]), so a "no" the cache held since the spawn does not answer, and
/// a "yes" is kept, so the agent's restart gets the route. Blocking: call off the runtime.
///
/// The wait is the machine's, not the turn's ([`wait_left`]): it runs from the first sign the route
/// was missing, so a later failed turn waits only for what is left of it. Once it is spent, the
/// round asks through the burst cache ([`plane_host_resolves`]): a hung resolver this turn's own
/// spawn just asked is not asked again for [`NO_ANSWER_REUSE`].
pub fn route_arrives() -> bool {
    let hosts = image_plane_hosts();
    if hosts.is_empty() {
        return false;
    }
    let began = Instant::now();
    let since = *missing_since().get_or_insert(began);
    let wait = wait_left(
        Some(since),
        began,
        wait_unless_refused(route_wait_for(machine_uptime()), no_edge_rule_coming()),
    );
    let resolves: fn(&str) -> bool = if wait.is_zero() { plane_host_resolves } else { lookup_now };
    arrives_within(&hosts, wait, resolves, std::thread::sleep, || began.elapsed())
}

/// Whether an explicit Claude team start's origin `host` resolves, waiting for it on a young
/// machine as a failed turn does ([`route_arrives`]): the same machine-wide wait, fresh lookups.
/// A single lookup refused the start of a machine made a moment ago, before the provider's edge
/// rule for it came, and the start deleted the machine (`claude.team.host_unresolved`: production
/// replies probe runs 46263726369 and 46318143325, 2026-11-29, `chat-78b7d832b08e45d9`), while the
/// team and primed rows' older machines resolved the same origin in the same run.
///
/// A start waits whatever the machine's uptime: a claimed spare has been up for well over
/// [`YOUNG_MACHINE`] but gets its edge rule when it is claimed, not when it boots, so a start
/// gated on uptime made one lookup, missed, and was refused with `claude.cloud.no_route`
/// (production primed replies probe, 2026-12-01 from 07:39Z, `base_url_source: missing` with
/// `model_plane.state: ok`). The wait is machine-wide ([`missing_since`]), paid once per machine.
pub async fn start_host_resolves(host: String) -> bool {
    tokio::task::spawn_blocking(move || {
        let began = Instant::now();
        let since = *missing_since().get_or_insert(began);
        let wait =
            wait_left(Some(since), began, wait_unless_refused(ROUTE_WAIT, no_edge_rule_coming()));
        arrives_within(&[host], wait, lookup_now, std::thread::sleep, || began.elapsed())
    })
    .await
    .unwrap_or(false)
}

/// Claude's half of the route: the pair an own-mode Claude must never get from it.
pub const CLAUDE_PAIR: [&str; 2] = ["ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY"];

/// The image's route as its file names it, whether or not its host resolves yet; nothing off a
/// Cloud VM. For dropping the route, never for filling it: a young machine's edge name can start
/// resolving between a spawn's drop and its fill (each asks [`machine_plane`] on its own, and a
/// "no" is reused for [`NO_REUSE`] only), so a drop that read the resolved route kept nothing
/// while the fill a moment later added the pair (cloud-journey-prod run 46220269847).
pub fn image_plane() -> BTreeMap<String, String> {
    if !crate::cloud_host::is_cloud_vm() {
        return BTreeMap::new();
    }
    read_at(Path::new(PLANE_FILE), true).unwrap_or_default()
}

/// Whether Claude signs in on its own on this owner Cloud machine: `CMUX_CLAUDE_AUTH=own` in the
/// daemon's env, or `cr use`'s recorded choice `own` (also what a claim with the team's gateway
/// mode off records) with no `CMUX_CLAUDE_AUTH=team` pin.
pub fn claude_chose_own() -> bool {
    let root = Path::new("/");
    if !crate::cloud_host::is_cloud_vm() || !crate::codex_cloud_auth::owner_cloud_image_at(root) {
        return false;
    }
    let pin = std::env::var("CMUX_CLAUDE_AUTH").ok();
    let home = std::env::var_os("HOME").map(std::path::PathBuf::from).or_else(dirs::home_dir);
    let recorded = home.and_then(|home| {
        std::fs::read_to_string(home.join(crate::codex_cloud_auth::CHOICE_DIR).join("claude")).ok()
    });
    chooses_own(pin.as_deref(), recorded.as_deref())
}

/// [`claude_chose_own`]'s rule, pure: `pin` is `CMUX_CLAUDE_AUTH`, `recorded` the choice file.
pub fn chooses_own(pin: Option<&str>, recorded: Option<&str>) -> bool {
    match pin.map(str::trim) {
        Some("own") => true,
        Some("team") => false,
        _ => recorded.and_then(|text| text.lines().next()).is_some_and(|line| line.trim() == "own"),
    }
}

/// The part of `plane` every fill may add: all of it, less [`CLAUDE_PAIR`] when Claude chose own
/// (`claude_own`). Every harness command acpmux builds goes through a fill (chats, the session
/// pool's warm starts, the model list's `claude -p --input-format stream-json` probe, health
/// probes, sign-in checks), so an own-mode Claude started on any of those paths kept the pair a
/// spare readied in gateway mode resolves, and answered from the team's route instead of its
/// own sign-in or endpoint (cloud-journey-prod run 46220269847: the stub chat's Claude carried
/// `coderouter.cmux.internal` while its settings named the stub). Team mode never needed the fill:
/// `claude_cloud_auth::team_pair` sets the pair on the launch itself.
pub fn for_fill(mut plane: BTreeMap<String, String>, claude_own: bool) -> BTreeMap<String, String> {
    if claude_own {
        for key in CLAUDE_PAIR {
            plane.remove(key);
        }
    }
    plane
}

/// The `plane` variables for each name `present` says the child does not have yet.
pub fn missing(
    plane: &BTreeMap<String, String>,
    present: impl Fn(&str) -> bool,
) -> Vec<(String, String)> {
    plane.iter().filter(|(k, _)| !present(k)).map(|(k, v)| (k.clone(), v.clone())).collect()
}

/// Whether `cmd`'s child gets `key`: set on it, or inherited from this process (`inherits`)
/// and not removed.
fn has(cmd: &std::process::Command, inherits: bool, key: &str) -> bool {
    match cmd.get_envs().find(|(k, _)| *k == std::ffi::OsStr::new(key)) {
        Some((_, value)) => value.is_some_and(|v| !v.is_empty()),
        None => inherits && std::env::var_os(key).is_some_and(|v| !v.is_empty()),
    }
}

/// Adds the machine's route to a harness command. `inherits`: the command was not `env_clear`ed.
pub fn fill_std(cmd: &mut std::process::Command, inherits: bool) {
    let plane = for_fill(machine_plane(), claude_chose_own());
    if plane.is_empty() {
        return;
    }
    let add = missing(&plane, |key| has(cmd, inherits, key));
    cmd.envs(add);
}

/// Same, for tokio's process builder.
pub fn fill_tokio(cmd: &mut tokio::process::Command, inherits: bool) {
    let plane = for_fill(machine_plane(), claude_chose_own());
    if plane.is_empty() {
        return;
    }
    let add = missing(&plane, |key| has(cmd.as_std(), inherits, key));
    cmd.envs(add);
}

/// Adds the machine's route to an environment computed without spawning (sign-in checks).
pub fn fill_map(env: &mut BTreeMap<String, String>) {
    let plane = for_fill(machine_plane(), claude_chose_own());
    for (key, value) in missing(&plane, |key| env.get(key).is_some_and(|v| !v.is_empty())) {
        env.insert(key, value);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "cloud_model_plane_tests.rs"]
mod tests;
