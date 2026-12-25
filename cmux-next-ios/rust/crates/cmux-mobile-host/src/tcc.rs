//! Which of macOS's per-folder privacy grants the cmux app holds, asked without a prompt.
//!
//! A folder macOS guards (`acpmux/data/protected-folders.json`) opens for an app that holds Full
//! Disk Access or that folder's own grant (System Settings > Privacy & Security > Files &
//! Folders). hostd is the app's child, so macOS charges its reads to the app: the Mac app's Files
//! pane and a phone see the same folders ("never fewer rights than the Mac app").
//!
//! `TCCAccessPreflight(service, options)` (TCC.framework, private) answers for the calling
//! process, attributed to its responsible process, and never prompts: 0 granted, 1 denied, 2 not
//! decided yet. Anything but 0, a missing framework or symbol, or another OS is "not granted": the
//! folder stays locked, and a phone never raises a prompt on the Mac.
//!
//! `/Volumes` holds removable and network volumes alike (a share mounts at `/Volumes/NAS`), so
//! the `volumes` kind opens only with both grants; its lock names the removable one. iCloud Drive
//! and cloud storage are File Provider domains, granted per provider: a preflight names no domain
//! and proves nothing, so only Full Disk Access opens them.

/// One folder macOS guards, as a phone renders it: the protected-folder list's `kind` and the
/// TCC service whose grant opens it ([`service`]; `None`: only Full Disk Access does).
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
pub struct Lock {
    pub kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub service: Option<&'static str>,
}

impl Lock {
    /// The lock of a protected folder of `kind`.
    pub fn of(kind: &'static str) -> Self {
        Self { kind, service: service(kind) }
    }

    /// What the person reads: what macOS protects and the exact grant that opens it.
    pub fn message(self) -> String {
        let name = folder_name(self.kind);
        let grant = if self.kind == "volumes" { "removable and network volumes" } else { name };
        match self.service {
            Some(_) => format!(
                "macOS protects {name}; allow cmux to access {grant} on this Mac \
                 (System Settings > Privacy & Security > Files & Folders) to see it"
            ),
            None => format!(
                "macOS protects {name}; give cmux Full Disk Access on this Mac \
                 (System Settings > Privacy & Security > Full Disk Access) to see it"
            ),
        }
    }
}

const REMOVABLE_VOLUMES: &str = "kTCCServiceSystemPolicyRemovableVolumes";
const NETWORK_VOLUMES: &str = "kTCCServiceSystemPolicyNetworkVolumes";

/// Every TCC service whose grant a protected folder of `kind` needs to open without a prompt;
/// empty for the kinds only Full Disk Access opens (Pictures, Music, Movies, other apps' data,
/// iCloud Drive and cloud storage, an unknown kind). `/Volumes` (`volumes`) needs removable and
/// network volumes both: a network share mounts there too.
pub fn services(kind: &str) -> &'static [&'static str] {
    match kind {
        "desktop" => &["kTCCServiceSystemPolicyDesktopFolder"],
        "documents" => &["kTCCServiceSystemPolicyDocumentsFolder"],
        "downloads" => &["kTCCServiceSystemPolicyDownloadsFolder"],
        "volumes" => &[REMOVABLE_VOLUMES, NETWORK_VOLUMES],
        "network" => &[NETWORK_VOLUMES],
        _ => &[],
    }
}

/// The TCC service a phone names for a locked folder of `kind` (the first of [`services`]: the
/// removable one for `volumes`); `None` when only Full Disk Access opens it.
pub fn service(kind: &str) -> Option<&'static str> {
    services(kind).first().copied()
}

/// The name people read for a protected folder of `kind`.
pub fn folder_name(kind: &str) -> &'static str {
    match kind {
        "desktop" => "Desktop",
        "documents" => "Documents",
        "downloads" => "Downloads",
        "pictures" => "Pictures",
        "music" => "Music",
        "movies" => "Movies",
        "iCloudDrive" => "iCloud Drive",
        "cloudStorage" => "cloud storage",
        "appData" => "other apps' data",
        "volumes" => "removable volumes",
        "network" => "network volumes",
        _ => "this folder",
    }
}

/// Whether the app holds `service`'s grant now, asked without a prompt. Fails closed.
pub fn granted(service: &str) -> bool {
    #[cfg(target_os = "macos")]
    {
        mac::preflight(service) == Some(0)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = service;
        false
    }
}

#[cfg(target_os = "macos")]
mod mac {
    use std::ffi::{CStr, CString, c_char, c_int, c_void};
    use std::sync::OnceLock;

    type CreateString = unsafe extern "C" fn(*const c_void, *const c_char, u32) -> *const c_void;
    type Release = unsafe extern "C" fn(*const c_void);
    type Preflight = unsafe extern "C" fn(*const c_void, *const c_void) -> c_int;

