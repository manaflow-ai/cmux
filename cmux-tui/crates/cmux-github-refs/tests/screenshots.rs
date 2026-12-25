//! The four replies Leo showed on 2026-12-09, each drawn with a wrong or missing repository.

use cmux_github_refs::Store;

const CMUX: &str = "manaflow-ai/cmux";
const HQ: &str = "manaflow-ai/cmuxterm-hq";
const INFRA: &str = "manaflow-ai/cmux-infra";
const CI: &str = "manaflow-ai/cmux-ci";
const LW: &str = "teamleaderleo/leo-workspace";

fn utf16(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
}

/// A store that has seen these repositories (their addresses in some chat's tool output).
fn seen(repos: &[&str]) -> Store {
    let mut store = Store::new();
    for repo in repos {
        store.observe(Some("elsewhere"), &utf16(&format!("https://github.com/{repo}")));
    }
    store
}

/// Each link in `chat`'s `text` as written, with `owner/repo#N`.
fn links(store: &mut Store, chat: &str, text: &str) -> Vec<(String, String)> {
    let units = utf16(text);
    store
        .link(Some(chat), &units)
        .into_iter()
        .map(|link| {
            (
                String::from_utf16_lossy(&units[link.start..link.end]),
                format!("{}#{}", store.repo(link.repo.unwrap()), link.number),
            )
        })
        .collect()
}

fn pairs(expected: &[(&str, &str)]) -> Vec<(String, String)> {
    expected.iter().map(|(text, link)| ((*text).to_owned(), (*link).to_owned())).collect()
}

/// "this was erroneously marked hq instead of infra": `#3095` follows `cmux-infra #3580` in one list.
#[test]
fn bare_number_after_a_named_one_in_the_same_list_is_that_repository() {
    let mut store = seen(&[CMUX, HQ, INFRA]);
    // The chat's folder is hq's, and hq has a #3095 too: neither outweighs the sentence.
    store.set_folder("coord", Some(HQ));
    store.observe(Some("coord"), &utf16("https://github.com/manaflow-ai/cmuxterm-hq/pull/3095"));
    let text = "Stuck: cmux#78652 (open, approved, all checks green), cmux#78659, and cmux-infra #3580 and #3095. \
                #78652 is the fix for the roughly 30-second reconnect after resume.";
    store.observe(Some("coord"), &utf16(text));
    assert_eq!(
        links(&mut store, "coord", text),
        pairs(&[
            ("cmux#78652", "manaflow-ai/cmux#78652"),
            ("cmux#78659", "manaflow-ai/cmux#78659"),
            ("cmux-infra #3580", "manaflow-ai/cmux-infra#3580"),
            ("#3095", "manaflow-ai/cmux-infra#3095"),
            // A new sentence: the chat named #78652 in cmux.
            ("#78652", "manaflow-ai/cmux#78652"),
        ])
    );
}

/// "idk if we've fixed link guessing yet": `hq#52828` was text beside a `cmuxterm-hq#52330` chip.
#[test]
fn short_names_come_from_the_repositories_seen() {
    let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
    let text = "…merged, hq#52828 and cmuxterm-hq#52330.";
    assert_eq!(
        links(&mut store, "c", text),
        pairs(&[
            ("hq#52828", "manaflow-ai/cmuxterm-hq#52828"),
            ("cmuxterm-hq#52330", "manaflow-ai/cmuxterm-hq#52330")
        ])
    );
    // Not seen yet: nothing guessed.
    let mut fresh = seen(&[CMUX]);
    assert_eq!(links(&mut fresh, "c", text), pairs(&[]));
}

/// The third screenshot: `cmux-ci#899`, `cmux-infra#3699`, `cmux-ci#900` and `hq#52826` were text.
#[test]
fn every_seen_repository_links_by_its_name() {
    let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
    let text = "| cmux-ci#899 | cmux-infra#3699 | cmux-ci#900 | hq#52826 | cmux#78440 | infra #12 | leo-workspace#7 |";
    assert_eq!(
        links(&mut store, "c", text),
        pairs(&[
            ("cmux-ci#899", "manaflow-ai/cmux-ci#899"),
            ("cmux-infra#3699", "manaflow-ai/cmux-infra#3699"),
            ("cmux-ci#900", "manaflow-ai/cmux-ci#900"),
            ("hq#52826", "manaflow-ai/cmuxterm-hq#52826"),
            ("cmux#78440", "manaflow-ai/cmux#78440"),
            ("infra #12", "manaflow-ai/cmux-infra#12"),
            ("leo-workspace#7", "teamleaderleo/leo-workspace#7"),
        ])
    );
}

