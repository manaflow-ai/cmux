//! The harness lifecycle journey, one agent at a time and end to end: absent, install, detect,
//! sign in, switch account, a damaged token, upgrade, sign out, uninstall. Each agent CLI is a
//! stub under a temp home, so nothing here starts the host's own CLI or touches its sign-in.
//!
//! Leo, 2026-11-30 02:12Z: "there's prob a lot more lifecycle flows we need to audit and just
//! have down pat for everybody". The flow page is docs/lifecycle/harness-lifecycle.md.
//!
//! A gap the audit found is pinned as it is today (`NO_SIGN_OUT`, `PRESENCE_ONLY`), so the
//! fix that closes it has to update this test, and the page, in the same PR.

use crate::agent_login::*;
use std::path::{Path, PathBuf};

/// Agents whose sign-out cmux cannot run (no `logout_args`, no Google OAuth logout): the
/// person has to find the CLI's own command or delete its files by hand. Grok and Cursor sign
/// out with their own `logout` since Settings > Models disconnects their native sign-ins.
const NO_SIGN_OUT: &[Agent] = &[Agent::OpenCode];

/// Agents whose sign-in reads as present whenever the token file exists, so a damaged or
/// unreadable token still reads as signed in until a turn fails on it.
const PRESENCE_ONLY: &[Agent] = &[Agent::Gemini, Agent::Antigravity];

struct Home {
    root: PathBuf,
    home: PathBuf,
}

