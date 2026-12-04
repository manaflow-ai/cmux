//! `cmux-rd linux-host`: this Linux desktop as a device hub screen host, seen from a Mac's
//! cmux like a shared Mac (docs/device-hub/PROTOCOL.md).
//!
//!   enable [--stack-token-file PATH|-] [--hub URL] [--name NAME] [--view-only] [--non-interactive]
//!       Signs in (Stack Auth token, else browser: stack_login.rs), registers a `linux`
//!       device, anchors it (30 days, device key), fetches Cisco's OpenH264 (never bundled),
//!       shares. Own devices control it unprompted (`--view-only`: no); Wayland: `grant` now.
//!       `--non-interactive` (machine join via acpmux's daemon): no token/browser; logind
//!       desktop, ≤1 min portal wait, virtual X display if headless; installs the host unit if
//!       enabled or joined (machine.rs), else prints `not_installed:` (setup.rs).
//!   grant [--control]  Wayland portal grant (`--control`: input too), token saved in
//!       `~/.config/cmux/screen-host/` (portal.rs).
//!   share on [--stack-token-file PATH|-] | share off
//!   run [--display :0] [--xauthority PATH] [--capture x11|portal]
//!       The host, in the user's graphical session (`systemd/cmux-screen-host.service`).
//!   display          `:N` for apps launched here: virtual display (started if down), else desktop's
//!   requests         viewers awaiting the person
//!   approve SESSION [--always] [--scope view|full]
//!   deny SESSION
//!   status [--json]  `--json`: cmux.screen-share.status/1 (status_json.rs)
//!   remove-device DEVICE   `DELETE /v1/devices/DEVICE`, e.g. a stale identity from a rejoin
//!
//! Consent (consent.rs): own devices served at once (no saved permission reads `full`), plus
//! allowed viewers; a saved Ask waits for `approve`. `view` sessions, and all on a portal
//! capture without RemoteDesktop grant, apply no input.

// Consent is shared with `cmux-rd windows-host` (src/screen_host/).
use crate::screen_host::consent;
mod machine;
mod serving;
mod setup;
pub(crate) use setup::agent_display_xauthority;
pub(crate) mod stack_login;
mod status_json;

use crate::capture_backend::CaptureBackend;
use crate::Res;
use cmux_hub_host::hub::{now_ms, Hub, HubError, Renewal};
use cmux_hub_host::identity::{self, Account, Device};
use cmux_hub_host::net::Message;
use cmux_hub_host::printable;
use cmux_hub_host::session::{self, ServeCommand, Ticket};
use consent::{LocalConsent, Pending};
use serde_json::Value;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// The production device hub (the Mac app's default).
pub(crate) const DEFAULT_HUB: &str = "https://cmux-device-hub.debussy.workers.dev";
const PING_EVERY: Duration = Duration::from_secs(30);

const USAGE: &str = "usage: cmux-rd linux-host enable [--stack-token-file PATH|-] [--hub URL] [--name NAME] [--view-only] [--non-interactive]
       cmux-rd linux-host grant [--control]
       cmux-rd linux-host share on [--stack-token-file PATH|-] | share off
       cmux-rd linux-host run [--display :0] [--xauthority PATH] [--capture x11|portal]
       cmux-rd linux-host display | requests | approve SESSION [--always] [--scope view|full] | deny SESSION | status [--json]
       cmux-rd linux-host remove-device DEVICE";

/// Exit when the person must act (desktop removed, key mismatch, anchor ended); listed in
/// `RestartPreventExitStatus=`. sysexits EX_CONFIG.
pub const EXIT_NEEDS_SETUP: i32 = 78;

/// A hub error restarting cannot fix, with the command that does.
#[derive(Debug)]
struct Fatal(String);

impl std::fmt::Display for Fatal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Fatal {}

impl Fatal {
    const ENABLE: &'static str = "cmux-rd linux-host enable";
    const SHARE_ON: &'static str = "cmux-rd linux-host share on";
    const JOIN: &'static str = "acpmux host join (a new join line from cmux machine add)";

    fn needs(what: &str, command: &str) -> Self {
        Self(format!(
            "{what}. The host stopped and will not restart by itself. To share this desktop again, run: {command}, then: systemctl --user restart cmux-screen-host.service"
        ))
    }

