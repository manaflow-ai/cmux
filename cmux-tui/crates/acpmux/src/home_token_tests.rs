use super::*;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

fn book() -> Vec<(String, String)> {
    vec![("key-of-my-other-machine".to_owned(), "work".to_owned())]
}

#[test]
fn a_home_machine_issues_tokens_only_to_the_same_persons_machines() {
    assert!(admit(true, &book(), "key-of-my-other-machine").is_ok());
    // A machine the address book does not list as this person's: a teammate's, a lent one.
    assert_eq!(admit(true, &book(), "key-of-someone-elses-machine").unwrap_err().reason, "token.not_same_person");
    assert_eq!(admit(true, &book(), "").unwrap_err().reason, "token.not_same_person");
    assert_eq!(admit(true, &[], "key-of-my-other-machine").unwrap_err().reason, "token.not_same_person");
    // Not a home machine: no one, the person's own machines included.
    assert_eq!(admit(false, &book(), "key-of-my-other-machine").unwrap_err().reason, "token.off");
}

#[test]
fn an_answer_carries_the_access_token_and_never_a_refresh_token() {
    let issued = Issued { access_token: "stand-in-access".into(), expires_at: 100, account: Some("acct".into()) };
    let line = answer_line(&Ok(issued.clone()));
    assert!(!line.contains("refresh"), "{line}");
    assert_eq!(parse_answer(&line).unwrap(), issued);
    assert!(!format!("{issued:?}").contains("stand-in-access"));
    let refused = answer_line(&Err(Refusal::new("token.not_same_person", "no")));
    assert_eq!(parse_answer(&refused).unwrap_err().reason, "token.not_same_person");
    assert_eq!(parse_request(&request_line(Harness::Gemini)), Some(Harness::Gemini));
    assert_eq!(parse_request(r#"{"harness":"claude"}"#), None);
}

/// A stand-in home: its sign-in refreshes into a new token each time less than the margin is left
/// (as `chatgpt::Service::token` and `GeminiSource` do), and it counts its refreshes.
struct StandInHome {
    life: u64,
    refreshes: AtomicU64,
    current: tokio::sync::Mutex<Option<Issued>>,
    asleep: AtomicBool,
    wakes: AtomicU64,
    listed: bool,
}

impl StandInHome {
    fn new(life: u64, listed: bool) -> Arc<Self> {
        Arc::new(Self {
            life,
            refreshes: AtomicU64::new(0),
            current: tokio::sync::Mutex::new(None),
            asleep: AtomicBool::new(false),
            wakes: AtomicU64::new(0),
            listed,
        })
    }
}

#[async_trait]
impl Source for StandInHome {
    async fn issue(&self, _: Harness) -> Result<Issued, Refusal> {
        let mut current = self.current.lock().await;
        let now = now_secs();
        if let Some(issued) = current.as_ref().filter(|i| i.left(now) > 1) {
            return Ok(issued.clone());
        }
        let n = self.refreshes.fetch_add(1, Ordering::SeqCst) + 1;
        let issued = Issued { access_token: format!("stand-in-access-{n}"), expires_at: now + self.life, account: None };
        *current = Some(issued.clone());
        Ok(issued)
    }
}

/// One machine's way to the stand-in home: the real wire (`ask_over` to `serve`) behind the real
/// same-person rule, with `key` as the machine key the handshake proved.
struct Machine {
    home: Arc<StandInHome>,
    key: &'static str,
}

#[async_trait]
impl Home for Machine {
    fn name(&self) -> String {
        "home-1".to_owned()
    }

    async fn ask(&self, harness: Harness) -> Result<Issued, AskFailure> {
        if self.home.asleep.load(Ordering::SeqCst) {
            return Err(AskFailure { last: false, refusal: Refusal::new("machine.unreachable", "asleep") });
        }
        let book = if self.home.listed { book() } else { Vec::new() };
        admit(true, &book, self.key).map_err(|refusal| AskFailure { last: true, refusal })?;
        let (near, far) = tokio::io::duplex(64 * 1024);
        let home = self.home.clone();
        tokio::spawn(async move { serve(far, home.as_ref()).await });
        ask_over(near, harness).await.map_err(|refusal| AskFailure { last: refusal.reason.starts_with("token."), refusal })
    }

    async fn wake(&self) {
        self.home.wakes.fetch_add(1, Ordering::SeqCst);
        let home = self.home.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(300)).await;
            home.asleep.store(false, Ordering::SeqCst);
        });
    }
}

fn keeper(home: &Arc<StandInHome>, key: &'static str, margin: u64) -> Keeper {
    let bounds = Bounds { margin: Duration::from_secs(margin), wait: Duration::from_secs(5), step: Duration::from_millis(50) };
    Keeper::new(Arc::new(Machine { home: home.clone(), key }), bounds)
}

