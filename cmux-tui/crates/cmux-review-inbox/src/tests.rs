use super::*;

fn pr(number: u64, title: &str, body: &str) -> Pr {
    Pr {
        repo: "o/r".to_owned(),
        number,
        title: title.to_owned(),
        body: body.to_owned(),
        state: "open".to_owned(),
        head: format!("{number:040}"),
        checks: Checks { passed: 3, read: true, ..Checks::default() },
        ..Pr::default()
    }
}

fn decide() -> Verdict {
    Verdict { route: Route::Decision, held: String::new() }
}

#[test]
fn a_for_you_line_wins() {
    let body = "Leo, 2026-12-13: \"the gap\"\n\nFor you: **Thinking** sits right under Working again.\n\n## Cause\nlong";
    assert_eq!(line_for_you("t", body), "Thinking sits right under Working again.");
}

#[test]
fn the_summary_section_is_read_past_the_askers_quote() {
    let body = "Leo, 2026-12-13: \"when i sent you a message just now there was this weird gap\"\n\n\
                ## Summary\n\nThe chat ⋯ menu keeps its submenus open while the pointer crosses to them. Also more.\n";
    assert_eq!(
        line_for_you("Chat menu", body),
        "The chat ⋯ menu keeps its submenus open while the pointer crosses to them."
    );
}

#[test]
fn a_cubic_summary_counts() {
    let body = "Authorship: opened by the lander GitHub App.\n\n<!-- This is an auto-generated description by cubic. -->\n\
                ## Summary by cubic\nAdds a Search tab to the iOS tab bar that searches every Mac's chats. It is fast.\n\n\
                - **New Features**\n  - x";
    assert_eq!(
        line_for_you("iOS: a Search tab", body),
        "Adds a Search tab to the iOS tab bar that searches every Mac's chats."
    );
}

#[test]
fn with_no_words_the_title_is_the_line_without_its_ask_tag() {
    assert_eq!(
        line_for_you(
            "[ask-083cb1e333] Color native link cards by pull request state",
            "## Changelog\nnone"
        ),
        "Color native link cards by pull request state"
    );
}

#[test]
fn media_keeps_videos_first_and_drops_footers() {
    let body = "## Before\n![shot](https://raw.githubusercontent.com/o/r/media/a.png)\n\
                ## After\n![after shot](https://raw.githubusercontent.com/o/r/media/b.png)\n\
                https://github.com/user-attachments/assets/0a1b2c3d-1111-2222-3333-444455556666\n\
                <img alt=\"Show it working\" src=\"https://pr-comments-assets.blacksmith.sh/codesmith/proof.png\">\n\
                [![CI](https://img.shields.io/badge/ci-green.svg)](x)\n";
    let got = media(body);
    assert_eq!(got.len(), 3, "{got:?}");
    assert_eq!(got[0].kind, MediaKind::Video);
    assert_eq!((got[1].label.as_str(), got[2].label.as_str()), ("before", "after"));
}

#[test]
fn an_mp4_and_an_html_video_are_videos() {
    let body = "<video src=\"https://example.com/flow-120fps.mp4\"></video>\nsee https://example.com/x.mov.";
    let got = media(body);
    assert_eq!(
        got.iter().map(|m| m.kind).collect::<Vec<_>>(),
        vec![MediaKind::Video, MediaKind::Video]
    );
    assert_eq!(got[1].url, "https://example.com/x.mov");
}

#[test]
fn checks_unread_are_never_green() {
    assert_eq!(card_checks(&Checks::default()).state, CheckState::Unknown);
    let red =
        Checks { passed: 9, failed: vec!["lint".into()], pending: vec!["e2e".into()], read: true };
    assert_eq!(card_checks(&red).state, CheckState::Red);
    let running =
        Checks { passed: 9, pending: vec!["e2e".into()], read: true, ..Checks::default() };
    assert_eq!(card_checks(&running).state, CheckState::Running);
}

#[test]
fn the_decision_names_hold_feature_setting_look_or_behaviour() {
    let mut p = pr(1, "feat(dictation): in-box cloud transcription", "");
    assert_eq!(decision(&p, "").0, Kind::Feature);
    assert!(decision(&p, "label hold").1.starts_with("Held (label hold)"));
    p.title = "Settings: show MCP servers on the Agents page".into();
    assert_eq!(decision(&p, "").0, Kind::Setting);
    p.title = "Fit window-scoped native views to their pane".into();
    p.files = vec!["webviews/src/agent-session/App.tsx".into()];
    assert_eq!(decision(&p, "").0, Kind::Look);
    p.files = vec!["Packages/macOS/CmuxNext/Sources/X/Scaling.swift".into()];
    assert_eq!(decision(&p, "").0, Kind::Behaviour);
}