/// "like this became cmux instead of cmuxterm-hq": bare hq numbers drawn as `cmux#52790`, because
/// cmux had pull requests of those numbers. Only this chat's evidence binds a bare number.
#[test]
fn bare_numbers_bind_only_on_this_chats_evidence() {
    let text = "- **Other failures:** six open PRs already in the land queue cover the rest: #52790, #52509, \
                #52867, #52822, #52773 and #52290. Main turns green as they merge.";
    let mut store = seen(&[CMUX, HQ]);
    // Another chat named cmux pull requests of these numbers: no evidence for this one.
    store.observe(
        Some("other"),
        &utf16("cmux#52790 and https://github.com/manaflow-ai/cmux/pull/52822"),
    );
    assert_eq!(
        links(&mut store, "coord", text),
        pairs(&[]),
        "no evidence in this chat: text, not cmux"
    );
    // The message this reply answered named them in hq.
    store.observe(
        Some("coord"),
        &utf16("hq main Skills red: hq#52790, hq#52509, hq#52867, https://github.com/manaflow-ai/cmuxterm-hq/pull/52822"),
    );
    assert_eq!(
        links(&mut store, "coord", text),
        pairs(&[
            ("#52790", "manaflow-ai/cmuxterm-hq#52790"),
            ("#52509", "manaflow-ai/cmuxterm-hq#52509"),
            ("#52867", "manaflow-ai/cmuxterm-hq#52867"),
            ("#52822", "manaflow-ai/cmuxterm-hq#52822"),
            // #52773 and #52290: named nowhere, so text; a list carries only a repository it wrote.
        ])
    );
}

#[test]
fn the_folder_stands_only_while_the_chat_named_no_other_repository() {
    let mut store = seen(&[CMUX, HQ]);
    store.set_folder("c", Some(LW));
    assert_eq!(links(&mut store, "c", "#5"), pairs(&[("#5", "teamleaderleo/leo-workspace#5")]));
    // A lane's command named cmux: a bare number the chat never named could be either.
    store.observe(Some("c"), &utf16("gh pr list -R manaflow-ai/cmux"));
    assert_eq!(links(&mut store, "c", "#5"), pairs(&[]));
    store.observe(Some("c"), &utf16("https://github.com/teamleaderleo/leo-workspace/pull/5"));
    assert_eq!(links(&mut store, "c", "#5"), pairs(&[("#5", "teamleaderleo/leo-workspace#5")]));
}

#[test]
fn a_later_turn_never_changes_an_earlier_ones_link() {
    let mut store = seen(&[CMUX]);
    store.set_folder("c", Some(LW));
    store.observe_at(Some("c"), &utf16("o/a#5"), 1);
    store.observe_at(Some("c"), &utf16("o/b#5 and https://github.com/o/c"), 4);
    assert_eq!(store.resolve_upto("c", 5, 0).map(|id| store.repo(id)), Some(LW));
    assert_eq!(store.resolve_upto("c", 5, 2).map(|id| store.repo(id)), Some("o/a"));
    assert_eq!(store.resolve_upto("c", 5, 9).map(|id| store.repo(id)), Some("o/b"));
    assert_eq!(store.resolve_upto("c", 6, 2), None, "o/a named before: the folder is no likelier");
    store.forget_chat("c");
    assert_eq!(store.resolve_upto("c", 5, 9).map(|id| store.repo(id)), Some(LW));
}

#[test]
fn a_message_is_read_in_its_own_order() {
    let mut store = seen(&[CMUX]);
    store.observe(
        Some("c"),
        &utf16("Previously o/a#5; corrected: https://github.com/o/b/pull/5; merged #5."),
    );
    assert_eq!(store.resolve("c", 5).map(|id| store.repo(id)), Some("o/b"));
}