    /// The fatal form of a hub error, or None for one worth retrying.
    fn from_hub(e: &(dyn std::error::Error + Send + Sync + 'static)) -> Option<Self> {
        let h = e.downcast_ref::<HubError>()?;
        let detail = printable(&h.message);
        match h.code.as_str() {
            "device_removed" => Some(Self::needs(
                &format!("This desktop is no longer on the account ({detail})"),
                Self::ENABLE,
            )),
            "device_key_mismatch" => Some(Self::needs(
                &format!("The hub no longer knows this desktop's key ({detail})"),
                Self::ENABLE,
            )),
            "not_anchored" => Some(Self::needs(
                &format!("This desktop's 30-day sign-in ended ({detail})"),
                Self::SHARE_ON,
            )),
            _ => None,
        }
    }
}

/// The exit code for an error `run_cli` reports.
fn exit_code(e: &(dyn std::error::Error + Send + Sync + 'static)) -> i32 {
    if e.is::<Fatal>() {
        EXIT_NEEDS_SETUP
    } else {
        1
    }
}

/// One `requests` line.
fn request_line(r: &consent::Request) -> String {
    let what = if r.scope == "full" { "control" } else { "view" };
    let fp = match r.viewer_key_fingerprint.as_deref().map(printable) {
        // 16 characters, not bytes: a byte cut panics inside a multi-byte character.
        Some(f) if !f.is_empty() => f.chars().take(16).collect(),
        _ => "-".to_owned(),
    };
    format!(
        "{}  {} (key {fp}) asks to {what} this desktop",
        printable(&r.id),
        printable(&r.viewer_name)
    )
}

/// The journal line for a viewer waiting for the person.
fn ask_line(r: &consent::Request) -> String {
    let what = if r.scope == "full" { "control" } else { "view" };
    let id = printable(&r.id);
    format!(
        "linux-host: {} asks to {what} this desktop. Allow: cmux-rd linux-host approve {id} [--always]; refuse: cmux-rd linux-host deny {id}",
        printable(&r.viewer_name)
    )
}

/// Flags that take no value.
const FLAGS: &[&str] =
    &["always", "allow-control", "control", "view-only", "json", "non-interactive"];

struct Args {
    positional: Vec<String>,
    options: Vec<(String, String)>,
}

impl Args {
    fn parse(args: &[String]) -> Result<Self, String> {
        let (mut positional, mut options) = (Vec::new(), Vec::new());
        let mut it = args.iter();
        while let Some(arg) = it.next() {
            match arg.strip_prefix("--") {
                Some(key) if FLAGS.contains(&key) => options.push((key.to_owned(), "1".to_owned())),
                Some(key) => {
                    let value = it.next().ok_or_else(|| format!("missing value for --{key}"))?;
                    options.push((key.to_owned(), value.clone()));
                }
                None => positional.push(arg.clone()),
            }
        }
        Ok(Self { positional, options })
    }

    fn get(&self, key: &str) -> Option<&str> {
        self.options.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
    }

    fn flag(&self, key: &str) -> bool {
        self.get(key) == Some("1")
    }

    fn only(&self, allowed: &[&str]) -> Result<(), String> {
        match self.options.iter().find(|(k, _)| !allowed.contains(&k.as_str())) {
            Some((k, _)) => Err(format!("--{k} is not an option of this command")),
            None => Ok(()),
        }
    }
}

/// Runs `cmux-rd linux-host ARGS`; the exit code.
pub fn run_cli(args: &[String]) -> i32 {
    let parsed = match Args::parse(args) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{e}\n{USAGE}");
            return 2;
        }
    };
    let words: Vec<&str> = parsed.positional.iter().map(String::as_str).collect();
    let result = match words.as_slice() {
        ["enable"] => parsed
            .only(&[
                "stack-token-file",
                "hub",
                "name",
                "allow-control",
                "view-only",
                "non-interactive",
            ])
            .map_err(Into::into)
            .and_then(|()| enable(&parsed)),
        ["grant"] => parsed
            .only(&["control"])
            .map_err(Into::into)
            .and_then(|()| grant(parsed.flag("control"))),
        ["share", "on"] => {
            parsed.only(&["stack-token-file"]).map_err(Into::into).and_then(|()| share_on(&parsed))
        }
        ["share", "off"] => parsed.only(&[]).map_err(Into::into).and_then(|()| share_off()),
        ["run"] => parsed
            .only(&["display", "xauthority", "capture"])
            .map_err(Into::into)
            .and_then(|()| run(&parsed)),
        ["display"] => parsed.only(&[]).map_err(Into::into).and_then(|()| display()),
        ["requests"] => parsed.only(&[]).map_err(Into::into).and_then(|()| requests()),
        ["approve", id] => parsed
            .only(&["always", "scope"])
            .map_err(Into::into)
            .and_then(|()| approve(id, &parsed)),
        ["deny", id] => parsed.only(&[]).map_err(Into::into).and_then(|()| deny(id)),
        ["remove-device", id] => {
            parsed.only(&[]).map_err(Into::into).and_then(|()| remove_device(id))
        }
        ["status"] => parsed.only(&["json"]).map_err(Into::into).and_then(|()| {
            if parsed.flag("json") {
                print_status_json();
                Ok(())
            } else {
                status()
            }
        }),
        _ => {
            eprintln!("{USAGE}");
            return 2;
        }
    };
    match result {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("cmux-rd linux-host: {e}");
            exit_code(&*e)
        }
    }
}

fn stack_token(args: &Args) -> Res<String> {
    stack_login::access_token(args.get("stack-token-file"))
}

/// Unenabled, unjoined desktops must sign in first; joined ones use their machine
/// credential (machine.rs).
fn load(old: serving::OldRecord) -> Res<(std::path::PathBuf, Hub, Account)> {
    let (dir, hub, account, _) = load_locked(old)?;
    Ok((dir, hub, account))
}

/// [`load`] holding [`serving::Lock`].
fn load_locked(old: serving::OldRecord) -> Res<(std::path::PathBuf, Hub, Account, serving::Lock)> {
    const NOT_ENABLED: &str = "not enabled: run `cmux-rd linux-host enable` first";
    let dir = identity::config_dir()?;
    let lock = serving::lock(&dir)?;
    let Some(account) = Account::load(&dir)? else {
        let (home, credential) = machine::current()?.ok_or(NOT_ENABLED)?;
        let join = machine::Join::of(&home, credential)?;
        identity::private_dir(&dir)?;
        // Nothing is signed in, so no host serves yet: there is no unit to stop first.
        let device = serving::join(&dir, &join, &serving::ThisProcess)?;
        let account = Account::load(&dir)?.ok_or(NOT_ENABLED)?;
        let hub = Hub::with_renewal(&join.hub, device, None, machine_renewal(join.credential))?;
        return Ok((dir, hub, account, lock));
    };
    if let Some(joined) = machine::Joined::load(&dir)? {
        // Only the current join serves (serving.rs); it may re-sign-in, so read after.
        let join = serving::current_join(&dir, &joined, machine::Join::read, old)?;
        let account = Account::load(&dir)?.ok_or(NOT_ENABLED)?;
        let device = Device::load(&dir)?.ok_or(NOT_ENABLED)?;
        let hub = Hub::with_renewal(&join.hub, device, None, machine_renewal(join.credential))?;
        return Ok((dir, hub, account, lock));
    }
    let device = Device::load(&dir)?.ok_or(NOT_ENABLED)?;
    // Unanchored with no join: an unfinished join sign-in; serves nobody.
    if account.anchored_until == 0 {
        return Err(Fatal::needs(
            "This desktop's sign-in is incomplete: it has no join and no anchor",
            Fatal::ENABLE,
        )
        .into());
    }
    let hub = Hub::new(&account.hub, device, Some(account.user_id.clone()))?;
    Ok((dir, hub, account, lock))
}

/// `POST /v1/auth/machine`, register (new id if refused), share on: joining is consent
/// (hq docs/design/remote-screen-share-zero-touch.md, L3); only here, so later off stays.
fn sign_in_machine(
    dir: &std::path::Path,
    join: &machine::Join,
    previous: Option<&machine::Joined>,
) -> Res<(Hub, Account)> {
    let (hub_url, acpmux_home, credential) = (join.hub.as_str(), &join.home, &join.credential);
    // First: half-writes never read as a person's.
    machine::Joined::signed_in(previous, acpmux_home, credential).save(dir)?;
    let device = match Device::load(dir)? {
        Some(device) => device,
        None => {
            let name = Some(credential.name.trim()).filter(|n| !n.is_empty());
            Device::generate(name.map_or_else(identity::host_name, str::to_owned).as_str())?
        }
    };
    let (_, hub) = with_fresh_identity(device, |device| {
        device.save(dir)?;
        let hub =
            Hub::with_renewal(hub_url, device.clone(), None, machine_renewal(credential.clone()))?;
        hub.register("linux")?;
        Ok(hub)
    })?;
    hub.set_shared(true)?;
    let user_id = hub.user_id().ok_or("no userId in the hub's answer")?;
    let account = Account { hub: hub_url.to_owned(), user_id, anchored_until: 0 };
    account.save(dir)?;
    Ok((hub, account))
}

