//! Is a local socket peer the cmux app that contains this binary?
//! (P8 slice 3b-2, prover A of `verified_app`, plans/cmux-next/identity.md.)
//!
//! The peer is named by its AUDIT TOKEN only, read once with
//! `LOCAL_PEERTOKEN` when the connection is accepted. The token carries the
//! pid version, so a process that reuses a dead peer's pid has another
//! token and never passes; nothing here looks a process up by pid.
//!
//! A peer passes only when ALL hold:
//! - its effective uid is this process's effective uid;
//! - this binary is signed with a Team ID (an unsigned or ad-hoc development
//!   build has no prover A; it relies on the install-key proof);
//! - this binary sits inside an app bundle (`<X>.app/Contents/...`); the
//!   bundle's `CFBundleIdentifier` is the identifier the peer must have;
//! - the peer satisfies `anchor apple generic and certificate
//!   leaf[subject.OU] = "<team>" and identifier "<bundle id>"`.
//!
//! The identifier rule keeps out every other program the team signs: the
//! `cmux` CLI agents run, the remote sidecar, helper apps. The expected
//! identifier comes from this binary's own location, never from the peer.

use std::fmt;
use std::io;

/// A Unix socket peer's audit token (macOS `audit_token_t`).
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct PeerToken(pub(crate) [u32; 8]);

impl fmt::Debug for PeerToken {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        // pid and pid version only; the rest names the user's audit session.
        write!(formatter, "PeerToken(pid {}, version {})", self.0[5], self.0[7])
    }
}

impl PeerToken {
    /// The token's effective uid (`audit_token_to_euid`).
    pub fn euid(&self) -> u32 {
        self.0[1]
    }

    /// The same token with another pid version: a stand-in for a process
    /// that reused this pid. Tests only.
    #[doc(hidden)]
    pub fn with_pid_version_for_test(mut self, version: u32) -> Self {
        self.0[7] = version;
        self
    }
}

/// The audit token of the peer of a connected Unix socket. `None` off
/// macOS (no audit tokens) or when the kernel does not report one.
#[cfg(unix)]
pub fn peer_token(fd: std::os::fd::RawFd) -> Option<PeerToken> {
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::peer_audit_token(fd).ok().map(PeerToken)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = fd;
        None
    }
}

/// The file this process runs, symbolic links resolved (the canonical `current_exe`). Read the
/// app bundle a binary belongs to from this, never from `current_exe` alone, which on macOS keeps
/// the link the process was started by: a daemon launchd starts as `~/.local/bin/acpmux`, a link
/// into `cmux NIGHTLY.app/Contents/Resources/bin`, read itself as outside any app and refused
/// every `person_enroll` ("this binary is not inside an app bundle", Leo, 2026-11-12).
pub fn own_executable() -> Result<std::path::PathBuf, String> {
    let exe = std::env::current_exe().map_err(|error| format!("current_exe: {error}"))?;
    std::fs::canonicalize(&exe).map_err(|error| format!("canonicalize {}: {error}", exe.display()))
}

/// The executable of the process `token` names, read by the token itself
/// (`proc_pidpath_audittoken`): the kernel answers only while the pid still
/// has the token's pid version, so a process that reused the pid, or one
/// that exec'd another program since it connected, gets `None`. macOS only.
pub fn executable_path(token: &PeerToken) -> Option<std::path::PathBuf> {
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::executable_path(&token.0)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = token;
        None
    }
}

/// Why a peer is not the containing app.
#[derive(Debug)]
pub enum NotTheApp {
    /// No code signature prover on this platform or in this build.
    Unavailable(String),
    /// The peer runs as another user.
    OtherUser { uid: u32 },
    /// The peer's code does not satisfy the app requirement.
    Signature(String),
}

impl fmt::Display for NotTheApp {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unavailable(why) => write!(formatter, "no code signature prover: {why}"),
            Self::OtherUser { uid } => write!(formatter, "peer runs as another user (uid {uid})"),
            Self::Signature(why) => write!(formatter, "peer is not the cmux app: {why}"),
        }
    }
}

impl std::error::Error for NotTheApp {}

impl From<NotTheApp> for io::Error {
    fn from(refused: NotTheApp) -> Self {
        io::Error::new(io::ErrorKind::PermissionDenied, refused.to_string())
    }
}

