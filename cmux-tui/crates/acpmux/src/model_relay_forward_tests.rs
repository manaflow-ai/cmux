use super::*;
use crate::hub_carrier::model_relay::admit;

fn book() -> Vec<(String, String)> {
    vec![("key-of-my-other-machine".to_owned(), "work".to_owned())]
}

#[test]
fn a_home_machine_relays_only_for_the_same_persons_machines() {
    assert!(admit(true, false, &book(), "key-of-my-other-machine").is_ok());
    // A machine the address book does not list as this person's: a teammate's, a lent one.
    let other = admit(true, false, &book(), "key-of-someone-elses-machine").unwrap_err();
    assert_eq!(other.reason, "relay.not_same_person");
    assert_eq!(admit(true, false, &book(), "").unwrap_err().reason, "relay.not_same_person");
    assert_eq!(admit(true, false, &[], "key-of-my-other-machine").unwrap_err().reason, "relay.not_same_person");
    // Not a home machine: no one, the person's own machines included.
    assert_eq!(admit(false, false, &book(), "key-of-my-other-machine").unwrap_err().reason, "relay.off");
    // A machine that itself uses a home relays for no one.
    assert_eq!(admit(true, true, &book(), "key-of-my-other-machine").unwrap_err().reason, "relay.chained");
}

#[test]
fn a_launch_gets_the_forwards_base_url_and_a_placeholder_key() {
    assert_eq!(
        env_for(Provider::Gemini, 4123),
        vec![
            ("GOOGLE_GEMINI_BASE_URL".to_owned(), "http://127.0.0.1:4123/gemini".to_owned()),
            ("GEMINI_API_KEY".to_owned(), PLACEHOLDER_KEY.to_owned()),
        ]
    );
}

#[test]
fn an_unreachable_home_says_what_to_do_and_never_blames_the_person() {
    let down = unreachable("home-1", "machine.unreachable");
    assert_eq!((down.status, down.reason), (503, "relay.home_unreachable"));
    assert!(down.message.contains("home-1") && down.message.contains("API key"), "{}", down.message);
    assert!(unreachable("home-1", "relay.not_same_person").message.contains("not one of your own machines"));
    assert!(unreachable("home-1", "relay.off").message.contains("Settings"));
}

struct Never;

#[async_trait]
impl HomeDial for Never {
    fn home(&self) -> String {
        "home-1".to_owned()
    }
    async fn dial(&self) -> Result<Box<dyn Io>, DialFailure> {
        Err(DialFailure { last: true, reason: "relay.off".to_owned() })
    }
    async fn wake(&self) {
        panic!("a refusal no retry cures wakes no machine");
    }
}

#[tokio::test]
async fn a_refusing_home_answers_one_503_at_once() {
    let (mut harness, forward) = tokio::io::duplex(64 * 1024);
    harness.write_all(b"POST /gemini/v1beta/models/g:generateContent HTTP/1.1\r\ncontent-length: 0\r\n\r\n").await.unwrap();
    carry(forward, &Never, Bounds::default()).await;
    let mut answer = String::new();
    harness.read_to_string(&mut answer).await.unwrap();
    assert!(answer.starts_with("HTTP/1.1 503 "), "{answer}");
    assert!(answer.contains("relay.home_unreachable"), "{answer}");
}