#[test]
fn a_number_shorter_than_the_folders_named_ones_is_text() {
    let mut store = seen(&[CMUX]);
    store.set_folder("c", Some(CMUX));
    store.observe(Some("c"), &utf16("Land https://github.com/manaflow-ai/cmux/pull/27262"));
    assert_eq!(
        links(&mut store, "c", "#1 / #2 and #27263"),
        pairs(&[("#27263", "manaflow-ai/cmux#27263")])
    );
}

#[test]
fn prose_and_unknown_names_are_not_references() {
    let mut store = seen(&[CMUX]);
    store.set_folder("c", Some(CMUX));
    assert_eq!(
        links(
            &mut store,
            "c",
            "PR #12, dev-notes #19225, e.g. #3, x.com/#4, &#123; foo#5 and/or #6 F#7 #012"
        ),
        pairs(&[
            ("#12", "manaflow-ai/cmux#12"),
            ("#3", "manaflow-ai/cmux#3"),
            ("#6", "manaflow-ai/cmux#6")
        ])
    );
    // `owner/repo#N` names its repository even unseen.
    assert_eq!(
        links(&mut store, "c", "see acme/widgets#9"),
        pairs(&[("acme/widgets#9", "acme/widgets#9")])
    );
}

#[test]
fn a_name_two_repositories_share_names_neither() {
    let mut store = seen(&["a/tools", "b/tools", "a/web-ci", "b/cmux-ci"]);
    store.set_folder("c", Some("z/other"));
    assert_eq!(
        links(&mut store, "c", "tools#3 and ci#4 and web-ci#5, tools #6"),
        pairs(&[("web-ci#5", "a/web-ci#5")])
    );
}

#[test]
fn a_fork_a_reply_names_never_takes_this_machines_names() {
    let mut store = Store::new();
    store.add_home_repo(CMUX);
    store.observe(Some("c"), &utf16("forked as someone/cmux#1, see https://github.com/other/cmux"));
    assert_eq!(links(&mut store, "c", "cmux#5"), pairs(&[("cmux#5", "manaflow-ai/cmux#5")]));
}

#[test]
fn saved_store_round_trips() {
    let mut store = seen(&[CMUX, HQ]);
    store.observe(None, &utf16("hq#5 cmux#6"));
    let saved = store.export();
    let mut again = Store::new();
    again.import(&saved);
    assert_eq!(again.export(), saved);
    assert_eq!(links(&mut again, "c", "hq#1"), pairs(&[("hq#1", "manaflow-ai/cmuxterm-hq#1")]));
}

#[test]
fn sentence_carryover_requires_conjoined_list_and_similar_magnitude() {
    let mut store = seen(&[CMUX, INFRA]);
    // Prose or punctuation breaks list carryover: #1, #2, #3 stay text with no folder.
    assert_eq!(
        links(&mut store, "c", "PR cmux#87149: Fix #1 and #2"),
        pairs(&[("cmux#87149", "manaflow-ai/cmux#87149")]),
    );
    assert_eq!(
        links(&mut store, "c", "Landed cmux#87149 (all 7 helpers: #2 cgroup-freeze, #3 home/exec)"),
        pairs(&[("cmux#87149", "manaflow-ai/cmux#87149")]),
    );
    assert_eq!(
        links(&mut store, "c", "Updated manaflow-ai/cmux#87149 — option #1 is ready"),
        pairs(&[("manaflow-ai/cmux#87149", "manaflow-ai/cmux#87149")]),
    );
    // Even directly comma-separated, a huge drop in magnitude blocks carryover.
    assert_eq!(
        links(&mut store, "c", "cmux#87149, #1, #2"),
        pairs(&[("cmux#87149", "manaflow-ai/cmux#87149")]),
    );
    // High-water mark prevents telescoping down through intermediate numbers.
    assert_eq!(
        links(&mut store, "c", "cmux#1000, #100, #10, #1"),
        pairs(&[("cmux#1000", "manaflow-ai/cmux#1000"), ("#100", "manaflow-ai/cmux#100")]),
    );
    // Legitimate conjoined PR lists still carry across separators and power-of-10 boundaries.
    assert_eq!(
        links(&mut store, "c", "cmux#78652, #78659, and #78660"),
        pairs(&[
            ("cmux#78652", "manaflow-ai/cmux#78652"),
            ("#78659", "manaflow-ai/cmux#78659"),
            ("#78660", "manaflow-ai/cmux#78660"),
        ]),
    );
    assert_eq!(
        links(&mut store, "c", "cmux#1000 and #999"),
        pairs(&[("cmux#1000", "manaflow-ai/cmux#1000"), ("#999", "manaflow-ai/cmux#999")]),
    );
    assert_eq!(
        links(&mut store, "c", "acme/tiny#1 and #2"),
        pairs(&[("acme/tiny#1", "acme/tiny#1"), ("#2", "acme/tiny#2")]),
    );
}

