//! The Cloud actions' argument checks. The app sends the invocation's
//! arguments as JSON (`string`, `int`, `bool`; a CLI flag given with no value
//! arrives as `true`) and gets the checked value or the refusal.

use std::fmt::Write as _;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::Said;

/// An invocation's arguments.
pub type Args = Map<String, Value>;

/// A checked value, or why the run is refused.
pub type Checked<T> = Result<T, Said>;

fn text<'a>(args: &'a Args, name: &str) -> Option<&'a str> {
    args.get(name).and_then(Value::as_str)
}

fn int(args: &Args, name: &str) -> Option<i64> {
    args.get(name).and_then(|value| if value.is_f64() { None } else { value.as_i64() })
}

fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Trimmed of spaces and tabs only (newlines kept), as `.whitespaces` trims.
fn trim_spaces(value: &str) -> &str {
    value.trim_matches(|c: char| c.is_whitespace() && !is_newline(c))
}

/// Trimmed of all white space and newlines.
fn trimmed<'a>(args: &'a Args, name: &str) -> Option<&'a str> {
    text(args, name).map(str::trim)
}

/// A trimmed, non-empty text argument, else `missing`.
fn required(args: &Args, name: &str, missing: Said) -> Checked<String> {
    match trimmed(args, name) {
        Some(value) if !value.is_empty() => Ok(value.to_owned()),
        _ => Err(missing),
    }
}

/// `~` and `~/…` under `home`: a quoted `~/boot.sh` reaches the app unexpanded.
pub fn expanding_home(path: &str, home: &str) -> String {
    match path.strip_prefix('~') {
        Some(rest) if rest.is_empty() || rest.starts_with('/') => {
            let mut out = String::with_capacity(home.len().saturating_add(rest.len()));
            out.push_str(home);
            out.push_str(rest);
            out
        }
        _ => path.to_owned(),
    }
}

/// `cloud exec`'s `--command`.
pub fn command(args: &Args) -> Checked<String> {
    required(args, "command", Said::key("commandRequired"))
}

/// `--path` of the file verbs: absolute, no NUL, no `..` part, at most 4096 bytes.
pub fn file_path(args: &Args) -> Checked<String> {
    let path = trimmed(args, "path").unwrap_or("");
    let ok = path.starts_with('/')
        && path.len() <= 4096
        && !path.as_bytes().contains(&0)
        && !path.split('/').any(|part| part == "..");
    if ok { Ok(path.to_owned()) } else { Err(Said::key("filePathRequired")) }
}

/// `--port`: 1 through 65535.
pub fn port(args: &Args) -> Checked<u16> {
    int(args, "port")
        .and_then(|port| u16::try_from(port).ok())
        .filter(|&port| port >= 1)
        .ok_or_else(|| Said::key("invalidPort"))
}

/// The machine and port a Cloud port message names: the machine's name for the reader, its id
/// for the next command (`--target machine:<id>`), and the port (`<port>` when none was given).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct PortNames {
    pub name: String,
    pub id: String,
    pub port: Option<u16>,
}

impl PortNames {
    /// The message's values in order: name, id, port.
    pub fn values(&self) -> [String; 3] {
        let port = self.port.map_or_else(|| "<port>".to_owned(), |port| port.to_string());
        [self.name.clone(), self.id.clone(), port]
    }

    /// `key` with name, id, port and then `more`.
    pub fn said(&self, key: &'static str, more: &[&str]) -> Said {
        let mut args = Vec::with_capacity(3usize.saturating_add(more.len()));
        args.push(self.name.clone());
        args.push(self.id.clone());
        args.push(self.port.map_or_else(|| "<port>".to_owned(), |port| port.to_string()));
        for &value in more {
            args.push(value.to_owned());
        }
        Said { key, args, kind: None }
    }
}

/// `--port` of the port verbs, refused with the machine named and the command to run
/// (`portInvalid`: name, id, verb).
pub fn named_port(args: &Args, verb: &str, names: &PortNames) -> Checked<u16> {
    port(args).map_err(|_| Said::with("portInvalid", [names.name.as_str(), &names.id, verb]))
}

