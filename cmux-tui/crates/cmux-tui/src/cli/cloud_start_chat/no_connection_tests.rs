//! no_connection.rs: a start no Cloud connection serves answers `cloud.no_connection` at once, names the harness and why,
//! and carries the command that opens the connect-a-login setup.

use std::time::Duration;

use serde_json::json;

use super::*;

/// Leo, 2026-11-29: "a user with no model login should get a clear error and a sign-in path, not a 1 s silent
/// failure." a fleet host, signed in to an account whose team gateway serves nothing: `cmux chat --on vm:new --harness
/// claude|codex --wait --json` was refused at once with the app's generic `unavailable`. The answer is now the stable
/// `cloud.no_connection`, names the harness and why, and carries the command that opens the connect-a-login setup.
#[test]
fn a_start_no_connection_serves_names_the_harness_and_the_sign_in_path() {
    for (agent, harness, login, local) in [
        ("claude", "Claude Code", "a Claude setup token or an API key", false),
        ("codex", "Codex", "a ChatGPT login or an API key", true),
    ] {
        let lead = if local {
            "Your Codex login on this Mac works only on this Mac; Cloud needs a ChatGPT connection (or an API key). "
        } else {
            ""
        };
        let setup = format!(
            "{lead}No Cloud connection serves {agent} yet. Add one in Settings > Cloud (ChatGPT, Claude or an API key), \
             then run `cmux cloud start-session --name dev --agent {agent}` again. \
             `cmux link open --url cmux-nightly://settings/cloud/{agent}` opens it there. \
             Inference gateway of team team_760c83ddd31c6360c927: not_serving."
        );
        let refused = Ran {
            code: 1,
            stderr: json!({"code": "unavailable", "message": setup}).to_string(),
            ..Ran::default()
        };
        let mut fake = Fake::new(vec![signed_in(), refused]);
        let asked = request(&["--prompt", "x", "--name", "dev", "--agent", agent]);
        let Outcome::Failed { error, exit } = run(&mut fake, &asked) else {
            panic!("{:?}", fake.ran)
        };
        assert_eq!((error["code"].as_str(), exit), (Some("cloud.no_connection"), 1), "{error}");
        let details = &error["details"];
        let connect = format!("cmux link open --url cmux-nightly://settings/cloud/{agent}");
        assert_eq!(details["harness"], harness, "{error}");
        assert_eq!(details["agent"], agent, "{error}");
        assert_eq!(details["connect"], connect, "{error}");
        assert_eq!(
            details["connect_url"],
            format!("cmux-nightly://settings/cloud/{agent}"),
            "{error}"
        );
        assert_eq!(
            details["gateway"],
            json!({"team": "team_760c83ddd31c6360c927", "code": "not_serving"}),
            "{error}"
        );
        assert_eq!(details["local_login"], local, "{error}");
        assert_eq!(details["app"]["message"], setup, "{error}");
        let message = error["message"].as_str().unwrap();
        assert!(message.starts_with(&format!("Cloud can't start {harness}: ")), "{message}");
        assert!(message.contains("no machine was started"), "{message}");
        assert!(message.contains(&format!("Connect {login}: `{connect}`")), "{message}");
        assert!(
            message.contains(
                "Team team_760c83ddd31c6360c927's inference gateway serves none (not_serving)"
            ),
            "{message}"
        );
        assert_eq!(
            message.contains("login on this Mac works only on this Mac"),
            local,
            "{message}"
        );
        // At once and nothing made: no wait, no fresh machine, no second start.
        assert_eq!(fake.paused, Duration::ZERO);
        assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
    }
}
