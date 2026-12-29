//! What kind of device a machine is, and the one glyph each kind draws.
//!
//! Leo, 2026-11-14: "i recall lawrence asked lucas to add nicer icons for stuff i think we can have
//! them too for these? if we don't already... across all the remote related areas". Every place
//! the app shows a machine (Screen Sharing's devices, the sidebar's machines, Add a Device, the
//! location picker, a remote chat's header) draws the glyph [`DeviceKind::symbol`] names: native
//! views draw that SF Symbol, and the web views draw the same symbol's vector paths
//! (`webviews/src/ui/deviceGlyphs.ts`, keyed by the table [`glyph_table_json`] writes).
//!
//! A machine says what it is itself ([`this_device`]): acpmux puts it in its `host_health` reply,
//! so a peer's row carries its kind. On macOS that is the hardware model (`sysctl hw.model`, read
//! once); on Linux whether a desktop is installed or running, whether a cmux screen host is set up
//! for the user acpmux runs as, the DMI chassis and whether it is a virtual machine. A Cloud machine is one by where its record comes from ([`DeviceKind::Cloud`]),
//! not by anything it reports. A kind nothing tells is [`DeviceKind::Generic`].

use serde::{Deserialize, Serialize};

/// What a device is, as a person names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum DeviceKind {
    #[serde(rename = "macbook")]
    MacBook,
    MacMini,
    #[serde(rename = "imac")]
    IMac,
    MacStudio,
    MacPro,
    /// A Linux machine with a desktop (installed or running, or the virtual display a cmux screen
    /// host starts on demand), or a Linux laptop or desktop chassis.
    LinuxDesktop,
    /// A Linux machine with no desktop: a server, a VM or a container.
    LinuxServer,
    /// A cmux Cloud machine (or another machine reached as a Cloud peer).
    Cloud,
    #[serde(rename = "iphone")]
    IPhone,
    #[serde(rename = "ipad")]
    IPad,
    /// Nothing says what it is.
    Generic,
}

impl DeviceKind {
    /// Every kind, in the order a gallery shows them.
    pub const ALL: [DeviceKind; 11] = [
        DeviceKind::MacBook,
        DeviceKind::MacMini,
        DeviceKind::IMac,
        DeviceKind::MacStudio,
        DeviceKind::MacPro,
        DeviceKind::LinuxDesktop,
        DeviceKind::LinuxServer,
        DeviceKind::Cloud,
        DeviceKind::IPhone,
        DeviceKind::IPad,
        DeviceKind::Generic,
    ];

