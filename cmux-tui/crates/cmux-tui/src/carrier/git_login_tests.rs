//! git's own GitHub login as the carry's second source (cmux#73991).

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use zeroize::Zeroizing;

use super::super::github_login_sync::Local;
use super::super::secrets::own_github_login_with;
use super::*;

const TOKEN: &str = "gho_0123456789abcdefABCDEF0123456789abcd";

fn valid(scopes: Option<&[&str]>) -> Local {
    Local::Valid {
        login: "octocat".to_owned(),
        fingerprint: "f".repeat(16),
        scopes: scopes.map(|list| list.iter().map(|s| (*s).to_owned()).collect()),
    }
}

#[test]
fn only_tokens_github_issued_are_considered() {
    for token in [
        TOKEN,
        "ghp_0123456789abcdef0123",
        "github_pat_11ABCDEF0_0123456789",
        "ghu_abcdefghijklmnop",
    ] {
        assert!(is_github_token(token), "{token}");
    }
    for not in
        ["hunter2", "", "gho_", "gho_short", "glpat-0123456789abcdef", "gho_has space 0123456"]
    {
        assert!(!is_github_token(not), "{not}");
    }
}

#[test]
fn a_fill_answer_gives_only_its_github_token() {
    let answer = format!("protocol=https\nhost=github.com\nusername=octocat\npassword={TOKEN}\n");
    assert_eq!(token_from_fill(&answer).as_deref().map(String::as_str), Some(TOKEN));
    // A password, not a token: never carried.
    assert!(
        token_from_fill("protocol=https\nhost=github.com\nusername=a\npassword=hunter2\n")
            .is_none()
    );
    assert!(token_from_fill("protocol=https\nhost=github.com\n").is_none());
}

#[test]
fn git_is_found_without_the_macos_install_tools_stub() {
    let path = Some(OsString::from("/usr/bin:/bin"));
    let usr_bin = Path::new("/usr/bin/git");
    let found = resolve_git_with(path.clone(), |p| p == usr_bin);
    if cfg!(target_os = "macos") {
        // /usr/bin/git opens the "install developer tools" dialog when they are missing.
        assert_eq!(found, None);
    } else {
        assert_eq!(found.as_deref(), Some(usr_bin));
    }
    let brew = Path::new("/opt/homebrew/bin/git");
    assert_eq!(
        resolve_git_with(path.clone(), |p| p == brew || p == usr_bin).as_deref(),
        Some(brew)
    );
    let tools = Path::new("/Library/Developer/CommandLineTools/usr/bin/git");
    if cfg!(target_os = "macos") {
        assert_eq!(resolve_git_with(path, |p| p == tools || p == usr_bin).as_deref(), Some(tools));
    }
    let own = Path::new("/Users/x/bin/git");
    let path = Some(OsString::from("/Users/x/bin:/opt/homebrew/bin"));
    assert_eq!(resolve_git_with(path, |p| p == own || p == brew).as_deref(), Some(own));
    assert_eq!(resolve_git_with(None, |_| false), None);
}

/// A real git, its config only the test's: `store` with `creds` as its file.
fn fill_from_store(creds: Option<&str>) -> Option<Option<Zeroizing<String>>> {
    let git = resolve_git_with(std::env::var_os("PATH"), |p| p.is_file())?;
    let dir = tempfile::tempdir().ok()?;
    let store = dir.path().join("creds");
    let config = dir.path().join("gitconfig");
    if let Some(creds) = creds {
        std::fs::write(&store, creds).ok()?;
        let helper = format!("[credential]\n\thelper = store --file={}\n", store.display());
        std::fs::write(&config, helper).ok()?;
    } else {
        std::fs::write(&config, "").ok()?;
    }
    let home: PathBuf = dir.path().to_owned();
    let envs = [
        ("HOME", home.as_os_str()),
        ("XDG_CONFIG_HOME", home.as_os_str()),
        ("GIT_CONFIG_GLOBAL", config.as_os_str()),
        ("GIT_CONFIG_NOSYSTEM", std::ffi::OsStr::new("1")),
    ];
    Some(fill_with(git.as_os_str(), &envs))
}

