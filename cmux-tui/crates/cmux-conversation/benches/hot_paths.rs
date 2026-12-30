//! Release hot-path benchmark for `cmux-conversation`:
//! - `HomeChangeLog::observe` (steady 5,000 rows & 1-row change + `since`)
//! - `home_inbox` (2,000 conversations with mixed RFC 3339 timestamps & previews)
//! - `home_inbox_window` (top 50 of 2,000 conversations)
//! - `HomeOrder::new` + `digest` (2,000 heads)
//! - `search_conversations` (50 conversations x 100 messages, ASCII case-insensitive)
//! - `agent_sender` (`display_of`, `display_label`, `unlabelled`, `logged_delivery`)
//!
//! Prints deterministic checksums alongside min/median/mean timings (7 rounds each)
//! so BEFORE and AFTER runs prove bit-exact output equivalence.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::hint::black_box;
use std::time::Instant;

use cmux_conversation::agent_sender::{AgentSender, display_label, display_of, logged_delivery};
use cmux_conversation::{
    AgentClass, ConversationHead, HomeChangeLog, HomeDelta, HomeHead, HomeInboxInput, HomeKind,
    HomeListState, HomeOrder, HomeRow, HomeWindow, Message, OWNER_LOCAL, Part, Participant,
    ParticipantKind, PreviewWords, SearchInput, SearchSource, Summary, WorkStatus, home_inbox,
    home_inbox_window, search_conversations,
};

const ME: &str = "user_local";
const ROUNDS: usize = 7;

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        self.0 >> 16
    }

    fn below(&mut self, bound: u64) -> u64 {
        self.next() % bound.max(1)
    }
}