impl Home {
    fn new(name: &str) -> Home {
        let root = std::env::temp_dir().join(format!(
            "acpmux-lifecycle-{name}-{}-{}",
            std::process::id(),
            rand_tag()
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join("bin")).unwrap();
        Home { root, home }
    }

    /// A CLI for `agent` with the home variables pinned to this home, so the process's own
    /// environment (a developer's `CODEX_HOME`, a runner's `XDG_CONFIG_HOME`) never leaks in.
    fn cli(&self, agent: Agent) -> Cli {
        let mut cli = Cli { program: self.program(agent).display().to_string(), ..Cli::default() };
        let h = |rel: &str| self.home.join(rel).display().to_string();
        for (key, value) in [
            ("HOME", h("")),
            ("CLAUDE_CONFIG_DIR", h(".claude")),
            ("CODEX_HOME", h(".codex")),
            ("GROK_HOME", h(".grok")),
            ("XDG_CONFIG_HOME", h(".config")),
            ("XDG_DATA_HOME", h(".local/share")),
            // Empty masks the process's own value: store() then falls back to the home.
            ("GEMINI_CLI_HOME", String::new()),
            ("GEMINI_HOME", String::new()),
        ] {
            cli.env.insert(key.into(), value);
        }
        cli
    }

    fn program(&self, agent: Agent) -> PathBuf {
        self.home.join("bin").join(agent.program())
    }

    /// Installs (or upgrades to) `version` of `agent`'s CLI: `--version` prints it, and the
    /// CLI's own logout removes the sign-in as the real one does.
    #[cfg(unix)]
    fn install(&self, agent: Agent, version: &str) {
        use std::os::unix::fs::PermissionsExt as _;
        let path = self.program(agent);
        let logout = match agent {
            Agent::Grok => "rm -f \"$GROK_HOME/auth.json\"",
            Agent::Cursor => "rm -f \"$XDG_CONFIG_HOME/cursor/auth.json\"",
            _ => "rm -f \"$CODEX_HOME/auth.json\"",
        };
        let script = format!(
            "#!/bin/sh\n\
             case \"$1 $2\" in\n\
             '--version '*) echo '{name} {version}' ;;\n\
             'logout '*) {logout} ;;\n\
             'auth logout') rm -f \"$CLAUDE_CONFIG_DIR/.credentials.json\" ;;\n\
             *) exit 9 ;;\n\
             esac\n",
            name = agent.program(),
        );
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    fn uninstall(&self, agent: Agent) {
        std::fs::remove_file(self.program(agent)).unwrap();
    }

    fn version(&self, agent: Agent) -> Result<String, String> {
        crate::harness_health::probe::installed_version(&self.program(agent).display().to_string())
    }

    /// Writes `account`'s sign-in where `agent`'s CLI keeps it, in the shape it writes.
    fn sign_in(&self, agent: Agent, account: &str) {
        for (path, body) in credential_files(agent, &self.cli(agent).store(agent), account) {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, body).unwrap();
        }
    }

    /// Truncates every sign-in file: a token cut off mid-write, or one the CLI rotated into
    /// a shape cmux cannot read.
    fn damage(&self, agent: Agent) {
        for (path, _) in credential_files(agent, &self.cli(agent).store(agent), "x") {
            std::fs::write(path, "{").unwrap();
        }
    }

    fn signed_in(&self, agent: Agent) -> bool {
        signed_in_at(agent, &self.cli(agent).store(agent))
    }

    /// cmux's sign-out for `agent`, as Settings runs it: the CLI's own logout, or for the
    /// Google agents the machine sign-out (`machine_sign_out`).
    async fn sign_out(&self, agent: Agent) -> Result<(), LoginError> {
        match agent {
            Agent::Gemini | Agent::Antigravity => {
                crate::agent_login::machine_sign_out::sign_out(&self.cli(agent), agent)
                    .await
                    .map(|_| ())
            }
            _ => sign_out_in(&self.cli(agent), agent, None).await,
        }
    }
}

impl Drop for Home {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn rand_tag() -> u64 {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

/// Each file `agent`'s CLI writes when `account` signs in, relative to its store.
fn credential_files(agent: Agent, store: &Path, account: &str) -> Vec<(PathBuf, String)> {
    let one = |rel: &str, body: String| vec![(store.join(rel), body)];
    match agent {
        Agent::Claude => one(
            ".credentials.json",
            format!(r#"{{"claudeAiOauth":{{"accessToken":"at-{account}","expiresAt":1}}}}"#),
        ),
        Agent::Codex => one("auth.json", format!(r#"{{"tokens":{{"id_token":"id-{account}"}}}}"#)),
        Agent::Gemini => one("oauth_creds.json", format!(r#"{{"access_token":"at-{account}"}}"#)),
        Agent::Antigravity => {
            one("antigravity-cli/antigravity-oauth-token", format!(r#"{{"token":"{account}"}}"#))
        }
        Agent::Grok => one(
            "auth.json",
            format!(r#"{{"https://auth.x.ai::{account}":{{"refresh_token":"rt-{account}"}}}}"#),
        ),
        Agent::Cursor => one("auth.json", format!(r#"{{"accessToken":"at-{account}"}}"#)),
        Agent::OpenCode => {
            one("auth.json", format!(r#"{{"opencode":{{"type":"api","key":"k-{account}"}}}}"#))
        }
        Agent::Github => vec![],
    }
}

/// The whole lifecycle for every agent cmux signs in. A step that fails names the agent and
/// the step, so the flow page's table can point at it.
#[cfg(unix)]
#[tokio::test]
async fn every_agent_walks_the_whole_lifecycle() {
    for agent in Agent::ALL {
        let name = agent.name();
        let home = Home::new(name);

        // 1. Absent: a new Mac.
        assert!(home.version(agent).is_err(), "{name}: absent CLI answered a version");
        assert!(!home.signed_in(agent), "{name}: absent CLI read as signed in");

        // 2-3. Install, then detect its version.
        home.install(agent, "1.0.0");
        assert_eq!(home.version(agent).as_deref(), Ok("1.0.0"), "{name}: detect after install");
        assert!(!home.signed_in(agent), "{name}: a fresh install read as signed in");

        // 4. Sign in.
        home.sign_in(agent, "alice");
        assert!(home.signed_in(agent), "{name}: sign-in not seen");

        // 5. Switch account: the second account's sign-in replaces the first.
        home.sign_in(agent, "bob");
        assert!(home.signed_in(agent), "{name}: switched account not seen");

        // 6. A damaged token (cut off mid-write, or rotated to a shape cmux cannot read).
        home.damage(agent);
        assert_eq!(
            home.signed_in(agent),
            PRESENCE_ONLY.contains(&agent),
            "{name}: a damaged token's sign-in state (PRESENCE_ONLY pins the gap)"
        );
        home.sign_in(agent, "bob");

        // 7. Upgrade: the new version is detected and reads as newer.
        home.install(agent, "1.1.0");
        assert_eq!(home.version(agent).as_deref(), Ok("1.1.0"), "{name}: detect after upgrade");
        assert!(crate::harness_health::probe::is_newer("1.1.0", "1.0.0"));
        assert!(home.signed_in(agent), "{name}: an upgrade lost the sign-in");

        // 8. Sign out.
        match home.sign_out(agent).await {
            Ok(()) => {
                assert!(!NO_SIGN_OUT.contains(&agent), "{name}: signs out now: update NO_SIGN_OUT");
                assert!(!home.signed_in(agent), "{name}: still signed in after sign-out");
            }
            Err(e) => {
                assert!(NO_SIGN_OUT.contains(&agent), "{name}: sign-out failed: {e:?}");
                assert_eq!(e.reason, reason::UNSUPPORTED, "{name}");
                assert!(home.signed_in(agent), "{name}: a refused sign-out removed the sign-in");
            }
        }

        // 9. Uninstall: no version, and the CLI's logout says the CLI is missing.
        home.uninstall(agent);
        assert!(home.version(agent).is_err(), "{name}: uninstalled CLI answered a version");
        if logout_args(agent).is_some() {
            let e = sign_out_in(&home.cli(agent), agent, None).await.unwrap_err();
            assert_eq!(e.reason, reason::CLI_MISSING, "{name}: sign-out with no CLI");
        }
    }
}

/// Antigravity with its store moved (`GEMINI_HOME`): the sign-out removes the token the
/// sign-in state reads, so the account reads as signed out afterwards.
#[cfg(unix)]
#[tokio::test]
async fn antigravity_signs_out_of_a_moved_store() {
    let home = Home::new("agy-moved");
    let moved = home.home.join("gemini-elsewhere");
    let mut cli = home.cli(Agent::Antigravity);
    cli.env.insert("GEMINI_HOME".into(), moved.display().to_string());
    let store = cli.store(Agent::Antigravity);
    assert_eq!(store, moved);
    for (path, body) in credential_files(Agent::Antigravity, &store, "alice") {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, body).unwrap();
    }
    assert!(signed_in_at(Agent::Antigravity, &store));
    crate::agent_login::machine_sign_out::sign_out(&cli, Agent::Antigravity)
        .await
        .expect("signed out");
    assert!(
        !signed_in_at(Agent::Antigravity, &store),
        "the sign-out removed ~/.gemini's token, not the moved store's"
    );
}