/// `cloud set-idle-pause --minutes`: `off` (0) or one of `choices`, as text or a number.
pub fn idle_pause_minutes(args: &Args, choices: &[i64]) -> Checked<i64> {
    let minutes = match args.get("minutes") {
        Some(Value::String(text)) => {
            let trimmed = trim_spaces(text);
            if trimmed.eq_ignore_ascii_case("off") { Some(0) } else { trimmed.parse::<i64>().ok() }
        }
        Some(value) if !value.is_f64() => value.as_i64(),
        _ => None,
    };
    match minutes {
        Some(minutes) if choices.contains(&minutes) => Ok(minutes),
        _ => {
            let mut listed =
                String::with_capacity(4usize.saturating_add(choices.len().saturating_mul(5)));
            listed.push_str("off");
            for &m in choices {
                if m > 0 {
                    let _ = write!(listed, ", {m}");
                }
            }
            Err(Said::with("idlePauseMustBeOneOf", [listed]))
        }
    }
}

/// `new-terminal-on-machine --workspace <id>`: none without one; a bare or blank flag refuses.
pub fn machine_workspace(args: &Args, machine: &str) -> Checked<Option<String>> {
    if !args.contains_key("workspace") {
        return Ok(None);
    }
    required(args, "workspace", Said::with("machineWorkspaceRequired", [machine])).map(Some)
}

/// The publication id an action takes in `--path`; `missing` names it.
pub fn id_argument(args: &Args, missing: &'static str) -> Checked<String> {
    required(args, "path", Said::key(missing))
}

/// `cloud open-browser --path`: where the tab opens on the port, `/` when absent; refused as
/// `portPathInvalid` with the machine and port named.
pub fn browser_path(args: &Args, names: &PortNames) -> Checked<String> {
    let path = text(args, "path").map(trim_spaces).unwrap_or("");
    if path.is_empty() {
        return Ok("/".to_owned());
    }
    let ok = path.starts_with('/')
        && path.len() <= 2048
        && !path.chars().any(|c| c.is_whitespace() || c.is_control());
    if ok { Ok(path.to_owned()) } else { Err(names.said("portPathInvalid", &[])) }
}

/// One text argument the action needs, by `check`: `publicKey` (scp), `contents` (file-write),
/// `snapshot`, `linkId` (preview-revoke), `key` (api-key-revoke).
/// A missing `linkId` is refused as `portFailed` with the machine and port in `names`.
pub fn needed(args: &Args, check: &str, names: &PortNames) -> Checked<String> {
    let raw = |name: &str, missing: Said| text(args, name).map(str::to_owned).ok_or(missing);
    match check {
        // Sent as given; only a blank one refuses.
        "publicKey" => match text(args, "publicKey") {
            Some(key) if !key.trim().is_empty() => Ok(key.to_owned()),
            _ => Err(Said::key("publicKeyRequired")),
        },
        "contents" => raw("contents", Said::key("fileContentsRequired")),
        "snapshot" => match text(args, "snapshot") {
            Some(id) if !id.is_empty() => Ok(id.to_owned()),
            _ => Err(Said::key("snapshotRequired")),
        },
        "linkId" => match text(args, "linkId") {
            Some(id) if !id.is_empty() => Ok(id.to_owned()),
            _ => Err(names.said("portFailed", &["linkId is required"])),
        },
        "key" => required(args, "key", Said::key("apiKeyRequired")),
        _ => Err(Said::text(format!("unknown argument check {check}"))),
    }
}

/// `cloud provision-api --port N [--name KEY]`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProvisionAPI {
    pub port: u16,
    pub name: Option<String>,
}

pub fn provision_api(args: &Args) -> Checked<ProvisionAPI> {
    let port = port(args)?;
    let name = trimmed(args, "name").filter(|name| !name.is_empty()).map(str::to_owned);
    Ok(ProvisionAPI { port, name })
}

