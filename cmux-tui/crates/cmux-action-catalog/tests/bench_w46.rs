//! Temporary Wave 46 interleaved 7-round release A/B benchmark (removed before push).

use std::hint::black_box;
use std::time::Instant;

use cmux_action_catalog::deep_link::url::Components;
use cmux_action_catalog::deep_link::{
    AgentCandidate, agent_reference, agent_tabs, agent_web, artifact_link, is_build_scheme,
    opens_agent_chat, read, settings_path,
};
use cmux_action_catalog::when_clause::{ContextValue, ParseError, WhenClause, parse, text};

fn median_ms(mut samples: Vec<f64>) -> f64 {
    samples.sort_by(|a, b| a.total_cmp(b));
    samples.get(samples.len() / 2).copied().unwrap_or(0.0)
}

fn bench_ab<T: PartialEq + std::fmt::Debug>(
    name: &str,
    rounds: usize,
    mut baseline: impl FnMut() -> T,
    mut optimized: impl FnMut() -> T,
) {
    let b0 = baseline();
    let o0 = optimized();
    assert_eq!(b0, o0, "{name}: parity mismatch");
    let mut base_ms = Vec::with_capacity(rounds);
    let mut opt_ms = Vec::with_capacity(rounds);
    for r in 0..rounds {
        if r % 2 == 0 {
            let t = Instant::now();
            let b = black_box(baseline());
            base_ms.push(t.elapsed().as_secs_f64() * 1000.0);
            let t = Instant::now();
            let o = black_box(optimized());
            opt_ms.push(t.elapsed().as_secs_f64() * 1000.0);
            assert_eq!(b, o, "{name}: round {r} parity mismatch");
        } else {
            let t = Instant::now();
            let o = black_box(optimized());
            opt_ms.push(t.elapsed().as_secs_f64() * 1000.0);
            let t = Instant::now();
            let b = black_box(baseline());
            base_ms.push(t.elapsed().as_secs_f64() * 1000.0);
            assert_eq!(b, o, "{name}: round {r} parity mismatch");
        }
    }
    let bm = median_ms(base_ms);
    let om = median_ms(opt_ms);
    let speedup = bm / om.max(1e-9);
    let pct = (1.0 - om / bm.max(1e-9)) * 100.0;
    println!(
        "BENCH {name}: base={bm:.3} ms  opt={om:.3} ms  speedup={speedup:.2}x ({pct:+.1}%)  parity=OK"
    );
}

fn legacy_when_text(clause: &WhenClause) -> String {
    fn operand(c: &WhenClause) -> String {
        match c {
            WhenClause::Constant(_) | WhenClause::Has(_) => legacy_when_text(c),
            WhenClause::Not(inner) if !matches!(inner.as_ref(), WhenClause::IsIn(..)) => {
                legacy_when_text(c)
            }
            _ => format!("({})", legacy_when_text(c)),
        }
    }
    fn quoted(s: &str) -> String {
        if s.contains('\'') { format!("\"{s}\"") } else { format!("'{s}'") }
    }
    fn value_text(v: &ContextValue) -> String {
        match v {
            ContextValue::Bool(f) => f.to_string(),
            ContextValue::Number(n) => {
                if n.round() == *n && n.abs() < 1e15 {
                    format!("{}", *n as i64)
                } else {
                    cmux_action_catalog::when_clause::swift_double(*n)
                }
            }
            ContextValue::Strings(list) => quoted(&list.join(",")),
            ContextValue::String(s) => {
                let bare = !s.is_empty()
                    && s.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
                    && s != "true"
                    && s != "false"
                    && s.parse::<f64>().is_err();
                if bare { s.clone() } else { quoted(s) }
            }
        }
    }
    match clause {
        WhenClause::Constant(v) => v.to_string(),
        WhenClause::Has(k) => k.clone(),
        WhenClause::Not(inner) => match inner.as_ref() {
            WhenClause::IsIn(k, l) => format!("{k} not in {l}"),
            inner => format!("!{}", operand(inner)),
        },
        WhenClause::And(clauses) => clauses
            .iter()
            .map(|c| match c {
                WhenClause::Or(_) => format!("({})", legacy_when_text(c)),
                _ => legacy_when_text(c),
            })
            .collect::<Vec<_>>()
            .join(" && "),
        WhenClause::Or(clauses) => {
            clauses.iter().map(legacy_when_text).collect::<Vec<_>>().join(" || ")
        }
        WhenClause::Equals(k, v) => format!("{k} == {}", value_text(v)),
        WhenClause::NotEquals(k, v) => format!("{k} != {}", value_text(v)),
        WhenClause::Matches(k, p) => match p.strip_prefix("(?i)") {
            Some(body) => format!("{k} =~ /{body}/i"),
            None => format!("{k} =~ /{p}/"),
        },
        WhenClause::IsIn(k, l) => format!("{k} in {l}"),
    }
}