/// Machine credential, never an anchor.
fn machine_renewal(credential: machine::MachineCredential) -> Renewal {
    Renewal::Machine { credential: credential.credential }
}

/// No `enable` or join signed in here, and joined machines never get a person's token
/// (hq docs/design/remote-spin-up.md section 5).
const NOT_INSTALLED: &str = "not_installed: screen sharing is set up on this machine but not signed in: it is not joined to cmux (no machine credential in ACPMUX_HOME)";

/// Portal dialog wait on a join; after it, the first share asks.
const JOIN_GRANT_WAIT: Duration = Duration::from_secs(60);

fn enable(args: &Args) -> Res<()> {
    if args.flag("non-interactive") {
        return enable_for_join(args);
    }
    let dir = identity::config_dir()?;
    identity::private_dir(&dir)?;
    let (device, encoder) = sign_in_and_register(args, &dir)?;
    let consent = enable_consent(args);
    consent.save(&dir)?;
    grant_capture_now(consent.full, &setup::detect_desktop(), None);
    println!(
        "This desktop is shared as \"{}\" ({}), {}. {encoder}. Start the host: systemctl --user enable --now cmux-screen-host.service",
        device.name,
        device.id,
        shares_line(&Ok(consent), host_applies_input())
    );
    Ok(())
}

/// The join's command (often ssh, headless): capture setup (portal grant or virtual display),
/// host install if signed in. Never fails: a miss is one line.
fn enable_for_join(args: &Args) -> Res<()> {
    if args.get("stack-token-file").is_some() {
        return Err(
            "--non-interactive takes no account token: no person's credential is kept on a joined machine"
                .into(),
        );
    }
    if let Err(e) = set_up_for_join(args) {
        println!("not_installed: {e}");
    }
    Ok(())
}

fn set_up_for_join(args: &Args) -> Res<()> {
    let dir = identity::config_dir()?;
    identity::private_dir(&dir)?;
    // `enable` waits for the install.
    let _lock = serving::lock(&dir)?;
    // Identity first, so a person's host dies before any failing step.
    let joined = machine::current()?;
    let from_join = joined.is_some();
    // A join predating consent-join.json keeps consent ([`join_consent`]).
    let before = machine::Joined::load(&dir).ok().flatten();
    let mark = joined.as_ref().map(|(home, credential)| machine::Joined::of(home, credential));
    // Sign-in rewrites joined.json; else old joins read as stopped first runs.
    mark_join_from_before_marker(&dir, before.as_ref(), mark.as_ref())?;
    let Some(device) = join_device(&dir, args.get("hub"), joined, &serving::HostUnit)? else {
        println!("{NOT_INSTALLED}");
        return Ok(());
    };
    let desktop = setup::detect_desktop();
    // Grant only for consent written now; kept choices never re-ask.
    let consent = join_consent(&dir, mark.as_ref(), args, &mut |control| {
        grant_capture_now(control, &desktop, Some(JOIN_GRANT_WAIT))
    })?;
    let virtual_display = desktop == setup::Desktop::None;
    if virtual_display {
        let display = setup::set_up_virtual_display()?;
        println!("{}", setup::virtual_display_line(display));
    }
    // Encoder before the host serves.
    let encoder = openh264_line();
    if from_join {
        serving::still_current(&dir, &serving::HostUnit)?;
    }
    setup::install_host(virtual_display)?;
    println!(
        "This desktop is shared as \"{}\" ({}), {}; the host runs as {}. {encoder}.",
        device.name,
        device.id,
        shares_line(&consent, host_applies_input()),
        setup::HOST_UNIT
    );
    Ok(())
}

/// The host's device, or None if nothing signed in. Joins use [`serving::join`] at the
/// credential's hub ([`machine::Join`]). A credential not of `expected_hub` (daemon's
/// `--hub`) sends nothing: the daemon's next check sets it up.
fn join_device(
    dir: &std::path::Path,
    expected_hub: Option<&str>,
    joined: Option<(std::path::PathBuf, machine::MachineCredential)>,
    unit: &dyn serving::Unit,
) -> Res<Option<Device>> {
    let Some((home, credential)) = joined else {
        // Unjoined: anchored person's device.
        return Ok(match (Account::load(dir)?, Device::load(dir)?) {
            (Some(account), Some(device)) if account.anchored_until > now_ms() => Some(device),
            _ => None,
        });
    };
    let join = machine::Join::of(&home, credential)?;
    if let Some(expected) = expected_hub.filter(|hub| hub.trim_end_matches('/') != join.hub) {
        return Err(format!(
            "this machine's join is now at {}, not {}: it was joined again since the caller read it, so nothing was signed in",
            join.hub,
            printable(expected)
        )
        .into());
    }
    serving::join(dir, &join, unit).map(Some)
}

/// The seam the identity tests stop the unit through.
#[cfg(test)]
struct NoUnit;

#[cfg(test)]
impl serving::Unit for NoUnit {
    fn stop(&self) -> Res<()> {
        Ok(())
    }
}

/// Deletes device key, account, join records; tries all, returns first error.
fn forget_sign_in(dir: &std::path::Path) -> Res<()> {
    let mut first = None;
    for file in ["device.json", "account.json", machine::JOINED_FILE] {
        match std::fs::remove_file(dir.join(file)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
                first.get_or_insert(e);
            }
            _ => {}
        }
    }
    first.map_or(Ok(()), |e| Err(e.into()))
}

/// A person's `enable` ([`serving::person`]); returns device and encoder line.
fn sign_in_and_register(args: &Args, dir: &std::path::Path) -> Res<(Device, String)> {
    // Blocks a join's enable mid-sign-in; one under way finishes first.
    let _lock = serving::lock(dir)?;
    // Joined: the joiner's host (#45369).
    if let Some(account) = serving::join_owner(dir)? {
        return Err(format!(
            "this machine is joined to {account}; run `acpmux machine leave` first"
        )
        .into());
    }
    let token = stack_token(args)?;
    let hub_url = match (args.get("hub"), Account::load(dir)?) {
        (Some(url), _) => url.to_owned(),
        (None, Some(account)) => account.hub,
        (None, None) => DEFAULT_HUB.to_owned(),
    };
    serving::person(dir, &hub_url, &token, args.get("name"), &openh264_line, &serving::HostUnit)
}

