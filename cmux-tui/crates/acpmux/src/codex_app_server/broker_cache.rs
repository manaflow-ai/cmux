//! Optional write access to a GitHub broker cache selected by the host owner.

use serde_json::{Value, json};
use std::path::Path;

const SETTING: &str = "agents.sandbox.brokerCache";
const BROKER_CACHE: &str = ".cache/glaeda/gh";
pub(crate) const SESSION_RELAY_ENV: &str = "CMUX_GH_SESSION_RELAY";
const WRITABLE_ROOTS: &str = "sandbox_workspace_write.writable_roots";

/// Read only the daemon owner's settings. A project or a remote caller cannot grant access.
pub(crate) fn local_root(remote_origin: bool) -> Option<String> {
    if remote_origin || !broker_cache_enabled() {
        return None;
    }
    cache_root(&dirs::home_dir()?)
}

fn broker_cache_enabled() -> bool {
    if !cfg!(target_os = "macos") {
        return false;
    }
    let crate::user_settings::Settings::Parsed(doc) = crate::user_settings::read() else {
        return false;
    };
    crate::user_settings::value(&doc, SETTING).and_then(|value| value.as_bool()) == Some(true)
}

/// The relay operator provisions a cache for one authenticated VM-bound session.
/// Its protected parent holds the session's metadata and is outside the grant.
#[cfg(unix)]
pub(crate) fn session_relay(
    remote_origin: bool,
    vm_boundary: bool,
    session_id: &str,
    cwd: &Path,
) -> Option<String> {
    if !remote_origin || !vm_boundary || !cfg!(target_os = "macos") {
        return None;
    }
    let home = dirs::home_dir()?.canonicalize().ok()?;
    let workspace = cwd.canonicalize().ok()?;
    // This process uses host-side broker state and binaries. A workspace
    // covering any of those paths would make them writable in the chat.
    let protected_paths = [
        crate::config::default_home_in(&home),
        home.join(".cache"),
        home.join(".config"),
        home.join(".local"),
    ];
    for path in protected_paths {
        let protected = path.canonicalize().unwrap_or(path);
        if protected.starts_with(&workspace) || workspace.starts_with(protected) {
            return None;
        }
    }
    session_relay_root(&home, session_id)
}

#[cfg(not(unix))]
pub(crate) fn session_relay(_: bool, _: bool, _: &str, _: &Path) -> Option<String> {
    None
}

#[cfg(unix)]
fn session_relay_root(home: &Path, session_id: &str) -> Option<String> {
    use std::os::unix::fs::MetadataExt;

    let id = uuid::Uuid::parse_str(session_id).ok()?;
    if id.hyphenated().to_string() != session_id {
        return None;
    }
    let home = home.canonicalize().ok()?;
    let owner = home.metadata().ok()?.uid();
    let acpmux = crate::config::default_home_in(&home);
    let sessions = acpmux.join("sessions");
    let session = sessions.join(session_id);
    let cache = session.join("gh-broker-cache");
    for path in [&acpmux, &sessions, &session, &cache] {
        let metadata = path.symlink_metadata().ok()?;
        if !metadata.is_dir() || metadata.uid() != owner || metadata.mode() & 0o022 != 0 {
            return None;
        }
    }
    let grant = session.join("gh-broker-relay.json").symlink_metadata().ok()?;
    if !grant.is_file() || grant.uid() != owner || grant.mode() & 0o022 != 0 || grant.nlink() != 1 {
        return None;
    }
    if cache.canonicalize().ok()? != cache {
        return None;
    }
    cache.into_os_string().into_string().ok()
}

#[cfg(unix)]
pub(crate) fn start_session_relay(
    spec: &crate::agent_host::SpawnSpec,
) -> Option<cmux_process::Child> {
    let root = spec.codex_broker_cache.as_deref()?;
    if !spec.codex_bridge
        || !spec.env.iter().any(|(key, value)| key == SESSION_RELAY_ENV && value == root)
        || session_relay(true, true, &spec.session_id, Path::new(&spec.cwd)).as_deref()
            != Some(root)
    {
        return None;
    }
    let home = dirs::home_dir()?;
    let mut command = cmux_process::Command::new(home.join(".local/bin/cmux-gh"));
    command
        .args(["session-relay", root])
        .current_dir(&home)
        .env("HOME", &home)
        .env_remove(SESSION_RELAY_ENV)
        .env_remove("GLAEDA_GH_DIR")
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::null())
        .process_group(0);
    match command.spawn() {
        Ok(child) => Some(child),
        Err(error) => {
            tracing::warn!(%error, "unable to start the session GitHub broker relay");
            None
        }
    }
}

fn cache_root(home: &Path) -> Option<String> {
    let expected = home.canonicalize().ok()?.join(BROKER_CACHE);
    let cache = expected.canonicalize().ok()?;
    // The lane's HOME can link to this cache. Grant the host path, and refuse a host cache
    // redirected to a different location.
    if cache != expected || !cache.is_dir() {
        return None;
    }
    cache.into_os_string().into_string().ok()
}

