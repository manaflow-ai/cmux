//! Optional write access to the local GitHub broker's shared cache.

use serde_json::{Value, json};
use std::path::Path;

const SETTING: &str = "agents.sandbox.brokerCache";
const BROKER_CACHE: &str = ".cache/glaeda/gh";
const WRITABLE_ROOTS: &str = "sandbox_workspace_write.writable_roots";

/// Read only the daemon owner's settings. A project or a remote caller cannot grant access.
pub(crate) fn local_root(remote_origin: bool) -> Option<String> {
    if remote_origin || !cfg!(target_os = "macos") {
        return None;
    }
    let crate::user_settings::Settings::Parsed(doc) = crate::user_settings::read() else {
        return None;
    };
    if crate::user_settings::value(&doc, SETTING).and_then(|value| value.as_bool()) != Some(true) {
        return None;
    }
    let home = dirs::home_dir()?;
    cache_root(&home)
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
            if request
                .pointer("/params/sandboxPolicy/type")
                .and_then(Value::as_str)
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
            cache
                .canonicalize()
                .unwrap()
                .into_os_string()
                .into_string()
                .ok()
        );
    }
}
