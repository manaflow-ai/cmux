use super::*;
use std::cell::Cell;

#[test]
fn maps_proxy_path_to_github() {
    let req = "protocol=http\nhost=127.0.0.1:47380\npath=github.com/o/r.git\nusername=x\n\n";
    assert_eq!(
        map_request(req).unwrap(),
        "protocol=https\nhost=github.com\npath=o/r.git\nusername=x\n"
    );
    assert!(map_request("protocol=http\nhost=127.0.0.1:1\npath=gitlab.com/o/r\n").is_none());
    assert!(map_request("protocol=http\nhost=127.0.0.1:1\n").is_none());
}

#[test]
fn no_credential_answers_anonymous() {
    assert_eq!(fill_answer(None), "username=cmux-git-cache-anon\npassword=x\n");
    assert_eq!(fill_answer(Some(String::new())), "username=cmux-git-cache-anon\npassword=x\n");
    assert_eq!(fill_answer(Some("username=u\npassword=p\n".into())), "username=u\npassword=p\n");
}

#[test]
fn answer_keeps_only_credentials() {
    let a = "protocol=https\nhost=github.com\npath=o/r.git\nusername=u\npassword=p\nquit=1\n";
    assert_eq!(filter_answer(a), "username=u\npassword=p\n");
}

const REQ: &str = "protocol=https\nhost=github.com\npath=o/r.git\n";
const CRED: &str = "username=u\npassword=p\n";

/// The cache's daemon ends with the test (its socket is in the test's temporary directory).
fn stop_cache(socket: &Path) {
    let _ = std::process::Command::new("git")
        .arg("credential-cache")
        .arg("--socket")
        .arg(socket)
        .arg("exit")
        .stdin(std::process::Stdio::null())
        .status();
}

/// git asks this helper for every fetch through the proxy, and each ask ran the machine's
/// whole helper chain (`git credential fill`, then a Python minting helper or two). At load 60
/// to 240 on a 15-core Mac that chain took 1 to past 10 s, so fetches failed fast with the
/// anonymous marker ("Repository not found", hq-tools refresh 2026-12-12). A credential git
/// approved answers again from the cache for its life, without the chain.
#[test]
fn an_approved_credential_answers_again_without_the_helper_chain() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("c").join("socket");
    let chain = Cell::new(0);
    let fill = |answer: Option<&str>| {
        let answer = answer.map(str::to_owned);
        let chain = &chain;
        move |_: &str| {
            chain.set(chain.get() + 1);
            answer
        }
    };
    let approved = format!("{REQ}{CRED}");
    assert_eq!(get_answer(REQ, Some(&socket), fill(Some(CRED))).as_deref(), Some(CRED));
    store_answer(&approved, Some(&socket), |_| chain.set(chain.get() + 1));
    assert_eq!(chain.get(), 2);
    for _ in 0..3 {
        assert_eq!(get_answer(REQ, Some(&socket), fill(None)).as_deref(), Some(CRED));
        store_answer(&approved, Some(&socket), |_| chain.set(chain.get() + 1));
    }
    let ran = chain.get();
    // Another repository is not answered with this one's credential.
    let other = "protocol=https\nhost=github.com\npath=o/other.git\n";
    assert_eq!(get_answer(other, Some(&socket), |_| None), None);
    // git says it failed: the next ask goes to the chain again.
    erase_answer(&approved, Some(&socket), |_| {});
    assert_eq!(get_answer(REQ, Some(&socket), fill(None)), None);
    let after_erase = chain.get();
    stop_cache(&socket);
    assert_eq!(ran, 2, "the helper chain ran again for a credential the cache holds");
    assert_eq!(after_erase, 3, "an erased credential still answered");
}

#[test]
fn without_a_cache_every_ask_goes_to_the_chain() {
    let chain = Cell::new(0);
    for _ in 0..2 {
        let got = get_answer(REQ, None, |_| {
            chain.set(chain.get() + 1);
            Some(CRED.to_owned())
        });
        assert_eq!(got.as_deref(), Some(CRED));
        store_answer(&format!("{REQ}{CRED}"), None, |_| chain.set(chain.get() + 1));
    }
    assert_eq!(chain.get(), 4);
}