/// One-line OpenH264 status (fetched from Cisco once); sessions need it.
fn openh264_line() -> String {
    #[cfg(feature = "openh264")]
    return openh264_line_in(cmux_encode::cisco::default_dir());
    #[cfg(not(feature = "openh264"))]
    "This build has no OpenH264 download; pass --openh264-lib PATH to run".to_owned()
}

/// [`openh264_line`] with the installer's directory given.
#[cfg(feature = "openh264")]
fn openh264_line_in(dir: Option<std::path::PathBuf>) -> String {
    match crate::encoder::ensure_openh264_in(dir) {
        Ok(path) => format!("OpenH264 is at {}", path.display()),
        Err(e) => format!(
            "OpenH264 is not installed ({}): run cmux-rd openh264-install before a viewer connects",
            printable(&e.to_string())
        ),
    }
}

/// `grant [--control]` now so no share asks; GNOME (mutter) needs none.
fn grant(control: bool) -> Res<()> {
    if CaptureBackend::from_env(None)? != CaptureBackend::Portal {
        println!("This is not a Wayland session: sharing it needs no portal grant.");
        return Ok(());
    }
    let line = portal_grant(control, None)?;
    println!("{line}");
    if line.starts_with(MUTTER_LINE_START) {
        return Ok(());
    }
    if identity::runtime_dir().is_ok_and(|dir| dir.join("capture").exists()) {
        println!("Restart the host to use it: systemctl --user restart cmux-screen-host.service");
    }
    Ok(())
}

/// How [`mutter_line`] starts (`grant` tells it from a portal grant by it).
const MUTTER_LINE_START: &str = "Screen sharing on this GNOME desktop needs no approval";

/// Join note for GNOME (mutter.rs, no ask); `None`: portal. `remote_desktop`: input.
fn mutter_line(
    capture: crate::capture_backend::WaylandCapture,
    remote_desktop: bool,
    control: bool,
) -> Option<String> {
    if capture.needs_grant() {
        return None;
    }
    let what = if !control {
        ""
    } else if remote_desktop {
        " (view and control)"
    } else {
        " (view only: this desktop offers no keyboard and pointer control)"
    };
    Some(format!("{MUTTER_LINE_START}{what}: no dialog appears on this screen."))
}

/// Asks the portal once (screen; `control`: input), saves its restore token (portal.rs),
/// returns the grant; prints setup.rs notes. Past `within` nothing is saved. Asks nothing
/// on builds without portal capture, nor on GNOME ([`mutter_line`]).
#[cfg(feature = "portal-dbus")]
fn portal_grant(control: bool, within: Option<Duration>) -> Res<String> {
    use crate::capture_backend::WaylandCapture;
    use crate::portal::{PortalState, SessionKind};
    CaptureBackend::Portal.available()?;
    let (screen_cast, remote_desktop) = crate::capture_backend::mutter_on_bus();
    if let Some(line) = mutter_line(WaylandCapture::choose(screen_cast), remote_desktop, control) {
        return Ok(line);
    }
    let (done, result) = std::sync::mpsc::channel();
    // Unanswered dialog can't outlast `within`; else dies with `enable`.
    std::thread::Builder::new().name("linux-host-grant".into()).spawn(move || {
        let granted = crate::portal::grant(
            control,
            &mut |screen_cast, remote_desktop| {
                let versions = setup::PortalVersions { screen_cast, remote_desktop };
                for note in setup::portal_notes(versions, control) {
                    println!("{note}");
                }
            },
            &mut |state| {
                if state == PortalState::WaitingForConsent {
                    eprintln!("linux-host: allow screen sharing in the dialog on this screen; cmux asks only this once");
                }
            },
        );
        let _ = done.send(granted);
    })?;
    let granted = match within {
        None => result.recv().map_err(|_| "the portal grant stopped")?,
        Some(wait) => result.recv_timeout(wait).map_err(|_| {
            format!("nobody allowed the dialog on this screen within {} seconds", wait.as_secs())
        })?,
    }?;
    let what = match granted.kind {
        SessionKind::RemoteDesktop => "view and control this desktop",
        SessionKind::ScreenCast if control => {
            "view this desktop (this portal cannot keep a grant for keyboard and pointer, so it is shared view only)"
        }
        SessionKind::ScreenCast => "view this desktop",
    };
    Ok(format!(
        "The screen sharing portal lets cmux {what}; shares start with no prompt on this screen."
    ))
}

#[cfg(not(feature = "portal-dbus"))]
fn portal_grant(_control: bool, _within: Option<Duration>) -> Res<String> {
    CaptureBackend::Portal.available()?;
    Err("this cmux-rd is built without the Wayland portal".into())
}

/// Own-account join: view and control unprompted; `--view-only` turns control off.
/// `--allow-control` still accepted.
fn enable_consent(args: &Args) -> LocalConsent {
    LocalConsent { view: true, full: !args.flag("view-only") }
}

/// Whose `consent.json` it is, written after it (#45480 F1): reruns keep consent; a crash
/// between rewrites it, never unsharing.
const CONSENT_JOIN_FILE: &str = "consent-join.json";

fn write_consent_join(dir: &std::path::Path, mark: &machine::Joined) -> Res<()> {
    identity::write_private(&dir.join(CONSENT_JOIN_FILE), &serde_json::to_vec_pretty(mark)?)
}

/// The join `consent.json` was written for, if a run finished writing it.
fn consent_join(dir: &std::path::Path) -> Res<Option<machine::Joined>> {
    match identity::read_private(&dir.join(CONSENT_JOIN_FILE))? {
        Some(bytes) => Ok(serde_json::from_slice(&bytes).ok()),
        None => Ok(None),
    }
}

/// Marks `mark` when `before` (found joined.json) is it from a pre-marker build (this
/// home, this or no machine, no [`machine::Joined::consent_tracked`]): consent stays as found.
/// Unmarked flagged records stopped early; [`join_consent`] writes them.
fn mark_join_from_before_marker(
    dir: &std::path::Path,
    before: Option<&machine::Joined>,
    mark: Option<&machine::Joined>,
) -> Res<()> {
    let (Some(before), Some(mark)) = (before, mark) else { return Ok(()) };
    let from_before = !before.consent_tracked
        && (before.same_machine(mark) || before.unmarked_from(&mark.acpmux_home));
    if from_before && consent_join(dir)?.is_none() {
        write_consent_join(dir, mark)?;
    }
    Ok(())
}

