// Codex's Sign in with ChatGPT in the browser (`chatgpt::codex_login`), the default Codex sign-in:
// these fail if Codex's machine sign-in goes back to `codex login --device-auth` by default.
use super::super::parse::auto_url;
use super::super::*;
use super::{codex_stub, device_cli, dir, stub};
use crate::chatgpt::codex_login;

/// Codex signs in with ChatGPT in the browser by default (`chatgpt::codex_login`, run as
/// `acpmux __codex-chatgpt-login`): no device code, and its automatic page (handed to `$BROWSER`,
/// which the sign-in keeps) returns to its listener's `/auth/callback`, so the card opens it on
/// the machine and the approve signs in by itself. The stand-in plays that program.
#[cfg(unix)]
#[tokio::test]
async fn codex_signs_in_with_chatgpt_in_the_browser_by_default() {
    let root = dir("codex-browser");
    let home = root.join("home");
    let approve = root.join("approve");
    let seen = root.join("seen");
    let link = "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&state=s1";
    let program = stub(
        &root,
        "acpmux",
        &format!(
            "printf '%s|%s\\n' \"$1\" \"$CODEX_HOME\" > {seen}\n\
             printf 'Sign in with ChatGPT to use Codex in cmux. Open this link:\\n\\n%s\\n\\n' '{link}'\n\
             \"$BROWSER\" '{link}'\n\
             i=0; while [ ! -e {approve} ]; do i=$((i+1)); [ $i -gt 300 ] && exit 3; sleep 0.05; done\n\
             printf '{{\"auth_mode\":\"chatgpt\",\"tokens\":{{\"id_token\":\"x\"}}}}' > \"$CODEX_HOME/auth.json\"\n",
            seen = seen.display(),
            approve = approve.display(),
        ),
    );
    // A `codex` that would run the device code login: never started.
    let codex = stub(&root, "codex", "echo device >> \"$0.called\"; exit 9\n");
    let mut cli = Cli { program: codex.display().to_string(), ..Cli::default() };
    cli.env.insert(codex_login::TEST_PROGRAM_ENV.into(), program.display().to_string());
    cli.env.insert("HOME".into(), home.display().to_string());
    cli.env.insert("CODEX_HOME".into(), home.join(".codex").display().to_string());
    let m = Machine { root: root.clone(), home: home.clone() };
    let started = start(&m, &cli, Agent::Codex, None).await.expect("started");
    assert_eq!(started.user_code, None, "no device code");
    assert!(!started.needs_code);
    assert_eq!(started.url, link);
    assert_eq!(started.auto_url.as_deref(), Some(link));
    assert_eq!(started.callback_port, Some(1455));
    let ran = std::fs::read_to_string(&seen).unwrap();
    assert_eq!(ran.trim(), format!("{}|{}", codex_login::ARG, home.join(".codex").display()));
    std::fs::write(&approve, "").unwrap();
    let done = finish(&started.login_id, None, None).await.expect("finished");
    assert!(done.signed_in);
    assert!(signed_in_at(Agent::Codex, &home.join(".codex")));
    assert!(!codex.with_extension("called").exists(), "the device code login ran");
    let _ = std::fs::remove_dir_all(&root);
}

/// TODO(cmux) holds: `CMUX_CODEX_DEVICE_AUTH=1` brings Codex's device code login back.
#[cfg(unix)]
#[tokio::test]
async fn the_device_code_login_runs_only_when_turned_on() {
    let root = dir("codex-device-flag");
    let home = root.join("home");
    let approve = root.join("approve");
    let mut cli =
        Cli { program: codex_stub(&root, &approve).display().to_string(), ..device_cli() };
    cli.env.insert("HOME".into(), home.display().to_string());
    cli.env.insert("CODEX_HOME".into(), home.join(".codex").display().to_string());
    let m = Machine { root: root.clone(), home };
    let started = start(&m, &cli, Agent::Codex, None).await.expect("started");
    assert_eq!(started.user_code.as_deref(), Some("ABCD-EFGH"));
    assert!(cancel(&started.login_id));
    let _ = std::fs::remove_dir_all(&root);
}

/// The automatic page of Codex's Sign in with ChatGPT: its `/auth/callback` redirect counts, and
/// only on `localhost` with the port written as it is.
#[test]
fn codex_s_auth_callback_is_an_automatic_page() {
    let page = |redirect: &str| {
        format!(
            "https://auth.openai.com/oauth/authorize?redirect_uri={}&state=s",
            redirect.replace(':', "%3A").replace('/', "%2F")
        )
    };
    let ok = page("http://localhost:1455/auth/callback");
    assert_eq!(auto_url(&ok), Some((ok.clone(), 1455)));
    for bad in [
        "http://127.0.0.1:1455/auth/callback",
        "http://localhost:1455/auth/callbacks",
        "http://localhost:01455/auth/callback",
        "https://localhost:1455/auth/callback",
        "http://localhost:1455/other/callback/x",
    ] {
        assert_eq!(auto_url(&page(bad)), None, "{bad}");
    }
}