    /// `kCFStringEncodingUTF8`.
    const UTF8: u32 = 0x0800_0100;

    struct Api {
        create: CreateString,
        release: Release,
        preflight: Preflight,
    }

    fn symbol(handle: *mut c_void, name: &CStr) -> Option<*mut c_void> {
        // SAFETY: `handle` came from dlopen and is never closed; `name` is NUL-terminated.
        let found = unsafe { libc::dlsym(handle, name.as_ptr()) };
        (!found.is_null()).then_some(found)
    }

    fn open(path: &CStr) -> Option<*mut c_void> {
        // SAFETY: a NUL-terminated path; the handle is kept for the process's life.
        let handle = unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) };
        (!handle.is_null()).then_some(handle)
    }

    fn api() -> Option<&'static Api> {
        static API: OnceLock<Option<Api>> = OnceLock::new();
        API.get_or_init(|| {
            let cf = open(c"/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")?;
            let tcc = open(c"/System/Library/PrivateFrameworks/TCC.framework/TCC")?;
            let create = symbol(cf, c"CFStringCreateWithCString")?;
            let release = symbol(cf, c"CFRelease")?;
            let preflight = symbol(tcc, c"TCCAccessPreflight")?;
            // SAFETY: each symbol is the C function of that name, whose signature the type
            // states (CoreFoundation's public headers; TCCAccessPreflight(CFStringRef,
            // CFDictionaryRef) -> int).
            unsafe {
                Some(Api {
                    create: std::mem::transmute::<*mut c_void, CreateString>(create),
                    release: std::mem::transmute::<*mut c_void, Release>(release),
                    preflight: std::mem::transmute::<*mut c_void, Preflight>(preflight),
                })
            }
        })
        .as_ref()
    }

    /// `TCCAccessPreflight(service, NULL)`, or `None` when it cannot be asked.
    pub(super) fn preflight(service: &str) -> Option<c_int> {
        let api = api()?;
        let name = CString::new(service).ok()?;
        // SAFETY: a NUL-terminated UTF-8 string and the default allocator (NULL).
        let string = unsafe { (api.create)(std::ptr::null(), name.as_ptr(), UTF8) };
        if string.is_null() {
            return None;
        }
        // SAFETY: `string` is a live CFString; NULL options is the documented default. The call
        // only reads the database through tccd and never prompts.
        let answer = unsafe { (api.preflight)(string, std::ptr::null()) };
        // SAFETY: `string` was created above (Create rule) and is released once.
        unsafe { (api.release)(string) };
        Some(answer)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_kind_maps_to_the_grant_that_opens_it() {
        assert_eq!(service("desktop"), Some("kTCCServiceSystemPolicyDesktopFolder"));
        assert_eq!(service("documents"), Some("kTCCServiceSystemPolicyDocumentsFolder"));
        assert_eq!(service("downloads"), Some("kTCCServiceSystemPolicyDownloadsFolder"));
        assert_eq!(service("volumes"), Some("kTCCServiceSystemPolicyRemovableVolumes"));
        assert_eq!(services("volumes"), [REMOVABLE_VOLUMES, NETWORK_VOLUMES]);
        assert_eq!(service("network"), Some("kTCCServiceSystemPolicyNetworkVolumes"));
        for full_disk_only in
            ["pictures", "music", "movies", "appData", "iCloudDrive", "cloudStorage", "unknown"]
        {
            assert_eq!(service(full_disk_only), None, "{full_disk_only}");
            assert!(services(full_disk_only).is_empty(), "{full_disk_only}");
        }
    }

    #[test]
    fn the_message_names_the_folder_and_the_exact_grant() {
        let documents = Lock::of("documents").message();
        assert!(
            documents.starts_with("macOS protects Documents; allow cmux to access Documents"),
            "{documents}"
        );
        assert!(documents.contains("Files & Folders"));
        let pictures = Lock::of("pictures").message();
        assert!(pictures.contains("Full Disk Access"), "{pictures}");
        let volumes = Lock::of("volumes").message();
        assert!(volumes.contains("allow cmux to access removable and network volumes"), "{volumes}");
        assert_eq!(
            serde_json::to_value(Lock::of("documents")).unwrap(),
            serde_json::json!({"kind": "documents", "service": "kTCCServiceSystemPolicyDocumentsFolder"})
        );
        assert_eq!(serde_json::to_value(Lock::of("music")).unwrap(), serde_json::json!({"kind": "music"}));
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn off_macos_nothing_is_granted() {
        assert!(!granted("kTCCServiceSystemPolicyDocumentsFolder"));
    }
}