#[test]
fn bare_small_numbers_stay_text_in_fresh_chat_of_large_repo_and_persist_across_export() {
    let mut store = seen(&[CMUX]);
    store.observe(Some("other"), &utf16("Merged manaflow-ai/cmux#87149"));
    assert!(!store.in_repo_range_name(CMUX, 1));
    assert!(!store.in_repo_range_name(CMUX, 2));
    assert!(store.in_repo_range_name(CMUX, 87150));

    // A brand-new chat in the same folder has not named any PR yet: #1/#2 stay text, #87150 links.
    store.set_folder("fresh", Some(CMUX));
    assert_eq!(
        links(&mut store, "fresh", "Compare #1 and #2; #87150 is ready."),
        pairs(&[("#87150", "manaflow-ai/cmux#87150")]),
    );
    // Explicit naming in the chat still binds #1 for this chat.
    store.observe(Some("fresh"), &utf16("Check cmux#1"));
    assert_eq!(
        links(&mut store, "fresh", "Checking #1 and #2"),
        pairs(&[("#1", "manaflow-ai/cmux#1")])
    );

    // Round-trip via export/import preserves the observed PR scale.
    let saved = store.export();
    let mut restored = Store::new();
    restored.import(&saved);
    restored.set_folder("after-reload", Some(CMUX));
    assert_eq!(
        links(&mut restored, "after-reload", "Option #1 and #2, plus #87150"),
        pairs(&[("#87150", "manaflow-ai/cmux#87150")]),
    );
}

#[test]
fn bare_small_numbers_stay_text_with_no_folder_repo() {
    let mut store = seen(&[CMUX]);
    store.observe(Some("scratch"), &utf16("Landed cmux#87149"));
    assert_eq!(
        links(&mut store, "scratch", "Option #1 and #2, then #87149."),
        pairs(&[("#87149", "manaflow-ai/cmux#87149")]),
    );
    assert_eq!(links(&mut store, "empty", "#1 and #2"), pairs(&[]));
}

#[test]
fn spans_are_utf16_offsets() {
    let mut store = seen(&[HQ]);
    let text = "日本 😀 hq#7";
    let units = utf16(text);
    let link = store.link(Some("c"), &units).remove(0);
    assert_eq!(String::from_utf16_lossy(&units[link.start..link.end]), "hq#7");
}

/// Constant cost per token: a 6,000-row chat's replies are read and linked in well under a frame
/// per row (`cargo test --release -- --ignored --nocapture` prints the numbers).
#[test]
#[ignore = "timing; run by hand for the PR's numbers"]
fn long_chat_cost() {
    let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
    let reply = "Stuck: cmux#78652 (open, approved, all checks green), cmux#78659, and cmux-infra #3580 and #3095. \
                 Other PRs cover the rest: #52790, #52509, #52867 and hq#52828, see https://github.com/manaflow-ai/cmuxterm-hq/pull/52790. ";
    let rows: Vec<Vec<u16>> =
        (0..6_000).map(|at| utf16(&format!("{reply} row {at} #{}", at + 1))).collect();
    let started = std::time::Instant::now();
    for row in &rows {
        store.observe(Some("long"), row);
    }
    let observed = started.elapsed();
    let started = std::time::Instant::now();
    let mut count = 0;
    for row in &rows {
        count += store.link(Some("long"), row).len();
    }
    let linked = started.elapsed();
    println!(
        "6000 rows ({} bytes each): observe {observed:?} ({:?}/row), link {linked:?} ({:?}/row), {count} links",
        rows[0].len() * 2,
        observed / 6000,
        linked / 6000
    );
}