fn fnv1a_update(mut h: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

fn hash_str(h: u64, s: &str) -> u64 {
    let h = fnv1a_update(h, &(s.len() as u64).to_le_bytes());
    fnv1a_update(h, s.as_bytes())
}

fn hash_row(mut h: u64, row: &HomeRow) -> u64 {
    h = hash_str(h, &row.id);
    h = hash_str(h, row.owner);
    h = fnv1a_update(h, &[row.kind as u8]);
    h = hash_str(h, &row.name);
    h = fnv1a_update(h, &row.unread.to_le_bytes());
    h = hash_str(h, &row.activity_at);
    if let Some(p) = &row.preview {
        h = hash_str(h, p);
    }
    if let Some(a) = &row.last_author {
        h = hash_str(h, a);
    }
    if let Some(c) = &row.chief {
        h = hash_str(h, c);
    }
    h = fnv1a_update(h, &[u8::from(row.pinned), u8::from(row.marked_unread), u8::from(row.muted)]);
    if let Some(pos) = row.pin_position {
        h = fnv1a_update(h, &pos.to_le_bytes());
    }
    h
}

fn make_timestamp(rng: &mut Rng) -> String {
    let day = 1 + rng.below(28);
    let hour = rng.below(24);
    let min = rng.below(60);
    let sec = rng.below(60);
    match rng.below(4) {
        0 => format!("2026-12-{day:02}T{hour:02}:{min:02}:{sec:02}Z"),
        1 => format!("2026-12-{day:02}T{hour:02}:{min:02}:{sec:02}.{:03}Z", rng.below(1000)),
        2 => format!("2026-12-{day:02}T{hour:02}:{min:02}:{sec:02}.{:06}Z", rng.below(1_000_000)),
        _ => format!("2026-12-{day:02}T{hour:02}:{min:02}:{sec:02}.{}Z", rng.below(100)),
    }
}

fn make_home_rows(count: usize) -> Vec<HomeRow> {
    let mut rng = Rng(0x15c0_0001);
    (0..count)
        .map(|i| HomeRow {
            id: format!("conv_{i:05}"),
            owner: OWNER_LOCAL,
            kind: match i % 4 {
                0 => HomeKind::Chief,
                1 => HomeKind::Direct,
                2 => HomeKind::Channel,
                _ => HomeKind::Group,
            },
            name: format!("Conversation {i} — Ops & Engineering"),
            unread: (i % 17) as u64,
            activity_at: make_timestamp(&mut rng),
            preview: Some(format!(
                "Completed rollout step {i}: verified latency budget and zero regressions across nodes."
            )),
            last_author: Some(if i % 2 == 0 {
                ME.to_owned()
            } else {
                format!("agent_{}", i % 16)
            }),
            chief: (i % 4 == 0).then(|| format!("agent_{}", i % 16)),
            chief_state: None,
            pinned: i < 20,
            pin_position: (i < 20).then_some(i as u64),
            marked_unread: i % 31 == 0,
            muted: i % 19 == 0,
        })
        .collect()
}

fn make_summaries(count: usize) -> (Vec<Summary>, HomeInboxInput<'static>) {
    let mut rng = Rng(0x15c0_0002);
    let mut states = HashMap::new();
    let mut chief_names = BTreeMap::new();
    let mut typing = HashMap::new();
    let mut running = HashMap::new();
    let mut deleted_chiefs = BTreeSet::new();
    for a in 0..24 {
        chief_names.insert(format!("agent_{a}"), format!("Chief {a}"));
    }
    deleted_chiefs.insert("agent_23".to_owned());

    let summaries: Vec<Summary> = (0..count)
        .map(|i| {
            let id = format!("conv_{i:05}");
            let peer_count = match rng.below(5) {
                0..=2 => 1,
                3 => 2,
                _ => 4,
            };
            let mut participants = vec![Participant {
                id: ME.to_owned(),
                kind: ParticipantKind::Human,
                display_name: "Leo".to_owned(),
                agent_class: None,
                acp_session: None,
                person: None,
            }];
            for p in 0..peer_count {
                let agent_id = (i + p) % 40;
                let is_agent = agent_id < 28;
                participants.push(Participant {
                    id: if is_agent {
                        format!("agent_{agent_id}")
                    } else {
                        format!("user_{agent_id}")
                    },
                    kind: if is_agent { ParticipantKind::Agent } else { ParticipantKind::Human },
                    display_name: if is_agent {
                        format!("Agent {agent_id}")
                    } else {
                        format!("Teammate {agent_id}")
                    },
                    agent_class: is_agent.then_some(if agent_id < 16 {
                        AgentClass::Mux
                    } else {
                        AgentClass::Agent
                    }),
                    acp_session: None,
                    person: None,
                });
            }
            let title = if rng.below(3) == 0 {
                format!("Channel #{i} Architecture")
            } else {
                String::new()
            };
            let created_at = make_timestamp(&mut rng);
            let updated_at = make_timestamp(&mut rng);
            let last_seq = 1 + rng.below(200);
            let author = if rng.below(2) == 0 {
                ME.to_owned()
            } else {
                participants.get(1).map_or_else(|| ME.to_owned(), |p| p.id.clone())
            };
            let last_message = Some(Message {
                id: format!("msg_{i:05}_{last_seq}"),
                conversation: id.clone(),
                seq: last_seq,
                client_msg_id: format!("cid_{i}_{last_seq}"),
                author: author.clone(),
                parts: if i % 5 == 0 {
                    vec![
                        Part::Text {
                            text: format!(
                                "Updated **pipeline** status for batch `{i}` — see [report](https://example.com/{i}) for details."
                            ),
                            runs: None,
                        },
                        Part::Work {
                            session: format!("sess_{i}"),
                            host: None,
                            status: WorkStatus::Done,
                            preview: None,
                        },
                    ]
                } else {
                    vec![Part::Text {
                        text: format!(
                            "Quick update on conversation {i}: finished syncing branch and verifying benchmarks."
                        ),
                        runs: None,
                    }]
                },
                reply_to: None,
                answers: Vec::new(),
                answers_pending: Vec::new(),
                thread_root: None,
                thread: None,
                created_at: make_timestamp(&mut rng),
                edited_at: None,
                retracted_at: None,
                reactions: Vec::new(),
                origin: None,
            });
            let mut read_cursors = BTreeMap::new();
            read_cursors.insert(ME.to_owned(), last_seq.saturating_sub(rng.below(5)));
            if i % 40 == 0 {
                states.insert(
                    id.clone(),
                    HomeListState {
                        pinned: true,
                        pin_position: Some((i / 40) as u64),
                        marked_unread: false,
                    },
                );
            }
            if i % 97 == 0 {
                typing.insert(id.clone(), vec![author]);
            }
            if i % 113 == 0 {
                running.insert(id.clone(), vec![format!("agent_{}", i % 16)]);
            }
            Summary {
                id,
                owner: OWNER_LOCAL.to_owned(),
                title,
                participants,
                last_seq,
                rev: 1,
                created_at,
                updated_at,
                last_message,
                read_cursors,
            }
        })
        .collect();

    let input = HomeInboxInput {
        me: ME,
        states,
        chief_names,
        typing,
        running,
        deleted_chiefs,
        preview_words: PreviewWords::default(),
    };
    (summaries, input)
}

fn make_search_sources(convs: usize, msgs_per_conv: usize) -> Vec<SearchSource> {
    let mut rng = Rng(0x15c0_0003);
    let phrases = [
        "Deploying the updated scheduler across all worker pools with bounded queue depth and telemetry hooks.",
        "Checked the nightly build graph and confirmed incremental link time dropped below four seconds.",
        "Investigated memory watermark during streaming transcript scrollback and verified steady RSS.",
        "Refactored the connection handshake state machine to avoid redundant lock acquisition on hot ticks.",
        "Reviewed pull request comments and added edge-case coverage for malformed timestamps and empty titles.",
        "Synchronized local cache entries with remote snapshots while preserving deterministic ordering.",
    ];
    (0..convs)
        .map(|c| {
            let conv_id = format!("conv_s_{c:03}");
            let head = ConversationHead {
                id: conv_id.clone(),
                title: format!("Engineering Thread {c}"),
                participants: vec![
                    Participant {
                        id: ME.to_owned(),
                        kind: ParticipantKind::Human,
                        display_name: "Leo".to_owned(),
                        agent_class: None,
                        acp_session: None,
                        person: None,
                    },
                    Participant {
                        id: format!("agent_{c}"),
                        kind: ParticipantKind::Agent,
                        display_name: format!("Agent {c}"),
                        agent_class: Some(AgentClass::Agent),
                        acp_session: None,
                        person: None,
                    },
                ],
                last_seq: msgs_per_conv as u64,
                rev: msgs_per_conv as u64,
                created_at: "2026-12-01T00:00:00.000Z".to_owned(),
                updated_at: "2026-12-25T00:00:00.000Z".to_owned(),
                read_cursors: BTreeMap::new(),
                agent_text_streak: 0,
                last_agent_text_at: None,
                thread_agent_streaks: BTreeMap::new(),
            };
            let messages = (1..=msgs_per_conv)
                .map(|seq| {
                    let p1 =
                        phrases.get((rng.next() as usize) % phrases.len()).copied().unwrap_or("");
                    let p2 =
                        phrases.get((rng.next() as usize) % phrases.len()).copied().unwrap_or("");
                    let body = if (c * msgs_per_conv + seq).is_multiple_of(137) {
                        format!(
                            "{p1} Highlighted QUORUM-CHECKPOINT-{c}-{seq} for release audit. {p2}"
                        )
                    } else {
                        format!("{p1} {p2}")
                    };
                    Message {
                        id: format!("m_{c}_{seq}"),
                        conversation: conv_id.clone(),
                        seq: seq as u64,
                        client_msg_id: format!("cm_{c}_{seq}"),
                        author: if seq % 2 == 0 { ME.to_owned() } else { format!("agent_{c}") },
                        parts: vec![Part::Text { text: body, runs: None }],
                        reply_to: None,
                        answers: Vec::new(),
                        answers_pending: Vec::new(),
                        thread_root: None,
                        thread: None,
                        created_at: make_timestamp(&mut rng),
                        edited_at: None,
                        retracted_at: None,
                        reactions: Vec::new(),
                        origin: None,
                    }
                })
                .collect();
            SearchSource { head, messages }
        })
        .collect()
}

fn bench<F: FnMut() -> u64>(name: &str, iters_per_round: usize, mut f: F) {
    let expected = black_box(f());
    let mut per_op_ns = Vec::with_capacity(ROUNDS);
    for _ in 0..ROUNDS {
        let start = Instant::now();
        let mut acc = 0u64;
        for _ in 0..iters_per_round {
            acc ^= black_box(f());
        }
        let elapsed = start.elapsed().as_nanos();
        black_box(acc);
        per_op_ns.push(elapsed / (iters_per_round as u128));
    }
    let checksum = f();
    assert_eq!(checksum, expected, "{name}: nondeterministic checksum");
    per_op_ns.sort_unstable();
    let min_us = per_op_ns.first().copied().unwrap_or(0) as f64 / 1_000.0;
    let med_us = per_op_ns.get(ROUNDS / 2).copied().unwrap_or(0) as f64 / 1_000.0;
    let mean_us = (per_op_ns.iter().sum::<u128>() as f64 / ROUNDS as f64) / 1_000.0;
    println!(
        "{name:<40} min={min_us:9.2} us  median={med_us:9.2} us  mean={mean_us:9.2} us  checksum={checksum:016x}"
    );
}

fn main() {
    let rows_5000 = make_home_rows(5_000);
    let mut steady_log = HomeChangeLog::new(1_000);
    steady_log.observe(&rows_5000);

    bench("home_changelog_observe_steady_5000", 10, || {
        steady_log.observe(black_box(&rows_5000));
        steady_log.revision()
    });

    let mut mut_rows = rows_5000.clone();
    let mut change_log = HomeChangeLog::new(1_000);
    change_log.observe(&mut_rows);
    let mut toggle = 0u64;
    bench("home_changelog_observe_1change_5000", 10, || {
        toggle = toggle.wrapping_add(1);
        if let Some(row) = mut_rows.get_mut(4_321) {
            row.unread = toggle;
        }
        let before = change_log.revision();
        change_log.observe(black_box(&mut_rows));
        match change_log.since(before) {
            HomeDelta::Since { changed, removed } => {
                let mut h = 0xcbf2_9ce4_8422_2325u64;
                for id in &changed {
                    h = hash_str(h, id);
                }
                for id in &removed {
                    h = hash_str(h, id);
                }
                h
            }
            HomeDelta::Full => 0,
        }
    });

    let (summaries_2000, inbox_input) = make_summaries(2_000);
    bench("home_inbox_2000", 5, || {
        let rows = home_inbox(black_box(&summaries_2000), black_box(&inbox_input));
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for row in &rows {
            h = hash_row(h, row);
        }
        h
    });

    let range_50 = HomeWindow::Range { offset: 0, limit: 50 };
    bench("home_inbox_window_top50_of_2000", 15, || {
        let (rows, total) =
            home_inbox_window(black_box(&summaries_2000), black_box(&inbox_input), &range_50);
        let mut h = fnv1a_update(0xcbf2_9ce4_8422_2325u64, &(total as u64).to_le_bytes());
        for (idx, row) in &rows {
            h = fnv1a_update(h, &(*idx as u64).to_le_bytes());
            h = hash_row(h, row);
        }
        h
    });

    let heads_2000: Vec<HomeHead<'_>> = summaries_2000.iter().map(HomeHead::of).collect();
    bench("home_order_new_digest_2000", 15, || {
        let order = HomeOrder::new(black_box(&heads_2000), black_box(&inbox_input));
        let digest = order.digest();
        hash_str(order.total() as u64, &digest)
    });

    let search_sources = make_search_sources(50, 100);
    let search_input = SearchInput { query: "quorum-checkpoint".to_owned(), limit: 20 };
    bench("search_conversations_5000_msgs", 10, || {
        let hits = search_conversations(ME, black_box(&search_input), black_box(&search_sources))
            .unwrap_or_default();
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for hit in &hits {
            h = hash_str(h, &hit.conversation);
            h = fnv1a_update(h, &hit.seq.to_le_bytes());
            h = hash_str(h, &hit.snippet);
        }
        h
    });

    let sender = AgentSender::new("chief_ops", Some("result"), Some("release"))
        .map(|s| s.with_display("Review Bot", Some("Release Lead")));
    let samples: Vec<String> = (0..2_000)
        .map(|i| {
            if i % 3 == 0 {
                format!("[from Review Bot › Release Lead] Completed verification batch {i}")
            } else if i % 3 == 1 {
                format!("Review   Bot  [v{i}]  >  Release\tLead   {i}")
            } else {
                format!("[replying to msg_{i}]\n[from Review Bot › Release Lead] All checks green")
            }
        })
        .collect();
    bench("agent_sender_labels_2000", 10, || {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for s in &samples {
            if let Some((app, persona)) = display_of(black_box(s)) {
                h = hash_str(h, &app);
                if let Some(p) = &persona {
                    h = hash_str(h, p);
                }
                if let Some(lbl) = display_label(&app, persona.as_deref()) {
                    h = hash_str(h, &lbl);
                }
            }
            if let Some(sender) = &sender {
                h = hash_str(h, sender.unlabelled(black_box(s)));
            }
            h = fnv1a_update(h, &[u8::from(logged_delivery(black_box(s), false))]);
        }
        h
    });
}