/// Consent for join `mark` (None: none); `grant` only if written here. A join is one machine
/// and acpmux home; a credential bump (recovery) isn't a choice.
fn join_consent(
    dir: &std::path::Path,
    mark: Option<&machine::Joined>,
    args: &Args,
    grant: &mut dyn FnMut(bool),
) -> Res<Res<LocalConsent>> {
    let same_join = match (mark, consent_join(dir)?) {
        (Some(mark), Some(written)) => mark.same_machine(&written),
        _ => false,
    };
    if same_join {
        // Choice stays, even withdrawn; `--view-only` only narrows.
        return match LocalConsent::load(dir) {
            Ok(kept) if kept.full && args.flag("view-only") => {
                let narrowed = LocalConsent { full: false, ..kept };
                narrowed.save(dir)?;
                Ok(Ok(narrowed))
            }
            kept => Ok(kept),
        };
    }
    let consent = enable_consent(args);
    consent.save(dir)?;
    // Consent first; a cut run rewrites it.
    match mark {
        Some(mark) => write_consent_join(dir, mark)?,
        None => match std::fs::remove_file(dir.join(CONSENT_JOIN_FILE)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        },
    }
    grant(consent.full);
    Ok(Ok(consent))
}

/// Wayland: asks the portal now, the person present (`control`: RemoteDesktop too), keeping
/// the restore token so sessions skip the dialog. X11, virtual display, GNOME: none. Refusal,
/// no portal or no answer by `within` only says so; the first session asks.
fn grant_capture_now(control: bool, desktop: &setup::Desktop, within: Option<Duration>) {
    if *desktop != setup::Desktop::Wayland {
        return;
    }
    match portal_grant(control, within) {
        Ok(line) => println!("{line}"),
        Err(e) => eprintln!(
            "cmux-rd linux-host: the screen capture grant was not saved ({e}); the first session asks for it on this desktop, or run: cmux-rd linux-host grant{}",
            if control { " --control" } else { "" }
        ),
    }
}

/// Hub rejects this identity (removed id, or another key holds it).
fn refuses_identity(e: &(dyn std::error::Error + Send + Sync + 'static)) -> bool {
    e.downcast_ref::<HubError>()
        .is_some_and(|h| matches!(h.code.as_str(), "device_removed" | "device_key_mismatch"))
}

/// Runs `attempt`; if the hub refuses the identity, once more with a fresh same-name device
/// (like the Mac).
pub(crate) fn with_fresh_identity<T>(
    device: Device,
    mut attempt: impl FnMut(&Device) -> Res<T>,
) -> Res<(Device, T)> {
    match attempt(&device) {
        Ok(done) => Ok((device, done)),
        Err(e) if refuses_identity(&*e) => {
            let fresh = Device::generate(&device.name)?;
            eprintln!(
                "cmux-rd linux-host: the hub refused this desktop's old id ({e}); registering it as a new device"
            );
            let done = attempt(&fresh)?;
            Ok((fresh, done))
        }
        Err(e) => Err(e),
    }
}

fn share_on(args: &Args) -> Res<()> {
    let (dir, hub, mut account, _lock) = load_locked(serving::OldRecord::Keep)?;
    if machine::Joined::load(&dir)?.is_some() {
        // Joined may share (PROTOCOL.md).
        hub.set_shared(true)?;
        println!("Sharing is on.");
        return Ok(());
    }
    // On needs this desktop's account (host sessions only turn off) (serving.rs).
    let user = hub.sign_in_with_stack(&stack_token(args)?)?;
    if user != account.user_id {
        return Err(format!(
            "this desktop is signed in as {}, not {user}; to share it as {user}, run: cmux-rd linux-host enable",
            account.user_id
        )
        .into());
    }
    account.anchored_until = hub.anchor()?;
    hub.set_shared(true)?;
    account.save(&dir)?;
    println!("Sharing is on.");
    Ok(())
}

fn share_off() -> Res<()> {
    let (_, hub, _) = load(serving::OldRecord::Keep)?;
    hub.set_shared(false)?;
    println!("Sharing is off; the hub ended any session.");
    Ok(())
}

/// `display` (`cmux app launch --on`): virtual display, started if down, else desktop's.
fn display() -> Res<()> {
    if let Some(display) = setup::virtual_display() {
        println!("{}", setup::ensure_virtual_display(display)?);
        return Ok(());
    }
    match setup::detect_desktop() {
        setup::Desktop::X11(Some(display)) => println!("{display}"),
        setup::Desktop::X11(None) => println!(":0"),
        setup::Desktop::Wayland => {
            return Err("this desktop is a Wayland session: apps open in it with WAYLAND_DISPLAY, not an X display".into())
        }
        setup::Desktop::None => {
            return Err("no graphical session and no virtual display: run `cmux-rd linux-host enable --non-interactive`".into())
        }
    }
    Ok(())
}

fn requests() -> Res<()> {
    let list = Pending::new(&identity::runtime_dir()?).list(now_ms())?;
    if list.is_empty() {
        println!("No viewer is waiting.");
    }
    for r in list {
        println!("{}", request_line(&r));
    }
    Ok(())
}

fn approve(id: &str, args: &Args) -> Res<()> {
    let (dir, hub, _) = load(serving::OldRecord::Keep)?;
    let runtime = identity::runtime_dir()?;
    let pending = Pending::new(&runtime);
    let now = now_ms();
    // Only a request this host recorded: an id from anywhere else is refused.
    let request =
        pending.list(now)?.into_iter().find(|r| r.id == id).ok_or_else(|| {
            format!("no waiting request {id} (see `cmux-rd linux-host requests`)")
        })?;
    let applies_input = host_applies_input();
    let scope = consent::decision_scope(
        &request,
        args.get("scope"),
        LocalConsent::load(&dir)?,
        applies_input,
    )?;
    let decision = if args.flag("always") { "always" } else { "once" };
    hub.decide(id, decision, Some(&scope))?;
    pending.remove(id, now)?;
    let lowered = request.scope == "full" && scope == "view" && args.get("scope").is_none();
    println!(
        "Approved {} to {} this desktop{}{}.",
        printable(&request.viewer_name),
        if scope == "full" { "control" } else { "view" },
        if decision == "always" { " from now on" } else { " once" },
        if lowered { NO_INPUT_NOTE } else { "" }
    );
    Ok(())
}

fn deny(id: &str) -> Res<()> {
    let (_, hub, _) = load(serving::OldRecord::Keep)?;
    let runtime = identity::runtime_dir()?;
    let pending = Pending::new(&runtime);
    let now = now_ms();
    pending
        .list(now)?
        .into_iter()
        .find(|r| r.id == id)
        .ok_or_else(|| format!("no waiting request {id}"))?;
    hub.decide(id, "deny", None)?;
    pending.remove(id, now)?;
    println!("Denied.");
    Ok(())
}

/// `remove-device DEVICE`.
fn remove_device(id: &str) -> Res<()> {
    let (_, hub, _) = load(serving::OldRecord::Keep)?;
    remove_device_on(&hub, id)?;
    println!("Removed device {id} from the hub.");
    Ok(())
}

/// Hub id (alnum, dashes), never this host's own (`share off` instead).
fn remove_device_on(hub: &Hub, id: &str) -> Res<()> {
    if id.is_empty() || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        return Err(format!(
            "{id:?} is not a device id (the hub's ids are like 281f0b45-b1b9-...)"
        )
        .into());
    }
    if id.eq_ignore_ascii_case(&hub.device.id) {
        return Err(format!(
            "{id} is this host's own device; run `cmux-rd linux-host share off` to stop sharing"
        )
        .into());
    }
    hub.call("DELETE", &format!("/v1/devices/{id}"), None).map(|_| ())
}

