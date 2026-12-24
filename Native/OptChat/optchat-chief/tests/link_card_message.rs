//! A person's link card reaches the Chief with its URL (Lawrence, Dec 8:
//! a PR link sent alone, then "what's the state of this?", reached the
//! Chief as only the question; the link card had no line in its log).

use crate::common;
use common::*;

use cmux_conversation::{Origin, Part};

const URL: &str = "https://github.com/manaflow-ai/cmux/pull/74056";
/// A user's iPhone Chief, Dec 8: the card showed only "bitbucket.org", and
/// the Chief guessed another PR.
const BITBUCKET: &str = "https://bitbucket.org/acme/phoenix-monorepo/pull-requests/2415";

fn card(url: &str) -> Part {
    Part::LinkPreview {
        url: url.into(),
        title: None,
        site: None,
        image: None,
    }
}

/// A card whose preview has a site (the domain) and maybe a title.
fn card_with(url: &str, site: &str, title: Option<&str>) -> Part {
    Part::LinkPreview {
        url: url.into(),
        title: title.map(Into::into),
        site: Some(site.into()),
        image: None,
    }
}

fn user_lines(h: &Harness) -> Vec<String> {
    h.log()
        .into_iter()
        .filter(|(kind, _)| kind == "user")
        .map(|(_, text)| text)
        .collect()
}

fn text(text: &str) -> Part {
    Part::Text {
        text: text.into(),
        runs: None,
    }
}

#[test]
fn a_link_only_message_then_a_question_both_reach_the_log() {
    let mut h = Harness::new(default_script());
    h.connect();
    // Back to back, as the person sends them: no settle between.
    h.say_parts("user_local", vec![card(URL)]);
    h.say("user_local", "what's the state of this?");
    h.settle();
    let users = user_lines(&h);
    println!("user log lines: {users:?}");
    let link = users.iter().position(|l| l.contains(URL));
    let question = users
        .iter()
        .position(|l| l.contains("what's the state of this?"));
    assert!(
        link.is_some(),
        "the link card's URL is not in the log: {users:?}"
    );
    assert!(
        question.is_some(),
        "the question is not in the log: {users:?}"
    );
    assert!(link <= question, "the link comes first: {users:?}");
}

#[test]
fn message_text_keeps_card_urls_in_order_and_once() {
    let mut m = message(1, "user_local", "");
    m.parts = vec![text("look at"), card(URL), text("fix this")];
    assert_eq!(
        cmux_chief::rules::message_text(&m),
        format!("look at\n{URL}\nfix this")
    );
    // A URL the text already carries is not repeated.
    m.parts = vec![text(&format!("see {URL}")), card(URL)];
    assert_eq!(cmux_chief::rules::message_text(&m), format!("see {URL}"));
    m.parts = vec![card(URL)];
    assert_eq!(cmux_chief::rules::message_text(&m), URL);
}

#[test]
fn an_iphone_bitbucket_card_with_only_its_domain_reaches_the_log_with_its_url() {
    // The owner's paired iPhone, as the remote relay stamps it.
    let mut s = summary();
    s.participants.push(cmux_conversation::Participant {
        id: "remote_inst_1".into(),
        kind: cmux_conversation::ParticipantKind::Human,
        display_name: "iPhone".into(),
        agent_class: None,
        acp_session: None,
        person: Some("user_local".into()),
    });
    let mut h = Harness::in_dir(
        tempfile::tempdir().unwrap(),
        default_script(),
        std::sync::Arc::new(std::sync::Mutex::new(Owner {
            summary: Some(s),
            ..Owner::default()
        })),
    );
    h.connect();
    let m = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "remote_inst_1", "");
        m.parts = vec![card_with(BITBUCKET, "bitbucket.org", None)];
        m.origin = Some(Origin::Remote {
            install: "inst_1".into(),
        });
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(optchat_chief::brain::Input::from(
        optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::Message { message: m },
        },
    ));
    h.say("user_local", "this one has been merged btw");
    h.settle();
    let users = user_lines(&h);
    println!("user log lines: {users:?}");
    let link = users.iter().position(|l| l.contains(BITBUCKET));
    let words = users
        .iter()
        .position(|l| l.contains("this one has been merged btw"));
    assert!(
        link.is_some(),
        "the Bitbucket URL is not in the log: {users:?}"
    );
    assert!(words.is_some() && link <= words, "{users:?}");
}

#[test]
fn github_and_bitbucket_cards_give_their_full_url_with_or_without_a_title() {
    let mut m = message(1, "user_local", "");
    for (url, site, title) in [
        (
            URL,
            "github.com",
            Some("Fix cookie wipe by lawrence · Pull Request #74056"),
        ),
        (URL, "github.com", None),
        (BITBUCKET, "bitbucket.org", None),
        (BITBUCKET, "bitbucket.org", Some("Pull Request #2415")),
    ] {
        m.parts = vec![card_with(url, site, title)];
        assert_eq!(cmux_chief::rules::message_text(&m), url, "{site} {title:?}");
    }
}