/// A machine that lives through two expiries always holds a token with life left: the keeper
/// asks again before each expiry, and the home refreshed exactly once per token life.
#[tokio::test]
async fn a_machine_that_outlives_two_expiries_always_has_a_live_token() {
    let home = StandInHome::new(3, true);
    let keeper = keeper(&home, "key-of-my-other-machine", 1);
    let began = std::time::Instant::now();
    let mut seen = std::collections::BTreeSet::new();
    while began.elapsed() < Duration::from_millis(7500) {
        let issued = keeper.current(Harness::Gemini).await.unwrap();
        assert!(issued.left(now_secs()) > 0, "an expired token was handed to the harness");
        seen.insert(issued.access_token);
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(seen.len() >= 3, "two expiries passed, so at least three tokens: {}", seen.len());
    assert_eq!(home.refreshes.load(Ordering::SeqCst) as usize, seen.len());
    assert_eq!(home.wakes.load(Ordering::SeqCst), 0);
}

/// A sleeping home is woken once, and the ask is answered with no error.
#[tokio::test]
async fn a_sleeping_home_machine_is_woken_once_and_answers() {
    let home = StandInHome::new(600, true);
    home.asleep.store(true, Ordering::SeqCst);
    let keeper = keeper(&home, "key-of-my-other-machine", 1);
    let began = std::time::Instant::now();
    let issued = keeper.current(Harness::Codex).await.unwrap();
    assert_eq!(issued.access_token, "stand-in-access-1");
    assert_eq!(home.wakes.load(Ordering::SeqCst), 1);
    println!("home asleep: woken and answered in {:?}", began.elapsed());
}

/// A home that stays unreachable: a machine keeps the token it holds until it expires, and a
/// machine with none gets a line that says what to do.
#[tokio::test]
async fn an_unreachable_home_keeps_a_live_token_and_says_what_to_do_without_one() {
    let home = StandInHome::new(600, true);
    let held = keeper(&home, "key-of-my-other-machine", 3600);
    let first = held.current(Harness::Gemini).await.unwrap();
    let home_down = Arc::new(Never);
    let none = Keeper::new(home_down, Bounds { margin: Duration::from_secs(1), wait: Duration::from_millis(200), step: Duration::from_millis(50) });
    let refusal = none.current(Harness::Gemini).await.unwrap_err();
    assert!(refusal.message.contains("home-1") && refusal.message.contains("API key"), "{}", refusal.message);
    // The margin (an hour) is more than the token's life, so every call asks; the home now sleeps
    // and never wakes in time, and the held token is still the answer.
    home.asleep.store(true, Ordering::SeqCst);
    let bounds = Bounds { margin: Duration::from_secs(3600), wait: Duration::from_millis(100), step: Duration::from_millis(50) };
    let stuck = Keeper::new(Arc::new(NoWake(Machine { home: home.clone(), key: "key-of-my-other-machine" })), bounds);
    *stuck.held[Harness::Gemini.slot()].lock().await = Some(first.clone());
    assert_eq!(stuck.current(Harness::Gemini).await.unwrap(), first);
}

struct Never;

#[async_trait]
impl Home for Never {
    fn name(&self) -> String {
        "home-1".to_owned()
    }
    async fn ask(&self, _: Harness) -> Result<Issued, AskFailure> {
        Err(AskFailure { last: false, refusal: Refusal::new("machine.unreachable", "down") })
    }
    async fn wake(&self) {}
}

struct NoWake(Machine);

#[async_trait]
impl Home for NoWake {
    fn name(&self) -> String {
        self.0.name()
    }
    async fn ask(&self, harness: Harness) -> Result<Issued, AskFailure> {
        self.0.ask(harness).await
    }
    async fn wake(&self) {}
}

/// A second machine of the same person gets the token the first holds: the home refreshes
/// nothing for it, and the first machine's token keeps working.
#[tokio::test]
async fn a_second_machine_does_not_disturb_the_first() {
    let home = StandInHome::new(600, true);
    let first = keeper(&home, "key-of-my-other-machine", 1);
    let second = keeper(&home, "key-of-my-other-machine", 1);
    let a = first.current(Harness::Codex).await.unwrap();
    let b = second.current(Harness::Codex).await.unwrap();
    let again = first.current(Harness::Codex).await.unwrap();
    assert_eq!(a, b);
    assert_eq!(a, again);
    assert_eq!(home.refreshes.load(Ordering::SeqCst), 1);
}

/// Another person's machine is refused by the home, at once, with no wake and no token.
#[tokio::test]
async fn another_persons_machine_is_refused_and_gets_no_token() {
    let home = StandInHome::new(600, true);
    let other = keeper(&home, "key-of-someone-elses-machine", 1);
    let refusal = other.current(Harness::Gemini).await.unwrap_err();
    assert_eq!(refusal.reason, "token.not_same_person");
    assert!(refusal.message.contains("not one of your own machines"), "{}", refusal.message);
    assert_eq!(home.refreshes.load(Ordering::SeqCst), 0);
    assert_eq!(home.wakes.load(Ordering::SeqCst), 0);
}

#[test]
fn codexs_access_file_holds_only_the_short_lived_token() {
    let folder = tempfile::tempdir().unwrap();
    let path = folder.path().join("codex-broker/access.json");
    let issued = Issued { access_token: "stand-in-access".into(), expires_at: now_secs() + 600, account: Some("acct-1".into()) };
    write_codex_access(&path, &issued).unwrap();
    let text = std::fs::read_to_string(&path).unwrap();
    assert!(!text.contains("refresh"), "{text}");
    let value: serde_json::Value = serde_json::from_str(&text).unwrap();
    assert_eq!(value["bridge"], "codex-external-access-v1");
    assert_eq!(value["chatgptAccountId"], "acct-1");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o077, 0);
    }
    // No account named anywhere: no file, so Codex keeps its normal sign-in path.
    let nameless = Issued { access_token: "opaque".into(), expires_at: 1, account: None };
    assert!(write_codex_access(&folder.path().join("x/access.json"), &nameless).is_err());
}