#[test]
fn fixes_proof_closed_and_drafts_are_hidden_and_counted() {
    let mut closed = pr(4, "d", "");
    closed.merged = true;
    let mut draft = pr(5, "e", "");
    draft.draft = true;
    let prs = vec![pr(1, "a", ""), pr(2, "b", ""), pr(3, "c", ""), closed, draft, pr(6, "f", "")];
    let verdicts = HashMap::from([
        (1, decide()),
        (2, Verdict { route: Route::Fix, held: String::new() }),
        (3, Verdict { route: Route::Proof, held: String::new() }),
    ]);
    let inbox = build(&prs, &verdicts, &HashMap::new());
    assert_eq!(inbox.cards.iter().map(|c| c.number).collect::<Vec<_>>(), vec![1, 6]);
    assert_eq!(inbox.hidden.fixes, vec![2]);
    assert_eq!(inbox.hidden.proof, vec![3]);
    assert_eq!(inbox.hidden.closed, vec![4]);
    assert_eq!(inbox.hidden.drafts, vec![5]);
    assert_eq!(inbox.hidden.unrouted, vec![6]);
}

#[test]
fn a_snooze_lasts_until_the_head_moves() {
    let p = pr(7, "a", "");
    let verdicts = HashMap::from([(7, decide())]);
    let same = HashMap::from([(7, p.head.clone())]);
    assert_eq!(build(std::slice::from_ref(&p), &verdicts, &same).hidden.snoozed, vec![7]);
    let moved = HashMap::from([(7, "f".repeat(40))]);
    assert_eq!(build(&[p], &verdicts, &moved).cards.len(), 1);
}

#[test]
fn one_change_under_one_title_is_one_card_led_by_the_unheld_green_newest() {
    let mut held = pr(10, "Draw no scroll rail in the relaunch chat copy", "");
    held.checks.failed = vec!["x".into()];
    let prs = vec![
        held,
        pr(11, "Draw no scroll rail in the relaunch chat copy", ""),
        pr(12, "Draw no scroll rail in the relaunch chat copy (#9)", ""),
    ];
    let verdicts = HashMap::from([
        (10, Verdict { route: Route::Decision, held: "label hold".into() }),
        (11, decide()),
        (12, decide()),
    ]);
    let inbox = build(&prs, &verdicts, &HashMap::new());
    assert_eq!(inbox.cards.len(), 1);
    assert_eq!(inbox.cards[0].number, 12);
    assert_eq!(inbox.cards[0].also, vec![10, 11]);
}

#[test]
fn held_cards_go_last_and_green_before_red() {
    let mut red = pr(1, "a", "");
    red.checks.failed = vec!["x".into()];
    let green = pr(2, "b", "");
    let held = pr(3, "c", "");
    let verdicts = HashMap::from([
        (1, decide()),
        (2, decide()),
        (3, Verdict { route: Route::Decision, held: "a HOLD: line".into() }),
    ]);
    let order: Vec<u64> = build(&[red, green, held], &verdicts, &HashMap::new())
        .cards
        .iter()
        .map(|c| c.number)
        .collect();
    assert_eq!(order, vec![2, 1, 3]);
}

#[test]
fn an_unknown_route_word_is_a_decision() {
    assert_eq!(Route::parse("leo"), Route::Decision);
    assert_eq!(Route::parse("something new"), Route::Decision);
    assert_eq!(Route::parse(" FIX "), Route::Fix);
}

/// Leo's list of 2026-12-14 (31 PRs, read live that day, bodies cut to 4 KB), with the routes the
/// route command (product_leo_ok.review_route) gave them.
#[test]
fn leos_seed_list_of_2026_12_14() {
    #[derive(Deserialize)]
    struct Seed {
        prs: Vec<Pr>,
        verdicts: HashMap<String, RawVerdict>,
    }
    #[derive(Deserialize)]
    struct RawVerdict {
        route: String,
        held: String,
    }
    let seed: Seed =
        serde_json::from_str(include_str!("../tests/fixtures/seed-2026-12-14.json")).expect("seed");
    let verdicts: HashMap<u64, Verdict> = seed
        .verdicts
        .into_iter()
        .map(|(n, v)| {
            (n.parse().expect("number"), Verdict { route: Route::parse(&v.route), held: v.held })
        })
        .collect();
    let inbox = build(&seed.prs, &verdicts, &HashMap::new());
    assert_eq!(inbox.hidden.closed, vec![83873]);
    assert_eq!(inbox.hidden.fixes, vec![83115, 83403, 83776]);
    assert_eq!(inbox.hidden.proof, vec![83750]);
    // 25 open decisions, five of them one change ("Draw no scroll rail in the relaunch chat copy").
    assert_eq!(inbox.cards.len(), 21);
    let rail =
        inbox.cards.iter().find(|c| c.title.starts_with("Draw no scroll rail")).expect("rail");
    assert_eq!(rail.also.len(), 4);
    for card in &inbox.cards {
        assert!(
            !card.line.is_empty() && card.line.chars().count() <= LINE_MAX,
            "#{}: {:?}",
            card.number,
            card.line
        );
        assert!(card.media.iter().all(|m| !m.url.contains("blacksmith")), "#{}", card.number);
    }
    let held: Vec<u64> =
        inbox.cards.iter().filter(|c| c.held.is_some()).map(|c| c.number).collect();
    assert!(held.contains(&83290) && held.contains(&82301) && held.contains(&83091), "{held:?}");
    assert_eq!(inbox.cards.iter().find(|c| c.number == 82713).map(|c| c.kind), Some(Kind::Feature));
}