/// `cloud apply-machine-config [--machine-config FILE]`: the file, else none (the automatic
/// source). A bare flag (no value) arrives as `true` and is refused, never read as none.
pub fn apply_machine_config(args: &Args, home: &str) -> Checked<Option<String>> {
    if !args.contains_key("machineConfig") {
        return Ok(None);
    }
    match text(args, "machineConfig") {
        Some(path) if !path.is_empty() => Ok(Some(expanding_home(path, home))),
        _ => Err(Said::with("machineConfigUnreadable", ["--machine-config"])),
    }
}

/// `cloud new-machine --size` -> (vCPUs, MiB) as the server's size ladder makes them from the
/// memory a create sends (the smallest row with that memory), so the answer says what the machine
/// gets. `resize-machine` sets vCPUs itself.
pub const CREATE_SIZES: [(&str, i64, i64); 4] =
    [("large", 8, 16_384), ("medium", 4, 8_192), ("small", 2, 4_096), ("xlarge", 12, 24_576)];

/// The smallest machine the VM API makes: 2 vCPU (cmux-platform `VM_API_BOUNDS.cpu[0]`), 4 GiB.
pub const SHAPE_FLOOR: (i64, i64) = (2, 4);
/// The largest shape a client sends: vCPU, GiB. The plan's own caps (NEXT Max: 32 vCPU, 64 GiB)
/// are the server's to answer (`cloud.size.locked` names the plan that has it).
pub const SHAPE_CEILING: (i64, i64) = (64, 256);

fn parse_shape_parts(size: &str) -> Option<(i64, i64, i64, i64)> {
    let (cpu, gib) = size.trim().split_once(['x', 'X'])?;
    let asked_cpu =
        cpu.trim().parse::<i64>().ok().filter(|cpu| (1..=SHAPE_CEILING.0).contains(cpu))?;
    let asked_gib =
        gib.trim().parse::<i64>().ok().filter(|gib| (1..=SHAPE_CEILING.1).contains(gib))?;
    Some((asked_cpu, asked_gib, asked_cpu.max(SHAPE_FLOOR.0), asked_gib.max(SHAPE_FLOOR.1)))
}

fn format_size_note(asked_cpu: i64, asked_gib: i64, cpu: i64, gib: i64) -> Option<String> {
    (asked_cpu != cpu || asked_gib != gib).then(|| {
        format!(
            "made {cpu} vCPU, {gib} GiB: the smallest Cloud machine is {} vCPU, {} GiB (asked {asked_cpu}x{asked_gib})",
            SHAPE_FLOOR.0, SHAPE_FLOOR.1
        )
    })
}

/// Any shape, as `VCPUxGIB` (`6x12`, `32x64`; `6X12` too): whole vCPUs and whole GiB. Leo,
/// 2026-11-29: "a user woudl literally want an arbitarry vm at any size from 1 to 64". Below the
/// floor is raised to it ([`size_note`] says so), never refused.
pub fn create_shape(size: &str) -> Option<(i64, i64)> {
    let (_, _, cpu, gib) = parse_shape_parts(size)?;
    Some((cpu, gib.saturating_mul(1024)))
}

/// The create size named `size`: (vCPUs, MiB). A ladder name, or any shape ([`create_shape`]).
pub fn create_size(size: &str) -> Option<(i64, i64)> {
    CREATE_SIZES
        .iter()
        .find(|(name, ..)| *name == size)
        .map(|&(_, cpu, memory)| (cpu, memory))
        .or_else(|| create_shape(size))
}

/// What the create made of `size` when it is not what was asked: a shape below the VM API's
/// floor (`1x2` is made 2 vCPU, 4 GiB). None when the machine is the shape asked.
pub fn size_note(size: &str) -> Option<String> {
    let (asked_cpu, asked_gib, cpu, gib) = parse_shape_parts(size)?;
    format_size_note(asked_cpu, asked_gib, cpu, gib)
}