/// Accept `token` only when it names the signed cmux app that contains this
/// binary (module docs). Costs a few Security framework calls; callers
/// cache the answer per connection.
pub fn verify_containing_app(token: &PeerToken) -> Result<(), NotTheApp> {
    #[cfg(unix)]
    // SAFETY: geteuid has no preconditions.
    let own = unsafe { libc::geteuid() };
    #[cfg(not(unix))]
    let own = u32::MAX;
    if token.euid() != own {
        return Err(NotTheApp::OtherUser { uid: token.euid() });
    }
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::verify_app_token(&token.0)
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err(NotTheApp::Unavailable("audit tokens exist only on macOS".to_string()))
    }
}

/// Whether this process is a Team-signed build (Release and signed
/// builds). Such a daemon accepts only prover A; one that is not inside a
/// verifiable app bundle then verifies no connection at all. Checked once;
/// unreadable signing information counts as signed (fail closed).
pub fn signed_app_build() -> bool {
    static SIGNED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *SIGNED.get_or_init(|| {
        #[cfg(target_os = "macos")]
        {
            crate::caller::macos::team_signed()
        }
        #[cfg(not(target_os = "macos"))]
        {
            false
        }
    })
}

/// How the executable at a path relates to this build's code signature.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TeamMatch {
    /// Signed by this build's Team ID.
    SameTeam,
    /// This build has no Team ID (unsigned, ad hoc, or not macOS): there is
    /// no team to compare.
    UnsignedBuild,
}

/// Checks that the executable at `path` carries this build's Team ID
/// signature (version-skew re-exec, plans/cmux-next/version-skew.md). A
/// different team, or a signature that does not validate, is an error.
pub fn same_team_as_this_build(path: &std::path::Path) -> Result<TeamMatch, String> {
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::path_has_own_team(path)
            .map(|signed| if signed { TeamMatch::SameTeam } else { TeamMatch::UnsignedBuild })
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        Ok(TeamMatch::UnsignedBuild)
    }
}

/// This process's own Apple Team ID when Team-signed, `Ok(None)` when unsigned,
/// ad hoc, or off macOS.
pub fn own_team_id() -> Result<Option<String>, String> {
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::own_team_id()
    }
    #[cfg(not(target_os = "macos"))]
    {
        Ok(None)
    }
}

/// The Apple Team ID signing the executable or app bundle at `path`, `Ok(None)`
/// when unsigned, ad hoc, or off macOS.
pub fn path_team_id(path: &std::path::Path) -> Result<Option<String>, String> {
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::path_team_id(path)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        Ok(None)
    }
}

/// Checks that the executable at `path` has a valid Apple code signature from `team`.
/// Ad-hoc binaries, unsigned binaries, other teams, and invalid signatures all return `Err`.
pub fn path_signed_by_team(path: &std::path::Path, team: &str) -> Result<(), String> {
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::path_has_team(path, team)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        Err(format!("cannot verify Apple Team ID {team} signature on this platform"))
    }
}

/// Resolve a signed macOS update clone to its matching installed executable.
/// Both bundles and executable signatures must validate; a path alone grants
/// no trust. Unsigned builds and other platforms return `None`.
pub fn verified_clone_executable(path: &std::path::Path) -> Option<std::path::PathBuf> {
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::verified_clone_executable(path)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        None
    }
}

/// As [`verified_clone_executable`], also checking the running socket peer by
/// audit token against the installed executable's designated requirement.
pub fn verified_clone_peer(token: &PeerToken) -> Option<std::path::PathBuf> {
    #[cfg(target_os = "macos")]
    {
        crate::caller::macos::verified_clone_peer(&token.0)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = token;
        None
    }
}

/// `CFBundleIdentifier` characters allowed into the requirement text.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) fn plain_bundle_identifier(identifier: &str) -> bool {
    !identifier.is_empty()
        && identifier.len() <= 255
        && identifier
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'.' || byte == b'-')
}

/// The app bundle that contains `executable`: the nearest ancestor named
/// `*.app` whose `Contents` directory holds the executable.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) fn containing_bundle(executable: &std::path::Path) -> Option<std::path::PathBuf> {
    executable
        .ancestors()
        .skip(1)
        .find(|candidate| {
            candidate.extension().is_some_and(|extension| extension == "app")
                && executable.starts_with(candidate.join("Contents"))
        })
        .map(std::path::Path::to_path_buf)
        .or_else(|| {
            verified_clone_executable(executable)
                .and_then(|installed| containing_bundle(&installed))
        })
}

#[cfg(test)]
#[path = "app_caller_tests.rs"]
mod tests;