#[test]
fn git_answers_its_saved_github_token_with_no_prompt() {
    let Some(found) = fill_from_store(Some(&format!("https://octocat:{TOKEN}@github.com\n")))
    else {
        eprintln!("no git here: skipped");
        return;
    };
    assert_eq!(found.as_deref().map(String::as_str), Some(TOKEN));
    // Another host's token is not github.com's.
    let other = fill_from_store(Some(&format!("https://octocat:{TOKEN}@gitlab.com\n"))).flatten();
    assert!(other.is_none());
    // A saved password is never a token.
    let password = fill_from_store(Some("https://octocat:hunter2@github.com\n")).flatten();
    assert!(password.is_none());
    // No helper: git would prompt; with prompts off it answers nothing, at once.
    let started = std::time::Instant::now();
    assert!(fill_from_store(None).flatten().is_none());
    assert!(started.elapsed() < WAIT);
}

#[test]
fn githubs_answer_reads_as_gh_s_does() {
    let body = r#"{"login":"octocat","id":1}"#;
    assert_eq!(
        local_from_answer("f".repeat(16), 200, Some("repo, read:org"), body),
        valid(Some(&["repo", "read:org"]))
    );
    assert_eq!(local_from_answer("f".repeat(16), 200, Some(""), body), valid(None));
    assert_eq!(local_from_answer("f".repeat(16), 200, None, body), valid(None));
    assert_eq!(
        local_from_answer("f".repeat(16), 401, None, "{}"),
        Local::Rejected { fingerprint: "f".repeat(16) }
    );
    assert_eq!(local_from_answer("f".repeat(16), 502, None, body), Local::Unreachable);
    assert_eq!(
        local_from_answer("f".repeat(16), 200, None, r#"{"login":"a b"}"#),
        Local::Unreachable
    );
}

#[test]
fn only_a_token_github_accepted_for_private_repos_is_carried() {
    assert!(carryable(&valid(None)));
    assert!(carryable(&valid(Some(&["repo", "workflow"]))));
    assert!(!carryable(&valid(Some(&["read:user", "public_repo"]))));
    assert!(!carryable(&Local::Rejected { fingerprint: "f".repeat(16) }));
    assert!(!carryable(&Local::Unreachable));

    let token = || Some(Zeroizing::new(TOKEN.to_owned()));
    assert!(login_with(|| None, |_| panic!("nothing to check")).is_none());
    assert!(login_with(token, |_| Local::Rejected { fingerprint: "f".repeat(16) }).is_none());
    assert!(login_with(token, |_| Local::Unreachable).is_none());
    let (local, carried) = login_with(token, |checked| {
        assert_eq!(checked, TOKEN);
        valid(Some(&["repo"]))
    })
    .unwrap();
    assert_eq!(local, valid(Some(&["repo"])));
    assert_eq!(carried.as_str(), TOKEN);
}

#[test]
fn the_carry_uses_only_gh_and_never_falls_back_to_git() {
    let gh_token = "gho_ghghghghghghghghghghghghghghghghghgh";
    let gh = || Some((Zeroizing::new(gh_token.to_owned()), Some("gh-user".to_owned())));
    let (token, login) = own_github_login_with(gh).unwrap();
    assert_eq!((token.as_str(), login.as_deref()), (gh_token, Some("gh-user")));
    assert!(own_github_login_with(|| None).is_none());
}

/// tests/egress_seeded.json names this test for the `cmux_tui::carrier::git_login` gate site.
#[test]
fn the_git_token_rides_only_in_authorization_to_github() {
    cmux_egress::capture::install().unwrap();
    let seeded = "gho_SEEDgitLoginToken0123456789abcdefABCD";
    let _ = check_at("https://api.github.com", seeded);
    let sent = cmux_egress::capture::requests_to("api.github.com");
    assert!(sent.iter().any(|request| request.target == "/user"), "{sent:?}");
    let places = cmux_egress::capture::leaks(seeded);
    assert!(!places.is_empty(), "{places:?}");
    assert!(places.iter().all(|place| place.ends_with(": header authorization")), "{places:?}");
}
