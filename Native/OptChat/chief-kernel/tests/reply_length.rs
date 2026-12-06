//! The reply length gate (Lawrence: "currently i think the responses are
//! generally too long"). A prompt rule alone did not move the median reply
//! (two runs each, Oct 29), so the send tool checks the length: the first
//! send of a turn over the limit is refused with its word count, and Chief
//! cuts it itself (so no fact is changed by another model); a second send
//! posts as is, so a long answer the user asked for still goes out.

use chief_kernel::replies::{REPLY_MAX_WORDS, length_check, reply_ids, reply_words};

#[test]
fn a_link_counts_as_its_text_not_its_url() {
    let text = "a12 landed [3e1f0a2..9b7c4d1](https://github.com/manaflow-ai/cmux/compare/3e1f0a2...9b7c4d1) on feat-cmux-next.";
    assert_eq!(reply_words(text), 5);
}

#[test]
fn a_short_reply_passes() {
    assert_eq!(
        length_check(
            "Sidebar alignment ~90%: a845 lands it.",
            REPLY_MAX_WORDS,
            false
        ),
        None
    );
}

#[test]
fn the_first_long_reply_of_a_turn_is_refused_with_its_count_then_the_second_posts() {
    let long = "word ".repeat(REPLY_MAX_WORDS + 20);
    let refusal = length_check(&long, REPLY_MAX_WORDS, false).expect("refused");
    assert!(refusal.starts_with("send: refused"), "{refusal}");
    assert!(
        refusal.contains(&format!("{} words", REPLY_MAX_WORDS + 20)),
        "{refusal}"
    );
    assert!(refusal.contains(&REPLY_MAX_WORDS.to_string()), "{refusal}");
    assert_eq!(
        length_check(&long, REPLY_MAX_WORDS, true),
        None,
        "the second send posts"
    );
}

#[test]
fn a_limit_of_zero_turns_the_gate_off() {
    assert_eq!(length_check(&"word ".repeat(500), 0, false), None);
}

// Nov 12-19 on Lawrence's Chief: 112 sends refused, most of them a status
// list (one short line per task, as the person asked) or a Before/After
// table of pictures, which the gate counted as prose. The person reads a
// table and a picture as one thing, and a list line by line.

#[test]
fn table_and_picture_rows_count_no_words() {
    let text = "a1133's shots: bookmarks bar and Page Info, light and dark. Check the bar row in both themes.\n\n\
| | Light | Dark |\n|---|---|---|\n\
| Bookmarks bar | ![bookmarks bar, light](/tmp/shots/11-light-the-native-bookmarks-bar.png) | ![bookmarks bar, dark](/tmp/shots/16-dark-the-native-bookmarks-bar.png) |\n\
| Page Info | ![Page Info, light](/tmp/shots/12-light-page-info-open.png) | ![Page Info, dark](/tmp/shots/17-dark-page-info-open.png) |\n\
![the omnibar bubble, light and dark, side by side](/tmp/shots/bubble.png)";
    assert_eq!(reply_words(text), 17);
    assert_eq!(length_check(text, REPLY_MAX_WORDS, false), None);
}

#[test]
fn a_code_span_counts_as_one_word() {
    assert_eq!(
        reply_words("Run `cmux-ci test --setup rust -- cargo test` again."),
        3
    );
}

#[test]
fn a_status_list_of_short_lines_posts_even_when_its_total_is_over_the_limit() {
    let line = |n: usize| {
        format!(
            "- a12{n}: Sidebar toggle motion ~70%, fleet checks running, then it lands on feat-cmux-next today.\n"
        )
    };
    let text: String = (0..6).map(line).collect();
    assert!(
        reply_words(&text) > REPLY_MAX_WORDS,
        "{}",
        reply_words(&text)
    );
    assert_eq!(length_check(&text, REPLY_MAX_WORDS, false), None);
}

#[test]
fn one_long_list_line_is_refused_and_named() {
    let long = "word ".repeat(40);
    let text = format!("- a1091: done, nothing open.\n- a1120: {long}\n");
    let refusal = length_check(&text, REPLY_MAX_WORDS, false).expect("refused");
    assert!(refusal.starts_with("send: refused"), "{refusal}");
    assert!(refusal.contains("line 2"), "{refusal}");
    assert!(refusal.contains("41 words"), "{refusal}");
    assert_eq!(length_check(&text, REPLY_MAX_WORDS, true), None);
}

#[test]
fn prose_beside_a_list_is_judged_on_its_own() {
    let prose = "word ".repeat(REPLY_MAX_WORDS + 1);
    let text = format!("{prose}\n\n- a1: done.\n");
    let refusal = length_check(&text, REPLY_MAX_WORDS, false).expect("refused");
    assert!(
        refusal.contains(&format!("{} words", REPLY_MAX_WORDS + 1)),
        "{refusal}"
    );
}

// Dec 5, Lawrence's last 300 replies: median 37 words under the 45-word cap,
// 83% with PR numbers, shas or object ids ("number soup"). A reply names work
// in the person's words; the link carries the number.

#[test]
fn a_reply_of_the_old_median_length_is_now_cut() {
    let text = "a1477 is adding the out of terminals error to cmux, based on upstream, as a PR. \
It's in Chief's workspaces as PTY exhaustion error in cmux, and it lands after the fleet checks pass today.";
    assert!(reply_words(text) > REPLY_MAX_WORDS, "{}", reply_words(text));
    assert!(length_check(text, REPLY_MAX_WORDS, false).is_some());
}

#[test]
fn number_soup_is_refused_with_the_ids_named() {
    let text = "a1212 idle CPU: builds for [#74713](https://github.com/manaflow-ai/cmux/pull/74713), \
[#74451](https://github.com/manaflow-ai/cmux/pull/74451) and [b2327d2](https://github.com/manaflow-ai/cmux/commit/b2327d2da6) requeued.";
    assert_eq!(reply_ids(text), ["#74713", "#74451", "b2327d2"]);
    let refusal = length_check(text, REPLY_MAX_WORDS, false).expect("refused");
    assert!(
        refusal.contains("3 ids (#74713, #74451, b2327d2)"),
        "{refusal}"
    );
    assert!(refusal.contains("user's words"), "{refusal}");
    assert_eq!(
        length_check(text, REPLY_MAX_WORDS, true),
        None,
        "the second send posts"
    );
}

#[test]
fn named_links_subagent_ids_and_code_spans_are_not_ids() {
    let text = "a1479: [shortcut hints](https://github.com/manaflow-ai/cmux/pull/74916) are ready \
([dev build](http://127.0.0.1:17320/pr-74916-v4)). Reply `merge #74916` or `hold #74916`.";
    assert!(reply_ids(text).is_empty(), "{:?}", reply_ids(text));
    assert_eq!(length_check(text, REPLY_MAX_WORDS, false), None);
}

#[test]
fn one_id_passes_and_ranges_hq_numbers_and_object_ids_count() {
    assert_eq!(
        length_check(
            "Fixed in [#74367](https://x/pull/74367).",
            REPLY_MAX_WORDS,
            false
        ),
        None
    );
    assert_eq!(
        reply_ids("Landed 0217a26..6a61d23 and hq#49086 in ws_9f3a1c2e8b, step #1."),
        ["0217a26..6a61d23", "hq#49086", "ws_9f3a1c2e8b"]
    );
    assert!(reply_ids("C# and ## headings, 2026, deadbeef, a1470").is_empty());
}