fn status() -> Res<()> {
    let dir = identity::config_dir()?;
    let Some(device) = Device::load(&dir)? else {
        println!("Not enabled.");
        return Ok(());
    };
    let shares = shares_line(&LocalConsent::load(&dir), host_applies_input());
    match Account::load(&dir)? {
        Some(a) => println!(
            "{} ({}) on {}, anchored until {} (Unix ms), {}",
            device.name, device.id, a.hub, a.anchored_until, shares
        ),
        None => println!("{} ({}), not signed in", device.name, device.id),
    }
    Ok(())
}

/// `status --json`: never fails; a missing piece is a state (status_json.rs).
fn print_status_json() {
    let facts = status_json::gather(now_ms());
    println!("{}", status_json::status_json(&facts, env!("CARGO_PKG_VERSION")));
}

/// Why a host whose capture applies no input shares view only.
const NO_INPUT_NOTE: &str = " (view only: this desktop is captured through the Wayland portal, which has no keyboard and pointer grant; `cmux-rd linux-host grant --control` asks for it once)";

/// `status` share line for `consent` and input capability.
fn shares_line(consent: &Res<LocalConsent>, applies_input: bool) -> &'static str {
    // A missing consent file serves nothing; say so instead of failing.
    match consent {
        Ok(c) if c.full && applies_input => "view and control",
        Ok(c) if c.full => {
            "view only (control is allowed, but this desktop is captured through the Wayland portal, which has no keyboard and pointer grant; `cmux-rd linux-host grant --control` asks for it once)"
        }
        Ok(_) => "view only",
        Err(_) => "nothing shared (consent.json missing or unreadable)",
    }
}

/// Running host's backend (`run` records it), else this session's.
fn host_capture(runtime: Option<&std::path::Path>) -> CaptureBackend {
    let recorded = runtime
        .and_then(|dir| identity::read_private(&dir.join("capture")).ok().flatten())
        .and_then(|bytes| CaptureBackend::parse(&String::from_utf8_lossy(&bytes)).ok());
    recorded.unwrap_or_else(|| CaptureBackend::from_env(None).unwrap_or_default())
}

/// Whether a viewer's input reaches this desktop with the host's capture.
fn host_applies_input() -> bool {
    host_capture(identity::runtime_dir().ok().as_deref()).applies_input()
}

/// Session: id, scope, stop flag.
struct Served {
    id: String,
    scope: String,
    stop: Arc<AtomicBool>,
}

/// One; a newer ticket replaces it.
type Current = Arc<Mutex<Option<Served>>>;

/// How often the running host reads its consent file again.
const CONSENT_EVERY: Duration = Duration::from_secs(1);

/// Stops the session being served, if any; its id.
fn stop_current(current: &Current) -> Option<String> {
    let served = current.lock().unwrap_or_else(|e| e.into_inner()).take()?;
    served.stop.store(true, Ordering::SeqCst);
    Some(served.id)
}

/// `hold`s a hub link; its end stops the session (fail closed): the hub won't replay
/// revokes, ends or share-off missed. Returns the result and stopped id.
fn hold_link(current: &Current, hold: impl FnOnce() -> Res<()>) -> (Res<()>, Option<String>) {
    let result = hold();
    (result, stop_current(current))
}

/// How a `scope` ticket is served under the consent on disk: `Some(view_only)`, or None
/// when not allowed or the consent file is unreadable.
fn admit(dir: &std::path::Path, scope: &str, applies_input: bool) -> Option<bool> {
    match LocalConsent::load(dir) {
        Ok(consent) => consent.serve(scope, applies_input),
        Err(e) => {
            eprintln!("linux-host: consent unreadable, nothing is served: {e}");
            None
        }
    }
}

/// Stops the served session when `consent` (reread; an error if unreadable) no longer
/// allows its scope; returns its id.
fn withdraw_unconsented(
    current: &Current,
    consent: Res<LocalConsent>,
    applies_input: bool,
) -> Option<String> {
    let mut guard = current.lock().unwrap_or_else(|e| e.into_inner());
    let allowed = match (&consent, guard.as_ref()) {
        (_, None) => return None,
        (Ok(consent), Some(served)) => consent.serve(&served.scope, applies_input).is_some(),
        (Err(_), Some(_)) => false,
    };
    if allowed {
        return None;
    }
    let served = guard.take()?;
    served.stop.store(true, Ordering::SeqCst);
    Some(served.id)
}

