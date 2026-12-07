use serde_json::Value;

use super::*;

fn strings(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

/// The CLI checks a card with the rules every client reads (`schemas/chat-card/vectors.json`; the Mac and the
/// iPhone in CmuxHomeCore, the agent chat pane in webviews chatCard.ts).
#[test]
fn every_shared_vector() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../schemas/chat-card/vectors.json");
    let vectors: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let cases = vectors["cases"].as_array().unwrap();
    assert!(cases.len() >= 20);
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let result = check(case["body"].as_str().unwrap());
        match case["card"].as_str() {
            Some(kind) => {
                let checked = result.unwrap_or_else(|field| panic!("{name}: refused {field}"));
                assert_eq!(checked.kind, kind, "{name}");
                assert_eq!(checked.fallback, case["fallback"].as_str().unwrap(), "{name}");
            }
            None => assert_eq!(
                result.map(|c| c.kind),
                Err(case["refusal"].as_str().unwrap().to_owned()),
                "{name}"
            ),
        }
    }
}

#[test]
fn a_screen_card_from_its_words() {
    let card = build(&strings(&["screen", "cmux-lawrence-2", "--address", "cmuxs-macbook-pro-2"]))
        .unwrap();
    assert_eq!(
        card.to_string(),
        r#"{"address":"cmuxs-macbook-pro-2","card":"screen","machine":"cmux-lawrence-2"}"#
    );
    assert!(check(&card.to_string()).is_ok());
}

#[test]
fn a_compare_card_from_its_words() {
    let card = build(&strings(&[
        "compare",
        "--title=Sidebar",
        "--columns",
        "Before,After",
        "--row",
        "Light=/tmp/b.png,/tmp/a.png",
        "--row",
        "Dark=/tmp/bd.png,/tmp/ad.png",
    ]))
    .unwrap();
    let checked = check(&card.to_string()).unwrap();
    assert_eq!(checked.kind, "compare");
    assert!(
        checked
            .fallback
            .contains("| Dark | ![Dark · Before](/tmp/bd.png) | ![Dark · After](/tmp/ad.png) |")
    );
}

#[test]
fn a_question_needs_a_reason_the_schema_allows() {
    let words = |reason: &str| {
        strings(&[
            "question",
            "Buy Mobbin?",
            "--reason",
            reason,
            "--option",
            "Buy it=buy Mobbin",
            "--option",
            "Skip",
        ])
    };
    let card = build(&words("money")).unwrap();
    assert_eq!(
        check(&card.to_string()).unwrap().fallback,
        "**Buy Mobbin?**\nReply `buy Mobbin` or `Skip`."
    );
    assert!(card["id"].as_str().unwrap().starts_with("q-"));
    assert_eq!(check(&build(&words("taste")).unwrap().to_string()), Err("reason".to_owned()));
    assert!(build(&strings(&["question", "Buy?", "--option", "Yes", "--option", "No"])).is_err());
}

#[test]
fn a_destructive_option_is_marked() {
    let card = build(&strings(&[
        "question",
        "Delete 47 lanes?",
        "--reason",
        "destructive",
        "--option",
        "Delete",
        "--option",
        "Keep",
        "--destructive",
        "Delete",
    ]))
    .unwrap();
    assert_eq!(card["options"][0]["style"], "destructive");
    assert!(card["options"][1].get("style").is_none());
}

#[test]
fn unknown_words_are_refused() {
    assert!(build(&strings(&["poll", "x"])).is_err());
    assert!(build(&strings(&["screen", "a", "b"])).is_err());
    assert!(build(&strings(&["screen", "a", "--color", "red"])).is_err());
    assert!(build(&strings(&["preview"])).is_err());
}