    /// The wire name (`mac-mini`), as records and the web carry it.
    pub const fn as_str(self) -> &'static str {
        match self {
            DeviceKind::MacBook => "macbook",
            DeviceKind::MacMini => "mac-mini",
            DeviceKind::IMac => "imac",
            DeviceKind::MacStudio => "mac-studio",
            DeviceKind::MacPro => "mac-pro",
            DeviceKind::LinuxDesktop => "linux-desktop",
            DeviceKind::LinuxServer => "linux-server",
            DeviceKind::Cloud => "cloud",
            DeviceKind::IPhone => "iphone",
            DeviceKind::IPad => "ipad",
            DeviceKind::Generic => "generic",
        }
    }

    pub(crate) const fn parse_exact(name: &str) -> Option<DeviceKind> {
        match name.as_bytes() {
            b"macbook" => Some(DeviceKind::MacBook),
            b"mac-mini" => Some(DeviceKind::MacMini),
            b"imac" => Some(DeviceKind::IMac),
            b"mac-studio" => Some(DeviceKind::MacStudio),
            b"mac-pro" => Some(DeviceKind::MacPro),
            b"linux-desktop" => Some(DeviceKind::LinuxDesktop),
            b"linux-server" => Some(DeviceKind::LinuxServer),
            b"cloud" => Some(DeviceKind::Cloud),
            b"iphone" => Some(DeviceKind::IPhone),
            b"ipad" => Some(DeviceKind::IPad),
            b"generic" => Some(DeviceKind::Generic),
            _ => None,
        }
    }

    /// The kind a wire name names; an unknown name (a newer peer's kind) is [`DeviceKind::Generic`].
    pub const fn parse(name: &str) -> DeviceKind {
        match Self::parse_exact(name) {
            Some(kind) => kind,
            None => DeviceKind::Generic,
        }
    }

    /// The SF Symbol this kind draws: the one mapping from kind to glyph. Native views draw the
    /// symbol by this name; the web draws its vector paths, exported under the same name.
    pub const fn symbol(self) -> &'static str {
        match self {
            DeviceKind::MacBook => "macbook.gen2",
            DeviceKind::MacMini => "macmini",
            DeviceKind::IMac => "desktopcomputer",
            DeviceKind::MacStudio => "macstudio",
            DeviceKind::MacPro => "macpro.gen3",
            DeviceKind::LinuxDesktop => "pc",
            DeviceKind::LinuxServer => "server.rack",
            DeviceKind::Cloud => "cloud",
            DeviceKind::IPhone => "iphone",
            DeviceKind::IPad => "ipad",
            DeviceKind::Generic => "display",
        }
    }

    /// The kind an OS name alone tells (a network node's or a joined machine's `platform`): a
    /// phone or tablet OS says so; a computer's OS says nothing of its model.
    pub fn from_os(os: &str) -> DeviceKind {
        if os.eq_ignore_ascii_case("ios") {
            DeviceKind::IPhone
        } else if os.eq_ignore_ascii_case("ipados") {
            DeviceKind::IPad
        } else {
            DeviceKind::Generic
        }
    }

    /// The kind a Mac's hardware model identifier (`sysctl hw.model`: `MacBookAir10,1`,
    /// `Mac14,3`) names. Apple silicon models after the M1 are all `MacNN,M`, so those are read
    /// from [`APPLE_SILICON_MODELS`]; a model not in it is [`DeviceKind::Generic`].
    pub fn from_mac_model(model: &str) -> DeviceKind {
        let model = model.trim();
        let bytes = model.as_bytes();
        // Fast O(1) dispatch for Apple silicon `Mac13..16,M` models (lengths 7 or 8).
        if let Some(rest) = bytes.strip_prefix(b"Mac1") {
            let kind = match rest {
                [b'3', b',', b'1' | b'2'] => Some(DeviceKind::MacStudio),
                [b'4', b',', b'2' | b'5' | b'6' | b'7' | b'9'] => Some(DeviceKind::MacBook),
                [b'4', b',', b'3'] => Some(DeviceKind::MacMini),
                [b'4', b',', b'8'] => Some(DeviceKind::MacPro),
                [b'4', b',', b'1', b'0' | b'5'] => Some(DeviceKind::MacBook),
                [b'4', b',', b'1', b'2'] => Some(DeviceKind::MacMini),
                [b'4', b',', b'1', b'3' | b'4'] => Some(DeviceKind::MacStudio),
                [b'5', b',', b'4' | b'5'] => Some(DeviceKind::IMac),
                [b'5', b',', b'3' | b'6' | b'7' | b'8' | b'9'] => Some(DeviceKind::MacBook),
                [b'5', b',', b'1', b'0' | b'1' | b'2' | b'3'] => Some(DeviceKind::MacBook),
                [b'5', b',', b'1', b'4'] => Some(DeviceKind::MacStudio),
                [b'6', b',', b'2' | b'3'] => Some(DeviceKind::IMac),
                [b'6', b',', b'1' | b'5' | b'6' | b'7' | b'8'] => Some(DeviceKind::MacBook),
                [b'6', b',', b'9'] => Some(DeviceKind::MacStudio),
                [b'6', b',', b'1', b'0' | b'1'] => Some(DeviceKind::MacMini),
                [b'6', b',', b'1', b'2' | b'3'] => Some(DeviceKind::MacBook),
                _ => None,
            };
            if let Some(kind) = kind {
                return kind;
            }
        }
        // The older names say their line before the ASCII digits and comma.
        let mut end = bytes.len();
        while let Some(&b) = end.checked_sub(1).and_then(|i| bytes.get(i)) {
            if b.is_ascii_digit() || b == b',' {
                end = end.saturating_sub(1);
            } else {
                break;
            }
        }
        match bytes.get(..end).unwrap_or(&[]) {
            b"MacBook" | b"MacBookAir" | b"MacBookPro" => DeviceKind::MacBook,
            b"Macmini" => DeviceKind::MacMini,
            b"iMac" | b"iMacPro" => DeviceKind::IMac,
            b"MacPro" => DeviceKind::MacPro,
            _ => DeviceKind::Generic,
        }
    }
}