fn run(args: &Args) -> Res<()> {
    let (dir, hub, account) = load(serving::OldRecord::Heal)?;
    // What this process serves as; it exits once the records disagree.
    let serving_as = serving::Serving::now(&dir)?;
    // Held while this process lives: a teardown that takes it knows no host serves.
    let _running = cmux_hub_host::host_process::hold(&dir)?;
    let runtime = identity::runtime_dir()?;
    identity::private_dir(&runtime)?;
    // A bad file fails at start; reread per ticket and every second.
    LocalConsent::load(&dir)?;
    let mut serve_args = Vec::new();
    for key in ["display", "xauthority", "capture"] {
        if let Some(v) = args.get(key) {
            serve_args.extend([format!("--{key}"), v.to_owned()]);
        }
    }
    // A bad --capture fails at start, not per session.
    let capture = CaptureBackend::from_env(args.get("capture"))?;
    // A portal capture without the RemoteDesktop grant applies no input: control tickets
    // serve view only, and `approve`/`status` say so. A later grant needs a restart.
    let applies_input = capture.applies_input();
    identity::write_private(&runtime.join("capture"), capture.name().as_bytes())?;
    // `cmux-rd serve` from this same binary, logging as `linux-host`.
    let serve_args = ServeCommand {
        program: std::env::current_exe()?,
        args: ["serve".to_owned()].into_iter().chain(serve_args).collect(),
        disclaim: false,
        log_prefix: "linux-host".into(),
        status_prefix: "cmux-rd linux-host".into(),
    };
    if account.anchored_until != 0 && account.anchored_until <= now_ms() {
        return Err(Fatal::needs("This desktop's 30-day sign-in ended", Fatal::SHARE_ON).into());
    }
    let hub = Arc::new(hub);
    let current: Current = Arc::new(Mutex::new(None));
    if let Some(display) = setup::virtual_display() {
        stop_idle_display(display, current.clone());
    }
    let mut backoff = Duration::from_secs(1);
    eprintln!(
        "linux-host: serving \"{}\" ({}){}",
        hub.device.name,
        hub.device.id,
        if applies_input { "" } else { NO_INPUT_NOTE }
    );
    loop {
        let started = Instant::now();
        let (result, stopped) = hold_link(&current, || {
            hold_socket(&hub, &dir, &runtime, &serve_args, &current, applies_input, &serving_as)
        });
        // Identity invariant (serving.rs): a changed or gone sign-in, or a replaced or left
        // join, ends the link, the session and this process.
        if let Some(why) = serving_as.changed(&dir) {
            return Err(retired(&why));
        }
        if let Some(id) = stopped {
            eprintln!("linux-host: the hub link dropped; the session it served stopped");
            end_later(&hub, &id, "peer_offline");
        }
        match result {
            Ok(()) => {}
            Err(e) => {
                if let Some(fatal) = Fatal::from_hub(&*e) {
                    return Err(fatal.into());
                }
                eprintln!("linux-host: hub link: {e}");
            }
        }
        if started.elapsed() > Duration::from_secs(60) {
            backoff = Duration::from_secs(1);
        }
        if let Some(why) = serving::wait_serving(&serving_as, &dir, backoff, serving::WATCH_EVERY) {
            return Err(retired(&why));
        }
        backoff = (backoff * 2).min(Duration::from_secs(30));
    }
}

/// Exit for a host no longer this desktop's identity; not restarted.
fn retired(why: &str) -> Box<dyn std::error::Error + Send + Sync> {
    eprintln!("linux-host: {why}; the session stopped and the host exits");
    Fatal::needs(
        &format!("The host no longer serves as this desktop's sign-in: {why}"),
        Fatal::ENABLE,
    )
    .into()
}

/// How long the virtual display stays up with no share and no app window on it.
const DISPLAY_IDLE: Duration = Duration::from_secs(10 * 60);
/// How often the host looks at the virtual display.
const DISPLAY_CHECK_EVERY: Duration = Duration::from_secs(30);

/// Whether the virtual display has idled long enough to stop; busy = a share or a program.
fn display_idle(busy_now: bool, last_busy: &mut Instant, now: Instant) -> bool {
    if busy_now {
        *last_busy = now;
        return false;
    }
    now.duration_since(*last_busy) >= DISPLAY_IDLE
}

/// Stops the on-demand virtual display after [`DISPLAY_IDLE`] with no share or app
/// window. Runs for the host's lifetime.
fn stop_idle_display(display: u32, current: Current) {
    let socket = std::path::PathBuf::from(format!("/tmp/.X11-unix/X{display}"));
    let spawned = std::thread::Builder::new().name("linux-host-display".into()).spawn(move || {
        let mut last_busy = Instant::now();
        loop {
            std::thread::sleep(DISPLAY_CHECK_EVERY);
            if !socket.exists() {
                last_busy = Instant::now();
                continue;
            }
            let sharing = current.lock().unwrap_or_else(|e| e.into_inner()).is_some();
            let busy = sharing || setup::display_in_use(display);
            if display_idle(busy, &mut last_busy, Instant::now()) {
                match setup::stop_virtual_display() {
                    Ok(()) => {
                        eprintln!("linux-host: the virtual display :{display} was idle; stopped")
                    }
                    Err(e) => eprintln!("linux-host: {e}"),
                }
                last_busy = Instant::now();
            }
        }
    });
    if let Err(e) = spawned {
        eprintln!("linux-host: the virtual display will not be stopped when idle: {e}");
    }
}