pub(super) fn add_to_request(request: &mut Value, root: &str) {
    match request.get("method").and_then(Value::as_str) {
        Some("thread/start" | "thread/resume" | "thread/fork")
            if request.pointer("/params/sandbox").and_then(Value::as_str)
                == Some("workspace-write") =>
        {
            let Some(params) = request.get_mut("params").and_then(Value::as_object_mut) else {
                return;
            };
            let config = params.entry("config").or_insert(Value::Null);
            if config.is_null() {
                *config = json!({});
            }
            if let Some(config) = config.as_object_mut() {
                let roots = config.entry(WRITABLE_ROOTS).or_insert_with(|| json!([]));
                add_root(roots, root);
            }
        }
        Some("turn/start" | "thread/settings/update")
            if request.pointer("/params/sandboxPolicy/type").and_then(Value::as_str)
                == Some("workspaceWrite") =>
        {
            if let Some(roots) = request.pointer_mut("/params/sandboxPolicy/writableRoots") {
                add_root(roots, root);
            }
        }
        _ => {}
    }
}

fn add_root(roots: &mut Value, root: &str) {
    if let Some(roots) = roots.as_array_mut()
        && !roots.iter().any(|path| path.as_str() == Some(root))
    {
        roots.push(json!(root));
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    const ROOT: &str = "/test-home/.cache/glaeda/gh";

    #[test]
    fn adds_only_the_broker_root_to_workspace_write_on_start_resume_and_fork() {
        for method in ["thread/start", "thread/resume", "thread/fork"] {
            let mut request = json!({
                "method": method, "params": {
                    "sandbox": "workspace-write",
                    "approvalPolicy": "on-request",
                    "config": {
                        "default_permissions": "read-only",
                        WRITABLE_ROOTS: ["/other-approved-root"],
                    }
                }
            });
            let mut expected = request.clone();
            expected["params"]["config"][WRITABLE_ROOTS] = json!(["/other-approved-root", ROOT]);
            add_to_request(&mut request, ROOT);
            add_to_request(&mut request, ROOT);
            assert_eq!(request, expected);
        }
    }

    #[test]
    fn adds_the_same_root_when_workspace_write_mode_is_reapplied() {
        for method in ["thread/settings/update", "turn/start"] {
            let mut request = json!({
                "method": method, "params": {
                    "sandboxPolicy": {
                        "type": "workspaceWrite", "writableRoots": [],
                        "networkAccess": false, "excludeSlashTmp": true,
                    },
                    "approvalPolicy": "on-request",
                }
            });
            let mut expected = request.clone();
            expected["params"]["sandboxPolicy"]["writableRoots"] = json!([ROOT]);
            add_to_request(&mut request, ROOT);
            assert_eq!(request, expected);
        }
    }

    #[test]
    fn leaves_other_sandboxes_and_implicit_turn_settings_alone() {
        for mut request in [
            json!({"method": "thread/start", "params": {"permissions": "read-only"}}),
            json!({"method": "thread/resume", "params": {"sandbox": "danger-full-access"}}),
            json!({"method": "thread/settings/update", "params": {"sandboxPolicy": {"type": "readOnly"}}}),
            json!({"method": "turn/start", "params": {"threadId": "already-configured"}}),
        ] {
            let original = request.clone();
            add_to_request(&mut request, ROOT);
            assert_eq!(request, original);
        }
    }

    #[cfg(unix)]
    #[test]
    fn refuses_a_symlinked_broker_cache() {
        let home = tempfile::tempdir().unwrap();
        let cache = home.path().join(BROKER_CACHE);
        std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
        let sibling = cache.with_file_name("sibling");
        std::fs::create_dir(&sibling).unwrap();
        std::os::unix::fs::symlink(&sibling, &cache).unwrap();
        assert_eq!(cache_root(home.path()), None);
        std::fs::remove_file(&cache).unwrap();
        std::fs::create_dir(&cache).unwrap();
        assert_eq!(
            cache_root(home.path()),
            cache.canonicalize().unwrap().into_os_string().into_string().ok()
        );
    }

    #[cfg(unix)]
    #[test]
    fn provisioned_relay_root_belongs_to_one_session_and_cannot_redirect() {
        let home = tempfile::tempdir().unwrap();
        let id = "00000000-0000-4000-8000-000000000001";
        let sibling = "00000000-0000-4000-8000-000000000002";
        let cache = crate::config::default_home_in(home.path())
            .join("sessions")
            .join(id)
            .join("gh-broker-cache");
        assert_eq!(session_relay_root(home.path(), id), None);
        std::fs::create_dir_all(&cache).unwrap();
        assert_eq!(session_relay_root(home.path(), id), None);
        let grant = cache.with_file_name("gh-broker-relay.json");
        std::fs::write(&grant, r#"{"repos":["owner/repo"]}"#).unwrap();
        assert_eq!(
            session_relay_root(home.path(), id).as_deref(),
            cache.canonicalize().unwrap().to_str()
        );
        assert_eq!(session_relay_root(home.path(), sibling), None);
        assert_eq!(session_relay_root(home.path(), "../other"), None);
        std::fs::remove_file(&grant).unwrap();
        std::os::unix::fs::symlink(cache.join("untrusted-grant"), &grant).unwrap();
        assert_eq!(session_relay_root(home.path(), id), None);
        std::fs::remove_file(&grant).unwrap();
        std::fs::write(&grant, r#"{"repos":["owner/repo"]}"#).unwrap();
        std::fs::remove_dir(&cache).unwrap();
        std::os::unix::fs::symlink(home.path(), &cache).unwrap();
        assert_eq!(session_relay_root(home.path(), id), None);
    }
}