const SIZE_WORDS_STR: &str = "large, medium, small, xlarge, or any VCPUxGIB such as 6x12 (2 to 64 vCPU, 4 to 256 GiB; the plan sets the top)";

/// The `--size` words a refusal lists: the ladder names, then the shape form.
pub fn size_words() -> String {
    SIZE_WORDS_STR.to_owned()
}

fn size_choices() -> Said {
    Said::with("sizeMustBeOneOf", [SIZE_WORDS_STR])
}

/// `cloud resize-machine`'s sizes, name -> (vCPUs, MiB); Pro allows up to 24 GiB.
pub const RESIZE_SIZES: [(&str, i64, i64); 4] =
    [("large", 8, 16_384), ("medium", 4, 8_192), ("small", 2, 4_096), ("xlarge", 16, 24_576)];

const RESIZE_SIZE_NAMES: &str = "large, medium, small, xlarge";

/// `--disk` bounds in GiB (the route's `VM_DISK_MB_MAX`); it takes 4 GiB steps.
pub const DISK_GIB: std::ops::RangeInclusive<i64> = 4..=256;

/// A checked `cloud resize-machine`: the size (with its vCPUs and MiB) and the disk, at least one.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Resize {
    pub size: Option<String>,
    pub cpu: Option<i64>,
    pub memory_mb: Option<i64>,
    pub disk_gib: Option<i64>,
    pub storage_mb: Option<i64>,
}

/// `cloud resize-machine --size`, `--disk`: a size from [`RESIZE_SIZES`] (else
/// `sizeMustBeOneOf`), a disk in [`DISK_GIB`] in 4 GiB steps, as a number or text (else
/// `resizeNeedsSizeOrDisk`, as is neither given). A bare flag arrives as `true` and is refused.
pub fn resize(args: &Args) -> Checked<Resize> {
    let mut request = Resize::default();
    if args.contains_key("size") {
        let (size, cpu, memory) = text(args, "size")
            .and_then(|size| RESIZE_SIZES.iter().find(|(name, ..)| *name == size))
            .ok_or_else(|| Said::with("sizeMustBeOneOf", [RESIZE_SIZE_NAMES]))?;
        request.size = Some((*size).to_owned());
        request.cpu = Some(*cpu);
        request.memory_mb = Some(*memory);
    }
    if args.contains_key("disk") {
        let disk = int(args, "disk")
            .or_else(|| text(args, "disk").and_then(|disk| trim_spaces(disk).parse::<i64>().ok()))
            .filter(|disk| DISK_GIB.contains(disk) && disk % 4 == 0)
            .ok_or_else(|| Said::with("resizeNeedsSizeOrDisk", [RESIZE_SIZE_NAMES]))?;
        request.disk_gib = Some(disk);
        request.storage_mb = disk.checked_mul(1024);
    }
    if request.size.is_none() && request.disk_gib.is_none() {
        return Err(Said::with("resizeNeedsSizeOrDisk", [RESIZE_SIZE_NAMES]));
    }
    Ok(request)
}

/// A machine name the create sends as given: 1 to 64 of `A-Z a-z 0-9 . _ -`, not starting
/// with `-`, and not `true` (a bare `--name`).
pub fn is_plain_name(name: &str) -> bool {
    (1..=64).contains(&name.len())
        && name != "true"
        && !name.starts_with('-')
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// The bootstrap a new machine runs: a plain script, or a lane host's.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BootstrapKind {
    #[default]
    Plain,
    Lane,
}

/// `cloud new-machine`'s options, checked. Reads no file: the app loads the script and the
/// machine config off the main thread before the create, and parses `repo` (its spec may
/// carry a token, so it is never echoed).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NewMachine {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    pub name: Option<String>,
    pub size: Option<String>,
    /// The vCPUs the create asks for, sent with ``memory_mb`` so the server makes exactly that
    /// shape (cmux-platform#2729 makes any whole vCPU / GiB a plan covers).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cpu: Option<i64>,
    pub memory_mb: Option<i64>,
    /// Why the machine is not the shape asked (a `1x2` made at the 2 vCPU floor).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size_note: Option<String>,
    pub persistent: bool,
    pub bootstrap_path: Option<String>,
    pub bootstrap_kind: BootstrapKind,
    pub machine_config_path: Option<String>,
    /// `--repo`, parsed: never the raw spec, so no login or token passes.
    pub repo: Option<crate::repo::MachineRepo>,
}