fn legacy_opens_agent_chat(url: &str, link_scheme: &str) -> bool {
    agent_reference(url, link_scheme).is_some()
        || read(url, link_scheme).is_some_and(|parsed| parsed.link.target.is_agent())
        || Components::parse(url)
            .lower_scheme()
            .filter(|s| is_build_scheme(s))
            .is_some_and(|s| read(url, &s).is_some_and(|parsed| parsed.link.target.is_agent()))
}

fn legacy_agent_tabs(
    harness: &str,
    session: &str,
    adopted: Option<&str>,
    terminals: &[AgentCandidate],
) -> Vec<String> {
    let known = |agent: Option<&str>| -> Option<String> {
        let a = agent?.to_lowercase();
        if a == "claude-code" {
            return Some("claude".to_owned());
        }
        ["claude", "codex", "opencode", "gemini", "muse"].contains(&a.as_str()).then_some(a)
    };
    let running: Vec<&AgentCandidate> =
        terminals.iter().filter(|t| t.session.as_deref() == Some(session)).collect();
    let mut tabs: Vec<String> = adopted.map(str::to_owned).into_iter().collect();
    tabs.extend(
        running
            .iter()
            .filter(|t| known(t.harness.as_deref()).as_deref() == Some(harness))
            .map(|t| t.tab.clone()),
    );
    tabs.extend(
        running.iter().filter(|t| known(t.harness.as_deref()).is_none()).map(|t| t.tab.clone()),
    );
    tabs
}