/// Multi-workload release benchmark with deterministic checksums (run with
/// `cargo test --release -p cmux-github-refs --test screenshots perf_suite -- --ignored --nocapture`).
#[test]
#[ignore = "timing; run by hand for BEFORE/AFTER perf measurements"]
fn perf_suite() {
    use std::hint::black_box;
    use std::time::Instant;

    // 1) Mixed chat + CLI tool output with markdown `---`, CLI `--flags`, `-R`, URLs, and `#N`.
    let mixed_rows: Vec<Vec<u16>> = (0..1_500)
        .map(|i| {
            utf16(&format!(
                "---\n### Step {i}: check PR status\n\
                 $ gh pr list -R manaflow-ai/cmux --state open --limit 50 --json number,title\n\
                 Stuck: cmux#78652 (open, approved, all checks green), cmux#78659, and cmux-infra #3580 and #3095.\n\
                 Other PRs: #52790, #52509, PR #12, ISSUE #99, hq#52828, see https://github.com/manaflow-ai/cmuxterm-hq/pull/52790.\n\
                 Also ran: cargo test --release -- --nocapture && git diff --stat -- cmux-tui/crates/cmux-github-refs/src/lib.rs\n\
                 Row marker: #{}\n",
                10_000 + i
            ))
        })
        .collect();

    // 2) Long plain build/CLI log with `---` and `--flags` and NO GitHub references.
    let log_chunk = "2026-12-25T17:00:00Z INFO compiling crate --edition=2024 --opt-level=z --cfg feature=\"std\" \
                     --- target/release/deps/libexample.rlib (ok, 42ms) --- checking lints --deny warnings\n";
    let mut big_log = String::with_capacity(log_chunk.len() * 24);
    for _ in 0..24 {
        big_log.push_str(log_chunk);
    }
    let log_rows: Vec<Vec<u16>> = (0..600).map(|_| utf16(&big_log)).collect();

    // 3) Dense reference replies with mixed-case prose prefixes (`PR #12`, `CMUX#78652`, `Issue #44`).
    let dense_rows: Vec<Vec<u16>> = (0..3_000)
        .map(|i| {
            utf16(&format!(
                "PR #12 and Issue #44: Landed CMUX#78652, cmux#78659, and CMUX-INFRA #3580 and #3095. \
                 Check HQ#52828, cmux-ci#899, leo-workspace#7, acme/widgets#9, e.g. #3, and/or #6, row #{}.",
                20_000 + i
            ))
        })
        .collect();

    // 4) Long plain prose / code blocks with zero `#` characters.
    let prose_chunk = "The daemon keeps each workspace layout and terminal projection synchronized across devices \
                       using deterministic state snapshots, incremental deltas, and bounded reconnect windows. ";
    let mut big_prose = String::with_capacity(prose_chunk.len() * 24);
    for _ in 0..24 {
        big_prose.push_str(prose_chunk);
    }
    let prose_rows: Vec<Vec<u16>> = (0..800).map(|_| utf16(&big_prose)).collect();

    fn run_bench(name: &str, mut f: impl FnMut() -> u64) {
        const RUNS: usize = 7;
        let mut times_us = Vec::with_capacity(RUNS);
        let mut checksum = 0u64;
        for run in 0..RUNS {
            let t0 = Instant::now();
            let c = black_box(f());
            let dt = t0.elapsed().as_micros() as u64;
            if run == 0 {
                checksum = c;
            } else {
                assert_eq!(c, checksum, "{name}: nondeterministic checksum");
            }
            times_us.push(dt);
        }
        times_us.sort_unstable();
        let median = times_us[RUNS / 2];
        let min = times_us[0];
        println!(
            "BENCH {name:28} median={median:8} us  min={min:8} us  checksum={checksum:#018x}  all={times_us:?}"
        );
    }

    run_bench("observe_mixed_cli_1500", || {
        let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
        let cid = store.chat_id("bench");
        store.set_folder_id(cid, Some(CMUX));
        for (i, row) in mixed_rows.iter().enumerate() {
            store.observe_in(Some(cid), black_box(row), i as u32);
        }
        let mut h = u64::from(store.chat_version(cid)) ^ (store.repo_count() as u64);
        for n in [78652u64, 52790, 3580, 10_500, 12] {
            h = h.wrapping_mul(0x9e37_79b9_7f4a_7c15)
                ^ u64::from(store.resolve_in(cid, n, u32::MAX).unwrap_or(u32::MAX));
        }
        h
    });

    run_bench("observe_plain_log_600", || {
        let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
        let cid = store.chat_id("log");
        for (i, row) in log_rows.iter().enumerate() {
            store.observe_in(Some(cid), black_box(row), i as u32);
        }
        u64::from(store.chat_version(cid)) ^ (store.repo_count() as u64)
    });

    run_bench("scan_text_dense_3000", || {
        let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
        let mut h = 0u64;
        for row in &dense_rows {
            for link in store.scan_text(black_box(row)) {
                h = h.wrapping_mul(0x517c_c1b7_2722_0a95)
                    ^ (link.start as u64)
                    ^ ((link.end as u64) << 16)
                    ^ (link.number << 24)
                    ^ (u64::from(link.bare) << 56)
                    ^ u64::from(link.repo.unwrap_or(u32::MAX));
            }
        }
        h
    });

    run_bench("scan_text_plain_800", || {
        let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
        let mut total = 0u64;
        for row in &prose_rows {
            total += store.scan_text(black_box(row)).len() as u64;
        }
        total
    });

    run_bench("resolve_and_export", || {
        let mut store = seen(&[CMUX, HQ, INFRA, CI, LW]);
        let cid = store.chat_id("res");
        store.set_folder_id(cid, Some(CMUX));
        for k in 0..40u32 {
            let repo = format!("org-{k}/repo-{k}");
            if let Some(id) = store.add_repo(&repo) {
                store.remember(Some("res"), id, u64::from(k) * 100 + 50);
            }
        }
        let mut h = 0u64;
        for q in 0..50_000u64 {
            let r = store.resolve_in(cid, black_box(q % 5000), black_box(u32::MAX));
            h = h.wrapping_mul(0x9e37_79b9_7f4a_7c15) ^ u64::from(r.unwrap_or(u32::MAX));
        }
        for _ in 0..200 {
            let exported = store.export();
            h ^= exported.len() as u64;
        }
        h
    });
}