impl std::fmt::Display for DeviceKind {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Apple silicon `MacNN,M` model identifiers (Apple's own lists, M1 Mac Studio through M4).
pub const APPLE_SILICON_MODELS: &[(&str, DeviceKind)] = &[
    ("Mac13,1", DeviceKind::MacStudio),
    ("Mac13,2", DeviceKind::MacStudio),
    ("Mac14,2", DeviceKind::MacBook),
    ("Mac14,3", DeviceKind::MacMini),
    ("Mac14,5", DeviceKind::MacBook),
    ("Mac14,6", DeviceKind::MacBook),
    ("Mac14,7", DeviceKind::MacBook),
    ("Mac14,8", DeviceKind::MacPro),
    ("Mac14,9", DeviceKind::MacBook),
    ("Mac14,10", DeviceKind::MacBook),
    ("Mac14,12", DeviceKind::MacMini),
    ("Mac14,13", DeviceKind::MacStudio),
    ("Mac14,14", DeviceKind::MacStudio),
    ("Mac14,15", DeviceKind::MacBook),
    ("Mac15,3", DeviceKind::MacBook),
    ("Mac15,4", DeviceKind::IMac),
    ("Mac15,5", DeviceKind::IMac),
    ("Mac15,6", DeviceKind::MacBook),
    ("Mac15,7", DeviceKind::MacBook),
    ("Mac15,8", DeviceKind::MacBook),
    ("Mac15,9", DeviceKind::MacBook),
    ("Mac15,10", DeviceKind::MacBook),
    ("Mac15,11", DeviceKind::MacBook),
    ("Mac15,12", DeviceKind::MacBook),
    ("Mac15,13", DeviceKind::MacBook),
    ("Mac15,14", DeviceKind::MacStudio),
    ("Mac16,1", DeviceKind::MacBook),
    ("Mac16,2", DeviceKind::IMac),
    ("Mac16,3", DeviceKind::IMac),
    ("Mac16,5", DeviceKind::MacBook),
    ("Mac16,6", DeviceKind::MacBook),
    ("Mac16,7", DeviceKind::MacBook),
    ("Mac16,8", DeviceKind::MacBook),
    ("Mac16,9", DeviceKind::MacStudio),
    ("Mac16,10", DeviceKind::MacMini),
    ("Mac16,11", DeviceKind::MacMini),
    ("Mac16,12", DeviceKind::MacBook),
    ("Mac16,13", DeviceKind::MacBook),
];

/// What a Linux machine says of itself, read by [`linux_facts`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LinuxFacts {
    /// A desktop session is installed (`/usr/share/xsessions`, `/usr/share/wayland-sessions`).
    pub desktop_installed: bool,
    /// A display server is up now (an X11 socket in `/tmp/.X11-unix`, a Wayland socket).
    pub display_running: bool,
    /// `/sys/class/dmi/id/chassis_type` (SMBIOS 3.0 7.4.1), when there is one.
    pub chassis_type: Option<u8>,
    /// A hypervisor or container runs it (the `hypervisor` CPU flag, a VM's DMI vendor, `/.dockerenv`).
    pub virtual_machine: bool,
    /// A cmux screen host is set up for this user ([`screen_host_installed`]): `cmux-rd linux-host
    /// enable` wrote its user unit. On a machine with no graphical session the host makes its
    /// virtual display (Xvfb) when a share starts, so before that there is no X socket to see;
    /// the unit is what says the screen can be shared.
    pub screen_host: bool,
}

impl LinuxFacts {
    /// The kind these facts tell: a desktop installed or running, or a screen host set up (its
    /// virtual display is a desktop the hub shares), is a desktop; else a laptop or desktop
    /// chassis on bare metal is; everything else (a VM, a rack, no DMI) is a server.
    pub fn kind(&self) -> DeviceKind {
        if self.desktop_installed || self.display_running || self.screen_host {
            return DeviceKind::LinuxDesktop;
        }
        // SMBIOS chassis types of a machine a person sits at: desktop, low profile, pizza box,
        // mini tower, tower, portable, laptop, notebook, hand held, all in one, sub notebook,
        // space-saving, lunch box, tablet, convertible, detachable, mini PC, stick PC.
        const PERSONAL_MASK: u64 = (1_u64 << 3)
            | (1_u64 << 4)
            | (1_u64 << 5)
            | (1_u64 << 6)
            | (1_u64 << 7)
            | (1_u64 << 8)
            | (1_u64 << 9)
            | (1_u64 << 10)
            | (1_u64 << 11)
            | (1_u64 << 13)
            | (1_u64 << 14)
            | (1_u64 << 15)
            | (1_u64 << 16)
            | (1_u64 << 30)
            | (1_u64 << 31)
            | (1_u64 << 32)
            | (1_u64 << 35)
            | (1_u64 << 36);
        match self.chassis_type {
            Some(t)
                if !self.virtual_machine
                    && PERSONAL_MASK.checked_shr(u32::from(t)).is_some_and(|m| (m & 1) != 0) =>
            {
                DeviceKind::LinuxDesktop
            }
            _ => DeviceKind::LinuxServer,
        }
    }
}

/// DMI vendor or product words of a virtual machine.
const VM_WORDS: [&str; 14] = [
    "qemu",
    "kvm",
    "vmware",
    "virtualbox",
    "innotek",
    "xen",
    "bochs",
    "parallels",
    "virtual machine",
    "amazon ec2",
    "google compute engine",
    "digitalocean",
    "openstack",
    "hetzner",
];

/// The screen host's user unit, as `cmux-rd linux-host enable` writes it under the user's
/// systemd unit directory (`cmux-rd-host`'s `linux_host/setup.rs`, `HOST_UNIT`).
pub const SCREEN_HOST_UNIT: &str = "cmux-screen-host.service";

/// Whether a cmux screen host is set up under `config_home` (`$XDG_CONFIG_HOME`, else
/// `$HOME/.config`): its user unit `systemd/user/cmux-screen-host.service` is there. One stat.
pub fn screen_host_installed(config_home: &std::path::Path) -> bool {
    config_home.join("systemd").join("user").join(SCREEN_HOST_UNIT).is_file()
}

/// Where a person picks their own machine's glyph, under the config home: one wire name
/// (`mac-studio`, `linux-server`, `ipad`...) in `cmux/device-kind`. Leo, 2026-10-20: "if you want to
/// add your own icon for your machine, sure".
pub const CHOSEN_KIND_FILE: &str = "cmux/device-kind";

/// The kind a person chose for this machine under `config_home` ([`CHOSEN_KIND_FILE`]); none when
/// the file is absent, empty or names no kind (a typo keeps the detected glyph, never `generic`).
pub fn chosen_kind_in(config_home: &std::path::Path) -> Option<DeviceKind> {
    let text = std::fs::read_to_string(config_home.join(CHOSEN_KIND_FILE)).ok()?;
    DeviceKind::parse_exact(text.trim())
}

/// The kind every view of this machine draws: the one its person chose ([`chosen_kind_in`]),
/// else what the hardware says ([`this_device`]). Read on every ask (one small read), so a pick
/// shows without a restart. Only the glyph follows the pick: what Screen Sharing offers reads the
/// hardware's own kind.
pub fn shown_kind() -> DeviceKind {
    user_config_home().and_then(|home| chosen_kind_in(&home)).unwrap_or_else(|| this_device().kind)
}

/// This user's config home (`$XDG_CONFIG_HOME`, else `$HOME/.config`), as `cmux-rd` resolves it.
fn user_config_home() -> Option<std::path::PathBuf> {
    match std::env::var_os("XDG_CONFIG_HOME").filter(|v| !v.is_empty()) {
        Some(dir) => Some(dir.into()),
        None => std::env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .map(|home| std::path::PathBuf::from(home).join(".config")),
    }
}

/// Reads [`LinuxFacts`] from `root` (`/` on a real machine; a fixture directory in tests), with no
/// screen host. Only small files and directory listings: no process is started.
pub fn linux_facts(root: &std::path::Path) -> LinuxFacts {
    linux_facts_for(root, None)
}

/// [`linux_facts`], and whether a screen host is set up under `config_home` (the user's config
/// home; a fixture directory in tests).
fn contains_ascii_icase(haystack: &[u8], needle: &[u8]) -> bool {
    let Some((&first, _)) = needle.split_first() else {
        return true;
    };
    if haystack.len() < needle.len() {
        return false;
    }
    haystack.windows(needle.len()).any(|w| {
        w.first().is_some_and(|b| b.eq_ignore_ascii_case(&first)) && w.eq_ignore_ascii_case(needle)
    })
}

fn read_small_trimmed_u8(path: &std::path::Path) -> Option<u8> {
    use std::io::Read as _;
    let mut file = std::fs::File::open(path).ok()?;
    let mut buf = [0_u8; 32];
    let n = file.read(&mut buf).ok()?;
    let text = std::str::from_utf8(buf.get(..n)?).ok()?;
    text.trim().parse().ok()
}

fn has_non_empty_trimmed_file(path: &std::path::Path) -> bool {
    use std::io::Read as _;
    let Ok(mut file) = std::fs::File::open(path) else {
        return false;
    };
    let mut buf = [0_u8; 64];
    loop {
        match file.read(&mut buf) {
            Ok(0) | Err(_) => return false,
            Ok(n) => {
                if let Some(chunk) = buf.get(..n)
                    && chunk.iter().any(|b| !b.is_ascii_whitespace())
                {
                    return true;
                }
            }
        }
    }
}

fn line_has_hypervisor_token(line: &[u8]) -> bool {
    line.split(|b| b.is_ascii_whitespace()).any(|tok| tok == b"hypervisor")
}

fn cpu_flags_has_hypervisor(root: &std::path::Path) -> bool {
    use std::io::Read as _;
    let Ok(mut file) = std::fs::File::open(root.join("proc/cpuinfo")) else {
        return false;
    };
    let mut buf = [0_u8; 4096];
    let mut used = 0_usize;
    loop {
        let Some(dst) = buf.get_mut(used..) else {
            return false;
        };
        let n = match file.read(dst) {
            Ok(0) => {
                if used > 0 {
                    let tail = buf.get(..used).unwrap_or(&[]);
                    if tail.starts_with(b"flags") {
                        return line_has_hypervisor_token(tail);
                    }
                }
                return false;
            }
            Ok(n) => n,
            Err(_) => return false,
        };
        let end = used.saturating_add(n);
        let filled = buf.get(..end).unwrap_or(&[]);
        let mut start = 0_usize;
        for (idx, &b) in filled.iter().enumerate() {
            if b == b'\n' {
                let line = filled.get(start..idx).unwrap_or(&[]);
                if line.starts_with(b"flags") {
                    return line_has_hypervisor_token(line);
                }
                start = idx.saturating_add(1);
            }
        }
        if start == 0 && end == buf.len() {
            if filled.starts_with(b"flags") {
                if line_has_hypervisor_token(filled) {
                    return true;
                }
                let mut rest = String::new();
                let _ = file.read_to_string(&mut rest);
                let first_line = rest.split('\n').next().unwrap_or("");
                return first_line.split_whitespace().any(|f| f == "hypervisor");
            }
            used = 0;
        } else {
            let rem = end.saturating_sub(start);
            if start > 0 && rem > 0 {
                for offset in 0..rem {
                    if let Some(&byte) = buf.get(start.saturating_add(offset))
                        && let Some(dst) = buf.get_mut(offset)
                    {
                        *dst = byte;
                    }
                }
            }
            used = rem;
        }
    }
}

fn dmi_has_vm_word(root: &std::path::Path) -> bool {
    use std::io::Read as _;
    let mut buf = [0_u8; 512];
    let mut len = 0_usize;
    let mut overflow: Option<Vec<u8>> = None;
    for (idx, rel) in
        ["sys/class/dmi/id/sys_vendor", "sys/class/dmi/id/product_name"].into_iter().enumerate()
    {
        if idx > 0 {
            if let Some(vec) = overflow.as_mut() {
                vec.push(b' ');
            } else if let Some(slot) = buf.get_mut(len) {
                *slot = b' ';
                len = len.saturating_add(1);
            } else {
                let mut vec = buf.to_vec();
                vec.push(b' ');
                overflow = Some(vec);
            }
        }
        let Ok(mut file) = std::fs::File::open(root.join(rel)) else {
            continue;
        };
        if let Some(vec) = overflow.as_mut() {
            let _ = file.read_to_end(vec);
            continue;
        }
        while let Some(tail) = buf.get_mut(len..) {
            if tail.is_empty() {
                let mut vec = buf.to_vec();
                let _ = file.read_to_end(&mut vec);
                overflow = Some(vec);
                break;
            }
            match file.read(tail) {
                Ok(0) | Err(_) => break,
                Ok(n) => len = len.saturating_add(n),
            }
        }
    }
    let haystack: &[u8] = match overflow.as_deref() {
        Some(vec) => vec,
        None => buf.get(..len).unwrap_or(&[]),
    };
    VM_WORDS.iter().any(|w| contains_ascii_icase(haystack, w.as_bytes()))
}

fn has_wayland_socket(root: &std::path::Path) -> bool {
    std::fs::read_dir(root.join("run/user")).is_ok_and(|users| {
        users.filter_map(Result::ok).any(|user| {
            std::fs::read_dir(user.path()).is_ok_and(|mut entries| {
                entries.any(|e| {
                    e.is_ok_and(|e| {
                        let name = e.file_name();
                        let bytes = name.as_encoded_bytes();
                        bytes.starts_with(b"wayland-") && !bytes.ends_with(b".lock")
                    })
                })
            })
        })
    })
}

pub fn linux_facts_for(
    root: &std::path::Path,
    config_home: Option<&std::path::Path>,
) -> LinuxFacts {
    let listed = |path: &str| {
        std::fs::read_dir(root.join(path)).is_ok_and(|mut entries| {
            entries
                .any(|e| e.is_ok_and(|e| e.file_name().as_encoded_bytes().ends_with(b".desktop")))
        })
    };
    let has_entry = |path: &str, prefix: &[u8]| {
        std::fs::read_dir(root.join(path)).is_ok_and(|mut entries| {
            entries.any(|e| e.is_ok_and(|e| e.file_name().as_encoded_bytes().starts_with(prefix)))
        })
    };
    LinuxFacts {
        desktop_installed: listed("usr/share/xsessions") || listed("usr/share/wayland-sessions"),
        display_running: has_entry("tmp/.X11-unix", b"X") || has_wayland_socket(root),
        chassis_type: read_small_trimmed_u8(&root.join("sys/class/dmi/id/chassis_type")),
        virtual_machine: root.join(".dockerenv").exists()
            || cpu_flags_has_hypervisor(root)
            || dmi_has_vm_word(root)
            || has_non_empty_trimmed_file(&root.join("sys/hypervisor/type")),
        screen_host: config_home.is_some_and(screen_host_installed),
    }
}

/// This machine's own kind and, on a Mac, its model identifier. The hardware is read once per
/// process; whether a Linux machine's screen host is set up is checked on every ask (one stat),
/// so a host enabled after acpmux started makes the machine viewable without a restart.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ThisDevice {
    pub kind: DeviceKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

/// This machine's [`ThisDevice`]: the model read the first time it is asked.
#[cfg(target_os = "macos")]
pub fn this_device() -> ThisDevice {
    static THIS: std::sync::OnceLock<ThisDevice> = std::sync::OnceLock::new();
    THIS.get_or_init(|| {
        let model = mac_model();
        ThisDevice {
            kind: model.as_deref().map(DeviceKind::from_mac_model).unwrap_or(DeviceKind::Generic),
            model,
        }
    })
    .clone()
}

/// This machine's [`ThisDevice`]: the hardware and desktop read the first time it is asked,
/// the screen host on every ask.
#[cfg(target_os = "linux")]
pub fn this_device() -> ThisDevice {
    static FACTS: std::sync::OnceLock<LinuxFacts> = std::sync::OnceLock::new();
    let facts = LinuxFacts {
        screen_host: user_config_home().is_some_and(|home| screen_host_installed(&home)),
        ..FACTS.get_or_init(|| linux_facts(std::path::Path::new("/"))).clone()
    };
    ThisDevice { kind: facts.kind(), model: None }
}

/// This machine's [`ThisDevice`]: nothing tells the kind here.
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub fn this_device() -> ThisDevice {
    ThisDevice { kind: DeviceKind::Generic, model: None }
}

/// `sysctl hw.model` (`Mac14,3`).
#[cfg(target_os = "macos")]
fn mac_model() -> Option<String> {
    let mut buffer = [0u8; 64];
    let mut size = buffer.len();
    // SAFETY: a NUL-terminated name, and sysctl writes at most `size` bytes into the live buffer.
    let rc = unsafe {
        libc::sysctlbyname(
            c"hw.model".as_ptr(),
            buffer.as_mut_ptr().cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    if rc != 0 {
        return None;
    }
    let text = std::ffi::CStr::from_bytes_until_nul(&buffer).ok()?.to_str().ok()?.trim();
    (!text.is_empty()).then(|| text.to_owned())
}

/// The kind-to-symbol table as JSON (`{"macbook": "macbook.gen2", …}`, in [`DeviceKind::ALL`]'s
/// order): the web's copy, `webviews/src/ui/deviceGlyphKinds.json`, is this text, and a test here
/// keeps it so.
const GLYPH_TABLE_JSON: &str = "{\n  \"macbook\": \"macbook.gen2\",\n  \"mac-mini\": \"macmini\",\n  \"imac\": \"desktopcomputer\",\n  \"mac-studio\": \"macstudio\",\n  \"mac-pro\": \"macpro.gen3\",\n  \"linux-desktop\": \"pc\",\n  \"linux-server\": \"server.rack\",\n  \"cloud\": \"cloud\",\n  \"iphone\": \"iphone\",\n  \"ipad\": \"ipad\",\n  \"generic\": \"display\"\n}\n";

pub fn glyph_table_json() -> String {
    GLYPH_TABLE_JSON.to_owned()
}

/// What the Screen Sharing page offers for a machine of each kind.
pub mod screen;

#[cfg(test)]
mod tests;