/// The invocation's `name`, `size`, `persistent`, `bootstrap`, `bootstrapScript`,
/// `machineConfig` and `repo`, with `~` under `home`.
pub fn new_machine(args: &Args, home: &str) -> Checked<NewMachine> {
    // A text flag given with no value (`--bootstrap-script` last on the line) arrives as `true`:
    // refuse it rather than make a machine without what was asked.
    for name in ["name", "size", "bootstrap", "bootstrapScript", "machineConfig", "repo"] {
        if let Some(value) = args.get(name)
            && value.as_str().is_none()
        {
            return Err(match name {
                "machineConfig" => Said::with("machineConfigUnreadable", ["--machine-config"]),
                "size" => size_choices(),
                "name" => Said::key("laneNeedsName"),
                "repo" => Said::key("repoUnrecognized"),
                _ => Said::key("bootstrapScriptRequired"),
            });
        }
    }
    let mut request = NewMachine::default();
    if let Some(provider) = args.get("provider") {
        let provider = provider
            .as_str()
            .filter(|provider| matches!(*provider, "gcp" | "own-host" | "freestyle"))
            .ok_or_else(|| Said::key("providerInvalid"))?;
        request.provider = Some(provider.to_owned());
    }
    if let Some(name) = trimmed(args, "name") {
        if !is_plain_name(name) {
            return Err(Said::key("machineNameInvalid"));
        }
        request.name = Some(name.to_owned());
    }
    if let Some(size) = text(args, "size") {
        let (cpu, memory, note) =
            if let Some(&(_, cpu, memory)) = CREATE_SIZES.iter().find(|(name, ..)| *name == size) {
                (cpu, memory, None)
            } else if let Some((asked_cpu, asked_gib, cpu, gib)) = parse_shape_parts(size) {
                (cpu, gib.saturating_mul(1024), format_size_note(asked_cpu, asked_gib, cpu, gib))
            } else {
                return Err(size_choices());
            };
        request.size = Some(size.trim().to_ascii_lowercase());
        request.cpu = Some(cpu);
        request.memory_mb = Some(memory);
        request.size_note = note;
    }
    request.persistent = match args.get("persistent") {
        Some(Value::Bool(on)) => *on,
        Some(Value::String(text)) => text == "true",
        _ => false,
    };
    let kind = text(args, "bootstrap").unwrap_or("none");
    let path = text(args, "bootstrapScript");
    if kind != "none" && kind != "lane" {
        return Err(Said::key("bootstrapScriptRequired"));
    }
    if kind == "lane" || path.is_some() {
        // A script alone runs as a plain bootstrap; `lane` also names the lane host.
        let path = path
            .filter(|path| !path.is_empty())
            .ok_or_else(|| Said::key("bootstrapScriptRequired"))?;
        request.bootstrap_path = Some(expanding_home(path, home));
        request.bootstrap_kind =
            if kind == "lane" { BootstrapKind::Lane } else { BootstrapKind::Plain };
    }
    if let Some(config) = text(args, "machineConfig") {
        if config.is_empty() {
            return Err(Said::with("machineConfigUnreadable", [config]));
        }
        request.machine_config_path = Some(expanding_home(config, home));
    }
    if request.bootstrap_kind == BootstrapKind::Lane && request.name.is_none() {
        return Err(Said::key("laneNeedsName"));
    }
    if let Some(spec) = text(args, "repo") {
        request.repo = Some(crate::repo::parse(spec)?);
    }
    Ok(request)
}

#[cfg(test)]
#[path = "args/tests.rs"]
mod tests;