/// Holds one User DO socket until it closes; handles its pushes.
fn hold_socket(
    hub: &Arc<Hub>,
    dir: &std::path::Path,
    runtime: &std::path::Path,
    serve_args: &ServeCommand,
    current: &Current,
    applies_input: bool,
    serving_as: &serving::Serving,
) -> Res<()> {
    let mut ws = hub.user_socket()?;
    let mut last_ping = Instant::now();
    let mut last_consent = Instant::now();
    let mut last_identity = Instant::now();
    loop {
        if last_identity.elapsed() >= serving::WATCH_EVERY {
            // No longer this desktop's identity: `run` stops the session and exits.
            if serving_as.changed(dir).is_some() {
                return Ok(());
            }
            last_identity = Instant::now();
        }
        if last_consent.elapsed() >= CONSENT_EVERY {
            // `enable --view-only` while this runs: a control session stops now.
            let consent = LocalConsent::load(dir);
            if let Some(id) = withdraw_unconsented(current, consent, applies_input) {
                eprintln!(
                    "linux-host: this desktop's consent no longer allows the session; stopped"
                );
                end_later(hub, &id, "host_stopped");
            }
            last_consent = Instant::now();
        }
        if last_ping.elapsed() >= PING_EVERY {
            // Exactly these bytes: the hub's auto-response matches them.
            ws.send_text(r#"{"type":"ping"}"#)?;
            last_ping = Instant::now();
        }
        match ws.recv(Duration::from_secs(1))? {
            None => {}
            Some(Message::Closed(code, reason)) => {
                return match code {
                    4001 => Err(HubError {
                        status: 403,
                        code: "device_removed".into(),
                        message: "this desktop was removed from the account".into(),
                    }
                    .into()),
                    4003 => Err(HubError {
                        status: 403,
                        code: "device_removed".into(),
                        message: "this desktop was signed out".into(),
                    }
                    .into()),
                    _ => Err(format!("socket closed ({code} {})", printable(&reason)).into()),
                };
            }
            Some(Message::Text(text)) => {
                let Ok(push) = serde_json::from_str::<Value>(&text) else { continue };
                handle_push(hub, &push, dir, runtime, serve_args, current, applies_input);
            }
        }
    }
}

/// What a host `session.ticket` push leads to.
#[derive(Debug)]
enum OnTicket {
    /// Serve it; whether view only.
    Serve(Ticket, bool),
    /// End the session unserved: its id, the reason given to the hub, and why.
    End(String, &'static str, String),
    /// Nothing to serve or end: why.
    Drop(String),
}

/// Both devices share one account (`ownerKind: "user"`, from the hub's authenticated
/// record, never the viewer). Missing (older hub) or other owners are not own.
fn own_account(push: &Value) -> bool {
    push.get("ownerKind").and_then(Value::as_str) == Some("user")
}

/// Answers a host ticket `push`. An unparsable ticket is ended too, like the Mac host:
/// the hub approved it and only `/end` closes it.
///
/// The person's own device (``own_account``) is never refused a shared screen (Leo,
/// 2026-11-17, ask-834a26b463: "if i've connected, i need to share the screen"): on a
/// `--view-only` desktop a control ticket is served as a `view` session, not ended.
/// Refusals end `consent_required`, as on Mac, so the viewer reads why.
fn on_ticket(push: &Value, admit: impl Fn(&str) -> Option<bool>) -> OnTicket {
    let mut ticket = match Ticket::from_push(push) {
        Ok(t) => t,
        Err(e) => {
            return match push["sessionId"].as_str().filter(|id| !id.is_empty()) {
                Some(id) => OnTicket::End(id.to_owned(), "failed", format!("ticket refused: {e}")),
                None => OnTicket::Drop(e.to_string()),
            }
        }
    };
    if let Some(view_only) = admit(&ticket.scope) {
        return OnTicket::Serve(ticket, view_only);
    }
    if own_account(push) && ticket.scope == "full" && admit("view").is_some() {
        // Watched as a view session (`withdraw_unconsented` reads this scope).
        ticket.scope = "view".to_owned();
        return OnTicket::Serve(ticket, true);
    }
    OnTicket::End(
        ticket.session_id,
        "consent_required",
        format!("a {} session is not allowed on this desktop", printable(&ticket.scope)),
    )
}

fn handle_push(
    hub: &Arc<Hub>,
    push: &Value,
    dir: &std::path::Path,
    runtime: &std::path::Path,
    serve_args: &ServeCommand,
    current: &Current,
    applies_input: bool,
) {
    let pending = Pending::new(runtime);
    match push["type"].as_str() {
        Some("session.request") => {
            let Ok(mut request) =
                serde_json::from_value::<consent::Request>(push["session"].clone())
            else {
                return;
            };
            request.received_ms = now_ms();
            match consent::on_request(&request) {
                consent::OnRequest::AskThePerson => {
                    eprintln!("{}", ask_line(&request));
                    if let Err(e) = pending.add(request, now_ms()) {
                        eprintln!("linux-host: request not recorded: {e}");
                    }
                }
            }
        }
        Some("session.ticket") if push["role"].as_str() == Some("host") => {
            match on_ticket(push, |scope| admit(dir, scope, applies_input)) {
                OnTicket::Serve(ticket, view_only) => {
                    start_session(hub, ticket, view_only, serve_args, current);
                }
                OnTicket::End(id, reason, why) => {
                    eprintln!("linux-host: {why}; ended");
                    end_later(hub, &id, reason);
                }
                OnTicket::Drop(why) => eprintln!("linux-host: ticket refused: {why}"),
            }
        }
        Some("session.revoked" | "session.ended" | "session.denied") => {
            let Some(id) = push["sessionId"].as_str() else { return };
            let _ = pending.remove(id, now_ms());
            let guard = current.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(served) = guard.as_ref() {
                if served.id == id {
                    served.stop.store(true, Ordering::SeqCst);
                }
            }
        }
        _ => {}
    }
}

fn start_session(
    hub: &Arc<Hub>,
    ticket: Ticket,
    view_only: bool,
    serve_args: &ServeCommand,
    current: &Current,
) {
    let stop = Arc::new(AtomicBool::new(false));
    {
        let mut guard = current.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(old) = guard.take() {
            // One viewer, the newest; a reattach replaces its own.
            old.stop.store(true, Ordering::SeqCst);
            if old.id != ticket.session_id {
                end_later(hub, &old.id, "replaced");
            }
        }
        *guard = Some(Served {
            id: ticket.session_id.clone(),
            scope: ticket.scope.clone(),
            stop: stop.clone(),
        });
    }
    let (hub, args, current) = (hub.clone(), serve_args.clone(), current.clone());
    let spawned = std::thread::Builder::new().name("linux-host-session".into()).spawn(move || {
        eprintln!(
            "linux-host: serving a {} session for {}",
            if view_only { "view" } else { "control" },
            printable(&ticket.peer_name)
        );
        // No graphical session here: the virtual display starts now, for this share.
        if let Some(display) = setup::virtual_display() {
            if let Err(e) = setup::ensure_virtual_display(display) {
                eprintln!("linux-host: {e}");
            }
        }
        let ended = session::serve(&hub, &ticket, view_only, &args, &stop);
        eprintln!("linux-host: session ended: {}", ended.reason);
        if let Some(reason) = ended.tell_hub.as_deref() {
            if let Err(e) = hub.end(&ticket.session_id, reason) {
                eprintln!("linux-host: end not sent: {e}");
            }
        }
        let mut guard = current.lock().unwrap_or_else(|e| e.into_inner());
        let ours = |s: &Served| s.id == ticket.session_id && Arc::ptr_eq(&s.stop, &stop);
        if guard.as_ref().is_some_and(ours) {
            *guard = None;
        }
    });
    if let Err(e) = spawned {
        eprintln!("linux-host: session not started: {e}");
    }
}

/// `/end` off the socket thread.
fn end_later(hub: &Arc<Hub>, id: &str, reason: &'static str) {
    let (hub, id) = (hub.clone(), id.to_owned());
    let _ = std::thread::Builder::new().name("linux-host-end".into()).spawn(move || {
        if let Err(e) = hub.end(&id, reason) {
            eprintln!("linux-host: end not sent: {e}");
        }
    });
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod join_consent_tests;
