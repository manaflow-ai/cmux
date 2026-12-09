//! Explicit per-SSH-destination daemon selection for session moves.
use anyhow::{Context as _, Result, bail};
use serde::Deserialize;
use std::collections::BTreeMap;

const ENV: &str = "ACPMUX_MOVE_PEERS";

#[derive(Debug, Deserialize)]
// skew: strict local configuration: an ignored peer selector could run a move with the wrong binary or state
#[serde(deny_unknown_fields)]
struct Selector {
    binary: Option<String>,
    acpmux_home: Option<String>,
}

fn selectors(raw: &str) -> Result<BTreeMap<String, Selector>> {
    let peers: BTreeMap<String, Selector> = serde_json::from_str(raw)
        .context("ACPMUX_MOVE_PEERS must be a JSON object keyed by exact SSH destination")?;
    for (host, selector) in &peers {
        crate::cli::hosts::checked_host(host)
            .with_context(|| format!("invalid ACPMUX_MOVE_PEERS SSH destination {host:?}"))?;
        if selector.binary.is_none() && selector.acpmux_home.is_none() {
            bail!("ACPMUX_MOVE_PEERS selector for {host:?} needs binary or acpmux_home");
        }
        for (field, path) in [
            ("binary", selector.binary.as_deref()),
            ("acpmux_home", selector.acpmux_home.as_deref()),
        ] {
            if let Some(path) = path
                && (!path.starts_with('/')
                    || path == "/"
                    || !crate::cli::hosts::plain_path(path)
                    || path.split('/').any(|part| matches!(part, "." | "..")))
            {
                bail!(
                    "ACPMUX_MOVE_PEERS {field} for {host:?} must be a plain absolute path without . or .. components"
                );
            }
        }
    }
    Ok(peers)
}

fn environment() -> Result<Option<String>> {
    std::env::var(ENV).map(Some).or_else(|error| match error {
        std::env::VarError::NotPresent => Ok(None),
        std::env::VarError::NotUnicode(_) => bail!("ACPMUX_MOVE_PEERS is not UTF-8 JSON"),
    })
}

pub(super) fn validate_env() -> Result<()> {
    if let Some(raw) = environment()? {
        selectors(&raw)?;
    }
    Ok(())
}

pub(super) fn about_script(ssh: &str) -> Result<String> {
    script_for(ssh, environment()?.as_deref())
}