#[test]
fn wave46_ab_benchmarks() -> Result<(), ParseError> {
    let clauses = [
        parse(
            "terminalFocus && !findInputFocused && (editorTextFocus || sidebarFocused) && panelKind == 'terminal' && activeMode != 2",
        )?,
        parse("!(focusedPanel in hiddenPanels) && workspace.count == 3 && title =~ /build.*log/i")?,
        parse(
            "chatInputFocus && !modalOpen && (harness == claude || harness == codex || harness == gemini)",
        )?,
    ];
    bench_ab(
        "when_clause_text_50k",
        7,
        || {
            let mut acc = 0usize;
            for i in 0..50_000usize {
                if let Some(c) = clauses.get(i % clauses.len()) {
                    let s = legacy_when_text(c);
                    acc = acc.wrapping_add(s.len());
                }
            }
            acc
        },
        || {
            let mut acc = 0usize;
            for i in 0..50_000usize {
                if let Some(c) = clauses.get(i % clauses.len()) {
                    let s = text(c);
                    acc = acc.wrapping_add(s.len());
                }
            }
            acc
        },
    );

    let urls = [
        "cmux-nightly://agent/claude/sess-1234567890",
        "cmux://tab/tab_0123456789abcdef",
        "https://cmux.com/deeplink/agent?id=aid-0123456789abcdef0123",
        "https://example.com/some/unrelated/page?foo=bar",
    ];
    bench_ab(
        "deep_link_opens_agent_chat_50k",
        7,
        || {
            let mut count = 0usize;
            for i in 0..50_000usize {
                if let Some(&u) = urls.get(i & 3)
                    && legacy_opens_agent_chat(u, "cmux")
                {
                    count += 1;
                }
            }
            count
        },
        || {
            let mut count = 0usize;
            for i in 0..50_000usize {
                if let Some(&u) = urls.get(i & 3)
                    && opens_agent_chat(u, "cmux")
                {
                    count += 1;
                }
            }
            count
        },
    );

    let web_urls = [
        "https://cmux.com/deeplink/agent?harness=claude&session=sess-1234567890&host=mac-studio&name=Refactor%20PR&message=fix%20the%20build%20%26%20ship%20it",
        "https://www.cmux.com/en/deeplink/agent?harness=codex&session=sess_abcdef123456&message=hello%20world%20from%20cmux%20deep%20link",
    ];
    let legacy_agent_web = |url: &str| -> Option<usize> {
        let c = Components::parse(url);
        if c.lower_scheme().as_deref() != Some("https")
            || c.user.is_some()
            || c.password.is_some()
            || c.has_port
            || c.fragment.is_some()
        {
            return None;
        }
        let host = c.lower_host()?;
        if !["cmux.com", "www.cmux.com"].contains(&host.as_str()) {
            return None;
        }
        let segments = c.segments();
        let path = match segments.as_slice() {
            [locale, rest @ ..] if rest.len() == 2 && locale.len() == 2 => rest,
            all => all,
        };
        if path != ["deeplink", "agent"] {
            return None;
        }
        let query = c.query_items().unwrap_or_default();
        let named = |name: &str| query.iter().filter(|q| q.name == name).collect::<Vec<_>>();
        let harnesses = named("harness");
        let sessions = named("session");
        let [h] = harnesses.as_slice() else { return None };
        let [s] = sessions.as_slice() else { return None };
        let harness = h.value.as_deref()?;
        let session = s.value.as_deref()?;
        let encode = |text: &str| {
            let mut out = String::with_capacity(text.len());
            for b in text.bytes() {
                if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
                    out.push(b as char);
                } else {
                    out.push_str(&format!("%{b:02X}"));
                }
            }
            out
        };
        let encoded_path = format!("/{}/{}", encode(harness), encode(session));
        let encoded_query = query
            .iter()
            .filter(|q| matches!(q.name.as_str(), "host" | "name" | "message"))
            .map(|q| match &q.value {
                Some(v) => format!("{}={}", encode(&q.name), encode(v)),
                None => encode(&q.name),
            })
            .collect::<Vec<_>>()
            .join("&");
        let full = if encoded_query.is_empty() {
            format!("cmux://agent{encoded_path}")
        } else {
            format!("cmux://agent{encoded_path}?{encoded_query}")
        };
        let parsed = read(&full, "cmux")?;
        parsed.link.target.is_agent().then_some(parsed.link.message.as_ref().map_or(0, String::len))
    };
    bench_ab(
        "deep_link_agent_web_50k",
        7,
        || {
            let mut acc = 0usize;
            for i in 0..50_000usize {
                if let Some(&u) = web_urls.get(i & 1)
                    && let Some(n) = legacy_agent_web(u)
                {
                    acc = acc.wrapping_add(n);
                }
            }
            acc
        },
        || {
            let mut acc = 0usize;
            for i in 0..50_000usize {
                if let Some(&u) = web_urls.get(i & 1)
                    && let Some(link) = agent_web(u)
                {
                    acc = acc.wrapping_add(link.message.as_ref().map_or(0, String::len));
                }
            }
            acc
        },
    );

    let terminals: Vec<AgentCandidate> = (0..24)
        .map(|i| AgentCandidate {
            tab: format!("tab-{i}"),
            harness: match i % 4 {
                0 => Some("Claude-Code".into()),
                1 => Some("codex".into()),
                2 => None,
                _ => Some("unknown-tool".into()),
            },
            session: Some("sess-42".into()),
        })
        .collect();
    bench_ab(
        "deep_link_agent_tabs_50k",
        7,
        || {
            let mut acc = 0usize;
            for _ in 0..50_000usize {
                let t = legacy_agent_tabs("claude", "sess-42", Some("adopted-1"), &terminals);
                acc = acc.wrapping_add(t.len());
            }
            acc
        },
        || {
            let mut acc = 0usize;
            for _ in 0..50_000usize {
                let t = agent_tabs("claude", "sess-42", Some("adopted-1"), &terminals);
                acc = acc.wrapping_add(t.len());
            }
            acc
        },
    );

    // Smoke checks on remaining optimized helpers
    assert!(
        agent_web(
            "https://cmux.com/deeplink/agent?harness=claude&session=s1&message=hello%20world"
        )
        .is_some()
    );
    assert_eq!(
        artifact_link("CMUX-NIGHTLY://artifact/art_0123456789abcdef", "cmux").as_deref(),
        Some("art_0123456789abcdef")
    );
    assert_eq!(settings_path("CMUX://settings/models", "cmux").as_deref(), Some("/models"));
    Ok(())
}