#[test]
fn swar_alignment_and_multi_trigger_chunks() {
    for pad in 0..16usize {
        let prefix = "x".repeat(pad);
        let mut store = seen(&[CMUX, HQ, INFRA]);
        let msg = format!(
            "{prefix}gh pr view -R manaflow-ai/cmux-ci --repo=org/alpha \
             https://GITHUB.COM/org/beta/pull/77 and cmux#42, #43, hq#9, beta#77"
        );
        let units = utf16(&msg);
        store.observe(Some("c"), &units);
        assert_eq!(store.resolve("c", 77).map(|id| store.repo(id)), Some("org/beta"));
        assert_eq!(store.resolve("c", 42).map(|id| store.repo(id)), Some(CMUX));
        assert!(store.alias("alpha").is_some(), "pad={pad}: --repo=org/alpha registered");
        assert!(store.alias("cmux-ci").is_some(), "pad={pad}: -R manaflow-ai/cmux-ci registered");
        let got = links(&mut store, "c", &msg);
        assert_eq!(
            got,
            pairs(&[
                ("cmux#42", "manaflow-ai/cmux#42"),
                ("#43", "manaflow-ai/cmux#43"),
                ("hq#9", "manaflow-ai/cmuxterm-hq#9"),
                ("beta#77", "org/beta#77"),
            ]),
            "pad={pad}"
        );
    }
}