fn script_for(ssh: &str, raw: Option<&str>) -> Result<String> {
    let peers = raw.map(selectors).transpose()?.unwrap_or_default();
    let selected = peers.get(ssh);
    let binary = selected
        .and_then(|peer| peer.binary.as_deref())
        .map(super::data::quote)
        .unwrap_or_else(|| "acpmux".to_owned());
    let state = selected
        .and_then(|peer| peer.acpmux_home.as_deref())
        .map(|home| {
            // ACPMUX_SOCKET takes precedence over HOME: a login shell's stale socket must
            // never redirect an explicitly selected isolated state directory.
            format!(
                "unset ACPMUX_SOCKET; ACPMUX_HOME={}; export ACPMUX_HOME; ",
                super::data::quote(home)
            )
        })
        .unwrap_or_default();
    Ok(format!(
        r#"PATH="$HOME/.local/bin:$PATH"; {state}printf '%s\n' "$HOME"; {binary} daemon status --json 2>/dev/null | tr -d '\n'; printf '\n'; df -Pk "$HOME" 2>/dev/null | awk 'NR==2{{print $4}}'; printf '\n'; {binary} harness list --json 2>/dev/null | tr -d '\n'; printf '\n'"#
    ))
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;

    #[test]
    fn exact_peer_binary_and_state_select_both_discovery_commands() {
        let raw = r#"{"user@source":{"binary":"/tmp/source-acpmux","acpmux_home":"/tmp/source-state"},"user@target":{"binary":"/tmp/target-acpmux","acpmux_home":"/tmp/target-state"}}"#;
        for host in ["source", "target"] {
            let script = script_for(&format!("user@{host}"), Some(raw)).unwrap();
            assert!(script.contains(&format!("'/tmp/{host}-acpmux' daemon status --json")));
            assert!(script.contains(&format!("'/tmp/{host}-acpmux' harness list --json")));
            assert!(script.contains(&format!(
                "unset ACPMUX_SOCKET; ACPMUX_HOME='/tmp/{host}-state'; export ACPMUX_HOME;"
            )));
            assert!(
                script.contains("printf '%s\\n' \"$HOME\""),
                "checkout home stays the login home"
            );
        }
        assert_eq!(
            script_for("source", Some(raw)).unwrap(),
            script_for("source", None).unwrap(),
            "keys match the complete SSH destination, not peer display names"
        );
    }

    #[test]
    fn unmapped_peer_preserves_the_default_discovery_script() {
        let original = r#"PATH="$HOME/.local/bin:$PATH"; printf '%s\n' "$HOME"; acpmux daemon status --json 2>/dev/null | tr -d '\n'; printf '\n'; df -Pk "$HOME" 2>/dev/null | awk 'NR==2{print $4}'; printf '\n'; acpmux harness list --json 2>/dev/null | tr -d '\n'; printf '\n'"#;
        assert_eq!(script_for("target", None).unwrap(), original);
        assert_eq!(script_for("target", Some("{}")).unwrap(), original);
        let state =
            script_for("target", Some(r#"{"target":{"acpmux_home":"/tmp/state"}}"#)).unwrap();
        assert!(state.contains("acpmux daemon status --json"));
        let binary = script_for("target", Some(r#"{"target":{"binary":"/tmp/acpmux"}}"#)).unwrap();
        assert!(!binary.contains("unset ACPMUX_SOCKET"));
        assert!(!binary.contains("ACPMUX_HOME="));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn selected_binary_executes_both_commands_in_the_isolated_state() {
        use std::os::unix::fs::PermissionsExt as _;
        let fixture = tempfile::tempdir().unwrap();
        let home = fixture.path().join("login-home");
        let state = fixture.path().join("selected-state");
        std::fs::create_dir(&home).unwrap();
        std::fs::create_dir(&state).unwrap();
        let binary = fixture.path().join("selected-acpmux");
        std::fs::write(
            &binary,
            r#"#!/bin/sh
[ "${ACPMUX_SOCKET+x}" != x ] || exit 42
printf '%s %s\n' "$1" "$2" >> "$ACPMUX_HOME/discovery-calls"
case "$1 $2" in
  'daemon status') printf '{"socket":"%s/acpmux.sock"}\n' "$ACPMUX_HOME" ;;
  'harness list') printf '{"harnesses":[{"id":"isolated-agent"}]}\n' ;;
  *) exit 43 ;;
esac
"#,
        )
        .unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
        let raw = serde_json::json!({"user@target": {
            "binary": binary, "acpmux_home": state,
        }})
        .to_string();
        let script = script_for("user@target", Some(&raw)).unwrap();
        let output = tokio::time::timeout(
            std::time::Duration::from_secs(30),
            tokio::process::Command::new("sh")
                .args(["-c", &script])
                .env("HOME", &home)
                .env("ACPMUX_HOME", "/incorrect-driver-state")
                .env("ACPMUX_SOCKET", "/incorrect-login-socket")
                .kill_on_drop(true)
                // bounded: the enclosing 30s Tokio deadline drops and kills this child.
                .output(),
        )
        .await
        .expect("fixture peer discovery timed out")
        .unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        let about =
            super::super::parse_about(std::str::from_utf8(&output.stdout).unwrap()).unwrap();
        assert_eq!(about.home, home.to_str().unwrap());
        assert_eq!(about.socket, state.join("acpmux.sock").to_str().unwrap());
        assert_eq!(about.harnesses.unwrap(), ["isolated-agent"]);
        assert_eq!(
            std::fs::read_to_string(state.join("discovery-calls")).unwrap(),
            "daemon status\nharness list\n"
        );
    }

    #[test]
    fn invalid_selectors_refuse_before_any_remote_command() {
        for raw in [
            "[]",
            "null",
            "not JSON",
            r#"{"target":{}}"#,
            r#"{"target":{"binary":3}}"#,
            r#"{"target":{"bin":"/tmp/acpmux"}}"#,
            r#"{"-oProxyCommand=x":{"binary":"/tmp/acpmux"}}"#,
            r#"{"target":{"binary":"acpmux"}}"#,
            r#"{"target":{"binary":"~/acpmux"}}"#,
            r#"{"target":{"binary":"/tmp/../acpmux"}}"#,
            r#"{"target":{"acpmux_home":"/tmp/./state"}}"#,
            r#"{"target":{"binary":"/tmp/a;touch-pwned"}}"#,
            r#"{"target":{"binary":"/tmp/a'quoted"}}"#,
            r#"{"target":{"acpmux_home":"/tmp/$(touch-pwned)"}}"#,
            r#"{"target":{"acpmux_home":"/"}}"#,
            r#"{"target":{"acpmux_home":"/tmp/a\nstate"}}"#,
        ] {
            assert!(script_for("unrelated", Some(raw)).is_err(), "accepted {raw}");
        }
    }
}