#[test]
fn repo_flags_and_github_address_edge_cases() {
    let mut store = Store::new();
    // `-R` consumes `--repo` as its argument, so `a/b` is NOT bound.
    store.observe(Some("c"), &utf16("-R --repo a/b foo-R c/d -Re/f --repoX g/h"));
    assert_eq!(store.repo_count(), 0);

    // Empty `--repo=` does not consume the following `--repo`.
    store.observe(Some("c"), &utf16("--repo= --repo owner/first.git. -R\u{00a0}owner/second."));
    assert_eq!(store.alias("first").map(|id| store.repo(id)), Some("owner/first"));
    assert_eq!(store.alias("second").map(|id| store.repo(id)), Some("owner/second"));

    // Late URL in the same text registers short names before earlier `#N` in that text are bound.
    let mut late = Store::new();
    late.observe(
        Some("c"),
        &utf16("See hq#123 and https://github.com/manaflow-ai/cmuxterm-hq/pull/456"),
    );
    assert_eq!(late.resolve("c", 123).map(|id| late.repo(id)), Some(HQ));
    assert_eq!(late.resolve("c", 456).map(|id| late.repo(id)), Some(HQ));

    // Boundary checks on `github.com/` URLs: `agithub.com/` skips host and still sees second URL;
    // nested `github.com/a/b/github.com/c/d` consumes the whole path so `c/d` is not added.
    let mut urls = Store::new();
    urls.observe(
        Some("u"),
        &utf16("agithub.com/github.com/o/ok/issues/88 github.com/a/b/github.com/c/d"),
    );
    assert_eq!(urls.resolve("u", 88).map(|id| urls.repo(id)), Some("o/ok"));
    assert!(urls.alias("b").is_some());
    assert!(urls.alias("d").is_none());

    // All 29 github.com non-owner top-level paths are ignored.
    const NOT_OWNERS: &[&str] = &[
        "about",
        "apps",
        "codespaces",
        "collections",
        "contact",
        "customer-stories",
        "enterprise",
        "enterprises",
        "explore",
        "features",
        "issues",
        "join",
        "login",
        "logout",
        "marketplace",
        "new",
        "notifications",
        "orgs",
        "organizations",
        "pricing",
        "pulls",
        "search",
        "security",
        "settings",
        "site",
        "sponsors",
        "topics",
        "trending",
        "users",
    ];
    let mut non_owners = Store::new();
    for &seg in NOT_OWNERS {
        let upper = seg.to_ascii_uppercase();
        non_owners.observe(
            Some("n"),
            &utf16(&format!(
                "https://github.com/{seg}/repo/pull/1 https://github.com/{upper}/repo/pull/2"
            )),
        );
    }
    assert_eq!(non_owners.repo_count(), 0);

    // Unpaired UTF-16 surrogates around flags/URLs/refs never panic and keep exact matching.
    let mut raw: Vec<u16> = vec![0xD800, b' ' as u16];
    raw.extend(utf16("-R sur/repo "));
    raw.push(0xDFFF);
    raw.extend(utf16(" sur/repo#55"));
    let mut sur = Store::new();
    sur.observe(Some("s"), &raw);
    assert_eq!(sur.resolve("s", 55).map(|id| sur.repo(id)), Some("sur/repo"));
}

#[test]
fn alias_precedence_folder_switches_and_out_of_order_rows() {
    // Shared home_name blocks fallback to derived.
    let mut store = Store::new();
    store.add_home_repo("org1/tools");
    store.add_home_repo("org2/tools");
    store.add_repo("org3/my-tools");
    assert_eq!(store.alias("tools"), None);
    assert_eq!(links(&mut store, "c", "tools #7"), pairs(&[]));

    // Folder switching recomputes earliest_other accurately across out-of-order rows.
    let mut chat = Store::new();
    let a = chat.add_home_repo("o/alpha").unwrap();
    let b = chat.add_home_repo("o/beta").unwrap();
    chat.set_folder("c", Some("o/alpha"));
    chat.observe_at(Some("c"), &utf16("o/beta#10"), 8);
    chat.observe_at(Some("c"), &utf16("o/alpha#10"), 4);
    chat.observe_at(Some("c"), &utf16("o/alpha#10"), 4); // duplicate at same row
    chat.observe_at(Some("c"), &utf16("o/beta#10"), 4); // second repo at same row
    assert_eq!(chat.resolve_upto("c", 99, 3), Some(a));
    assert_eq!(chat.resolve_upto("c", 99, 4), None); // beta named at row 4
    assert_eq!(chat.resolve_upto("c", 10, 4), Some(b)); // beta came after alpha at row 4

    // Switching folder to beta makes alpha the "other" repo (first named at row 4).
    chat.set_folder("c", Some("o/beta"));
    assert_eq!(chat.resolve_upto("c", 99, 3), Some(b));
    assert_eq!(chat.resolve_upto("c", 99, 4), None);
}
