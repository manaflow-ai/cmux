use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::path::Path;
use std::sync::Arc;
use std::thread;

use cmux_chief::acp::AcpmuxEvent;
use optchat_host::{CompactPrompt, Config, Kind, OptChat, SystemClock};

use super::*;
use crate::acpmux::{AgentPort, SessionSpec, TurnSignal};
use crate::compactor::Slots;
use crate::paths::Paths;
use crate::trace::Trace;

const MODEL: &str = "morph-ultra/morph-dsv41flash";

pub(super) struct Catalog;

impl AgentPort for Catalog {
    fn harness_catalog(&self) -> Result<Value, String> {
        Ok(json!({"harnesses": {"opencode": {
            "family": "opencode", "argv": ["/bin/opencode", "acp"]
        }}}))
    }

    fn new_session(&self, _: &SessionSpec) -> Result<String, String> {
        panic!("a text node opened an agent session")
    }

    fn start_prompt(
        &self,
        _: &str,
        _: Vec<Value>,
        _: &str,
        _: std::sync::mpsc::Sender<TurnSignal>,
    ) -> Result<(), String> {
        unreachable!()
    }

    fn events(&self, _: &str, _: u64) -> Result<Vec<AcpmuxEvent>, String> {
        unreachable!()
    }

    fn end_session(&self, _: &str) -> Result<(), String> {
        unreachable!()
    }

    fn find(&self, _: &str) -> Result<Option<String>, String> {
        unreachable!()
    }
}

pub(super) fn response(text: &str) -> Value {
    json!({
        "choices": [{
            "finish_reason": "stop",
            "message": {"role": "assistant", "content": text, "reasoning_content": "private"}
        }],
        "usage": {
            "prompt_tokens": 2500, "completion_tokens": 195,
            "prompt_tokens_details": {"cached_tokens": 2048}
        }
    })
}

/// Record exactly what the HTTP client sent, with a fake credential and
/// no actual agent, provider, machine settings or user chat.
pub(super) fn server(
    home: &Path,
    route: &'static str,
    responses: Vec<(&'static str, Value)>,
) -> (Arc<AcpmuxCompactor>, thread::JoinHandle<Vec<Value>>) {
    server_for(home, "opencode", route, responses)
}

fn server_for(
    home: &Path,
    harness: &str,
    route: &'static str,
    responses: Vec<(&'static str, Value)>,
) -> (Arc<AcpmuxCompactor>, thread::JoinHandle<Vec<Value>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/v1", listener.local_addr().unwrap());
    let spec = crate::compactor::compactor_spec(
        &Paths::new(home),
        home,
        harness,
        Family::Other,
        Some(route),
    );
    let mut owner = AcpmuxCompactor::new(Arc::new(Catalog), spec, Slots::new(4))
        .with_trace(Trace::open(&home.join("trace"), true).unwrap());
    owner.morph = Some(
        Morph::configured(&owner, move |_, model, _| {
            assert_eq!(model, route);
            let options = json!({
                "baseURL": url, "apiKey": "test-credential", "headers": {"X-Purpose": "compaction"}
            });
            Ok(Some(serde_json::from_value(options).unwrap()))
        })
        .unwrap(),
    );
    let recorded = thread::spawn(move || {
        let mut requests = Vec::new();
        for (status, value) in responses {
            let (mut stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(&stream);
            let mut len = None;
            let mut headers = String::new();
            loop {
                let mut line = String::new();
                assert_ne!(reader.read_line(&mut line).unwrap(), 0);
                if line == "\r\n" {
                    break;
                }
                let line = line.to_ascii_lowercase();
                if let Some(n) = line.strip_prefix("content-length:") {
                    len = Some(n.trim().parse::<usize>().unwrap());
                }
                headers.push_str(&line);
            }
            assert!(headers.starts_with("post /v1/chat/completions "));
            assert!(headers.contains("authorization: bearer test-credential\r\n"));
            assert!(headers.contains("x-purpose: compaction\r\n"));
            let mut buf = vec![0; len.unwrap()];
            reader.read_exact(&mut buf).unwrap();
            requests.push(serde_json::from_slice(&buf).unwrap());
            let body = value.to_string();
            write!(stream, "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
        }
        requests
    });
    (Arc::new(owner), recorded)
}

fn traces(home: &Path) -> Vec<Value> {
    std::fs::read_dir(home.join("trace"))
        .unwrap()
        .flat_map(|file| {
            let text = std::fs::read_to_string(file.unwrap().path()).unwrap();
            text.lines()
                .map(|s| serde_json::from_str::<Value>(s).unwrap())
                .collect::<Vec<_>>()
        })
        .collect()
}

#[test]
fn probe_leaf_size_retry_and_merge_use_only_the_compaction_contract() {
    let dir = tempfile::tempdir().unwrap();
    let first = "Keep release RC-77 in staging, even if signed. ".repeat(10);
    let long = "Use build 42 for 東京 instead. No production deploy. ".repeat(60);
    let leaf = "user: correction for RC-77, use build 42 for 東京, keep it in staging only. Do not deploy to production.";
    let merged =
        "user: RC-77 stays in staging even if signed. Use build 42 for 東京. No production deploy.";
    let with_reasoning = |text: &str, count: u64| {
        let mut value = response(text);
        value["model"] = json!("morph-served-revision");
        value["usage"]["completion_tokens_details"] = json!({"reasoning_tokens": count});
        value
    };
    let (model, handle) = server(
        dir.path(),
        MODEL,
        vec![
            ("200 OK", with_reasoning("user: ping", 0)),
            ("200 OK", with_reasoning(&"界".repeat(200), 173)),
            ("200 OK", with_reasoning(leaf, 141)),
            ("200 OK", {
                let mut value = response(merged);
                value["model"] = json!("private text that is not a model ID");
                value
            }),
        ],
    );
    let system = crate::prompt::compactor_system_text();
    let ping = optchat_host::probe(model.as_ref(), &system).unwrap();
    assert_eq!(ping, "user: ping");
    let config = Config {
        prompt: CompactPrompt::Custom(system.clone()),
        ..Config::default()
    };
    let chat = OptChat::open_with(
        dir.path().join("chat"),
        config,
        model.clone(),
        Arc::new(SystemClock),
    )
    .unwrap();
    chat.append(Kind::User, &first).unwrap();
    assert_eq!(
        chat.node(NodeId::new(0, 0)).unwrap(),
        format!("user: {first}")
    );
    chat.append(Kind::User, &long).unwrap();
    assert!(chat.wait_idle(None, Some(Duration::from_secs(5))));
    assert_eq!(chat.node(NodeId::new(0, 1)).as_deref(), Some(leaf));
    assert_eq!(chat.node(NodeId::new(1, 0)).as_deref(), Some(merged));
    assert_eq!(chat.message(1).unwrap().1, long);
    let calls = handle.join().unwrap();
    assert_eq!(calls.len(), 4);
    for (i, call) in calls.iter().enumerate() {
        assert_eq!(call["model"], "morph-dsv41flash");
        assert_eq!(call.as_object().unwrap().len(), 2);
        let messages = call["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 2);
        let expected = if i == 0 {
            system.clone()
        } else {
            format!("{system}\n\n{REFERENCES}")
        };
        assert_eq!(messages[0], json!({"role": "system", "content": expected}));
        assert_eq!(messages[1]["role"], "user");
    }
    let input = |i: usize| calls[i]["messages"][1]["content"].as_str().unwrap();
    assert!(input(0).contains("<chat>\n</chat>"));
    assert!(input(1).contains(first.trim()));
    assert!(input(1).contains(&long));
    assert!(input(2).starts_with(input(1)));
    assert!(input(2).contains("600 bytes"));
    assert!(!input(2).contains(&"界".repeat(200)));
    assert!(input(3).contains("merge lines"));
    assert!(input(3).contains(leaf));
    let morph = model.morph.as_ref().unwrap();
    assert!(morph.nodes.lock().unwrap().is_empty());
    let events = traces(dir.path());
    let nodes: Vec<_> = events.iter().filter(|v| v["ev"] == "node").collect();
    assert_eq!(nodes.len(), 3);
    let retry = nodes.iter().find(|v| v["prompts"] == 2).unwrap();
    let step = input(1).split_once("</chat>\n\n").unwrap().1;
    assert_eq!(retry["context"]["step_bytes"], step.len());
    assert_eq!(retry["context"]["system_bytes"], system.len());
    assert_eq!(retry["context"]["room_bytes"], optchat_core::NODE);
    assert!(!retry["context"].to_string().contains("RC-77"));
    assert_eq!(
        retry["usage"],
        json!({"input": 904, "cache_read": 4096, "cache_write": 0, "output": 390})
    );
    // Reasoning is part of the 390 output tokens above. Never count it twice.
    assert_eq!(retry["reasoning_tokens"], 314);
    assert_eq!(retry["served_model"], "morph-served-revision");
    assert_eq!(retry["model"], MODEL);
    let probe = nodes.iter().find(|v| v["node"] == "probe").unwrap();
    assert_eq!(probe["reasoning_tokens"], 0);
    let merge = nodes.iter().find(|v| v["node"] == "0+2").unwrap();
    assert!(merge["reasoning_tokens"].is_null());
    assert!(merge["served_model"].is_null());
    assert!(!format!("{events:?}").contains("private"));
    assert_eq!(retry["transport"], "chat.completions");
    assert_eq!(retry["timing"]["session_start_ms"], 0);
    assert!(!format!("{events:?}").contains("test-credential"));
}

#[test]
fn invalid_reasoning_cannot_change_the_output_budget() {
    let mut usage = response("summary")["usage"].take();
    for value in [json!(-1), json!(196), json!("unreported"), Value::Null] {
        usage["completion_tokens_details"] = json!({"reasoning_tokens": value});
        let charge = counts(&usage).unwrap();
        assert_eq!(charge.total.output, 195);
        assert!(charge.reasoning.is_none());
    }
}

#[test]
fn rate_limit_is_returned_once_without_an_agent_retry_or_a_leaked_body() {
    let dir = tempfile::tempdir().unwrap();
    let (model, handle) = server(
        dir.path(),
        MODEL,
        vec![(
            "429 Too Many Requests\r\nRetry-After: 17",
            json!({"detail": "private upstream detail"}),
        )],
    );
    let error = optchat_host::probe(model.as_ref(), "system").unwrap_err();
    assert_eq!(
        crate::host::probe_retry_wait(&error.message, 0),
        Some(Duration::from_secs(17))
    );
    assert_eq!(error.retry_after, Some(Duration::from_secs(17)));
    assert_eq!(handle.join().unwrap().len(), 1);
    let events = traces(dir.path());
    assert!(!format!("{events:?}").contains("private upstream detail"));
    let throttle = events.iter().find(|v| v["status"] == 429).unwrap();
    assert_eq!(throttle["retry_after_s"], 17);
    let probe = events.iter().find(|v| v["node"] == "probe").unwrap();
    assert_eq!(probe["ok"], false);
}

#[test]
fn never_store_reasoning_tool_calls_or_partial_summaries() {
    for finish in ["length", "tool_calls", "content_filter", "error"] {
        let mut value = response("partial");
        value["choices"][0]["finish_reason"] = json!(finish);
        assert!(reply(&value).is_err());
    }
    let mut value = response("summary");
    value["choices"][0]["message"]["refusal"] = json!("declined");
    assert!(reply(&value).unwrap_err().refused);
    assert!(reply(&response("  ")).is_err());
    assert_eq!(reply(&response("summary")).unwrap(), Reply::text("summary"));
    let summary = format!("user: asked:\n{}", "a".repeat(499));
    assert_eq!(summary.len(), 512);
    let with_lead = format!("Here is the line:\n{summary}");
    assert_eq!(reply(&response(&with_lead)).unwrap().text, summary);
}

#[test]
fn resetting_fast_cannot_reuse_a_warm_codex_session() {
    use crate::prompt::CacheTtl;
    let dir = tempfile::tempdir().unwrap();
    let spec = crate::compactor::compactor_spec(
        &Paths::new(dir.path()),
        dir.path(),
        "codex",
        Family::Codex,
        Some("gpt"),
    );
    let mut owner = AcpmuxCompactor::new(Arc::new(Catalog), spec, Slots::new(1));
    let key = |owner: &AcpmuxCompactor| owner.warm_key(None, CacheTtl::OneHour, false);
    owner.spec.fast = true;
    let fast = key(&owner);
    owner.spec.fast = false;
    assert_ne!(key(&owner), fast);
}

#[test]
fn explicit_api_summary_ignores_agent_effort_and_alternate_harness() {
    let dir = tempfile::tempdir().unwrap();
    for harness in ["pi", "opencode"] {
        let model = format!("direct:{MODEL}");
        let mut spec = crate::compactor::compactor_spec(
            &Paths::new(dir.path()),
            dir.path(),
            harness,
            Family::Other,
            Some(&model),
        );
        spec.effort = Some("high".into());
        let owner = AcpmuxCompactor::new(Arc::new(Catalog), spec, Slots::new(1))
            .with_alternate_harness(Some("elsewhere".into()))
            .shared();
        assert_eq!(owner.direct_compactor_model(), Some(model.as_str()));
    }
}

#[test]
fn nonstandard_harness_or_explicit_effort_stays_on_the_agent() {
    let dir = tempfile::tempdir().unwrap();
    let spec = crate::compactor::compactor_spec(
        &Paths::new(dir.path()),
        dir.path(),
        "opencode",
        Family::Other,
        Some(MODEL),
    );
    let mut owner = AcpmuxCompactor::new(Arc::new(Catalog), spec, Slots::new(1));
    owner.spec.effort = Some("custom".into());
    assert!(Morph::configured(&owner, |_, _, _| unreachable!()).is_none());
    owner.spec.effort = None;
    owner.spec.harness = "codex".into();
    assert!(Morph::configured(&owner, |_, _, _| unreachable!()).is_none());
}

#[test]
fn an_explicit_profile_is_rechecked_before_parking_a_node() {
    use optchat_host::CompactModel;
    for harness in ["opencode", "pi"] {
        let dir = tempfile::tempdir().unwrap();
        let (mut model, handle) = server_for(
            dir.path(),
            harness,
            "direct:morph-ultra/morph-dsv41flash",
            vec![("200 OK", response("keep this fact"))],
        );
        let route = Arc::get_mut(&mut model).unwrap().morph.as_mut().unwrap();
        let resolve = std::mem::replace(&mut route.resolve, Box::new(|_, _, _| unreachable!()));
        let reads = AtomicU64::new(0);
        route.resolve = Box::new(move |owner, name, purpose| {
            if reads.fetch_add(1, Ordering::Relaxed) == 0 {
                return Ok(None);
            }
            resolve(owner, name, purpose)
        });
        let request = CompactRequest {
            imported: false,
            node: NodeId::new(0, 2),
            system: "summarize".into(),
            context: "original".into(),
            step: "keep this fact".into(),
            cut: None,
        };
        let answer = model.call(&request, &[]).unwrap();
        model.end(&request);
        assert_eq!(answer.text, "keep this fact");
        assert_eq!(handle.join().unwrap().len(), 1);

        let route = Arc::get_mut(&mut model).unwrap().morph.as_mut().unwrap();
        route.resolve = Box::new(|_, _, _| Ok(None));
        let missing = model.call(&request, &[]).unwrap_err();
        assert!(missing.setup && missing.message.contains("cannot verify"));
        model.end(&request);

        let route = Arc::get_mut(&mut model).unwrap().morph.as_mut().unwrap();
        let reads = AtomicU64::new(0);
        route.resolve = Box::new(move |owner, _, _| {
            match reads.fetch_add(1, Ordering::Relaxed) {
                0 => {}
                1 => owner.route_changed(),
                _ => panic!("old route checked after a switch"),
            }
            Ok(None)
        });
        let changed = model.call(&request, &[]).unwrap_err();
        assert!(!changed.setup && changed.message.contains("route changed"));
        model.end(&request);
    }
}

#[test]
fn an_inflight_reply_cannot_start_a_size_retry_on_the_previous_account() {
    use optchat_host::CompactModel;

    let dir = tempfile::tempdir().unwrap();
    let (model, handle) = server(
        dir.path(),
        "direct:morph-ultra/morph-dsv41flash",
        vec![("200 OK", response(&"界".repeat(200)))],
    );
    let request = CompactRequest {
        imported: false,
        node: NodeId::new(0, 3),
        system: "system".into(),
        context: "<chat>\n</chat>".into(),
        step: "step".into(),
        cut: None,
    };
    // Switch after the first POST, before the size loop sees its reply.
    let reply = model
        .call_started(&request, &[], &|| model.route_changed())
        .unwrap();
    assert!(reply.text.len() > request.room());
    let retry = Followup {
        reply,
        retry: "shorter".into(),
    };
    let error = model.call(&request, &[retry]).unwrap_err();
    assert!(error.message.contains("route changed"), "{error:?}");
    model.end(&request);
    assert_eq!(handle.join().unwrap().len(), 1);
}

#[test]
fn a_size_retry_cannot_reuse_a_provider_after_configuration_changes() {
    use optchat_host::CompactModel;

    let dir = tempfile::tempdir().unwrap();
    let (mut model, handle) = server(dir.path(), MODEL, vec![("200 OK", response("long"))]);
    let request = CompactRequest {
        imported: false,
        node: NodeId::new(0, 7),
        system: "system".into(),
        context: "<chat>\n</chat>".into(),
        step: "step".into(),
        cut: None,
    };
    let reply = model.call(&request, &[]).unwrap();
    let morph = Arc::get_mut(&mut model).unwrap().morph.as_mut().unwrap();
    morph.resolve = Box::new(|_, _, _| Ok(None));
    let retry = Followup {
        reply,
        retry: "shorter".into(),
    };
    let error = model.call(&request, &[retry]).unwrap_err();
    assert!(error.message.contains("settings changed"));
    model.end(&request);
    assert_eq!(handle.join().unwrap().len(), 1);
}

#[test]
fn long_limits_park_nodes_and_shared_waits_make_no_second_request() {
    let dir = tempfile::tempdir().unwrap();
    let (model, handle) = server(
        dir.path(),
        MODEL,
        vec![("429 Too Many Requests\r\nRetry-After: 1800", json!({}))],
    );
    for _ in 0..2 {
        let error = optchat_host::probe(model.as_ref(), "system").unwrap_err();
        assert!(
            optchat_host::capacity_wait(&error.message).unwrap() > optchat_host::MAX_RETRY_WAIT
        );
        assert!(error.retry_after.unwrap() > optchat_host::MAX_RETRY_WAIT);
    }
    assert_eq!(handle.join().unwrap().len(), 1);
    let attempts: Vec<_> = traces(dir.path())
        .into_iter()
        .filter(|v| v["ev"] == "node")
        .map(|v| v["prompts"].as_u64().unwrap())
        .collect();
    assert_eq!(attempts, [1, 0]);
}

#[test]
fn a_cut_response_retries_without_revealing_the_body() {
    let truncated = response_json(br#"{"private":"secret"#.as_slice()).unwrap_err();
    assert!(crate::host::probe_retry_wait(&truncated.message, 0).is_some());
    assert!(!truncated.message.contains("secret"));
    let invalid = response_json(b"invalid".as_slice()).unwrap_err();
    assert!(crate::host::probe_retry_wait(&invalid.message, 0).is_none());
}

#[test]
fn oversized_errors_keep_the_input_without_disclosing_provider_text() {
    use crate::compactor::CompactRoute;
    let dir = tempfile::tempdir().unwrap();
    let (model, handle) = server(
        dir.path(),
        MODEL,
        vec![
            (
                "400 Bad Request",
                json!({"error": {"message": "maximum context length private"}}),
            ),
            (
                "400 Bad Request",
                json!({"error": {"code": "context_length_exceeded"}}),
            ),
            (
                "400 Bad Request",
                json!({"error": {"message": "private: bad model"}}),
            ),
            (
                "502 Gateway Error",
                json!({"error": {"message": "private"}}),
            ),
        ],
    );
    let request = CompactRequest {
        imported: false,
        node: NodeId::new(0, 7),
        system: "system".into(),
        context: "<chat>\n</chat>".into(),
        step: "<input>\nuser: retain the identifier UNIT-36\n</input>".into(),
        cut: None,
    };
    for _ in 0..2 {
        let built = optchat_host::build_node(model.as_ref(), None, &request).unwrap();
        assert!(built.stand_in && built.oversized.is_some());
        assert!(built.text.contains("UNIT-36"));
    }
    let err = optchat_host::probe(model.as_ref(), "system").unwrap_err();
    assert!(!optchat_host::oversized_request(&err.message));
    let notice = crate::host::probe_notice(CompactRoute::Acpmux, &err.message).unwrap();
    assert!(notice.contains("OpenCode provider"));
    assert!(!notice.contains("Claude"));
    let err = optchat_host::probe(model.as_ref(), "system").unwrap_err();
    assert!(crate::host::probe_retry_wait(&err.message, 0).is_some());
    assert_eq!(handle.join().unwrap().len(), 4);
    assert!(!format!("{:?}", traces(dir.path())).contains("private"));
}

#[test]
fn incomplete_responses_do_not_release_the_cache_prefix_as_a_success() {
    use optchat_host::CompactModel;
    use std::cell::Cell;

    let dir = tempfile::tempdir().unwrap();
    let mut partial = response("never store this");
    partial["choices"][0]["finish_reason"] = json!("length");
    let (model, handle) = server(
        dir.path(),
        "morph-ultra/morph-kimik31",
        vec![("200 OK", partial), ("200 OK", response("user: ping"))],
    );
    let request = CompactRequest {
        imported: false,
        node: NodeId::new(0, 7),
        system: "system".into(),
        context: "<chat>\n</chat>".into(),
        step: "step".into(),
        cut: None,
    };
    let starts = Cell::new(0);
    let started = || starts.set(starts.get() + 1);
    assert!(model.call_started(&request, &[], &started).is_err());
    model.end(&request);
    assert_eq!(starts.get(), 0);
    let ok = model.call_started(&request, &[], &started).unwrap();
    model.end(&request);
    assert_eq!(ok.text, "user: ping");
    assert_eq!(starts.get(), 1);
    let calls = handle.join().unwrap();
    assert_eq!(calls[0], calls[1]);
    assert_eq!(calls[0]["model"], "morph-kimik31");
    let events = traces(dir.path());
    assert_eq!(events.len(), 2);
    assert_ne!(events[0]["usage_key"], events[1]["usage_key"]);
    assert_eq!(events[0]["usage"]["input"], 452);
    assert_eq!(events[1]["usage"]["input"], 452);
}

#[test]
fn pi_ultra_uses_the_text_endpoint_without_opening_a_coding_session() {
    use optchat_host::CompactModel;
    for route in [
        MODEL,
        "morph-ultra/morph-dsv41flash-1017",
        "morph-ultra/morph-dsv41flash-1214",
        "direct:morph-ultra/morph-dsv41flash-1214",
        "morph-ultra/morph-kimik31",
        "direct:morph-ultra/morph-kimik31",
        "direct:morph-ultra/morph-dsv41flash",
    ] {
        let dir = tempfile::tempdir().unwrap();
        let (model, handle) = server_for(
            dir.path(),
            "pi",
            route,
            vec![("200 OK", response("user: choose beta"))],
        );
        let request = CompactRequest {
            imported: false,
            node: NodeId::new(0, 2),
            system: "summarize".into(),
            context: "<chat>original</chat>".into(),
            step: "user: choose beta".into(),
            cut: None,
        };
        let answer = model.call(&request, &[]).unwrap();
        model.end(&request);
        assert_eq!(answer.text, "user: choose beta");
        let calls = handle.join().unwrap();
        assert_eq!(calls.len(), 1);
        assert_eq!(
            calls[0]["model"],
            route
                .trim_start_matches("direct:")
                .trim_start_matches("morph-ultra/")
        );
        assert!(calls[0].get("tools").is_none());
        let rows = traces(dir.path());
        assert_eq!(rows[0]["harness"], "pi");
        assert_eq!(rows[0]["transport"], "chat.completions");
    }
}

#[test]
fn pi_review_uses_its_own_profile_without_tools_and_keeps_costs_out_of_summaries() {
    use crate::brain::ReactionJudge;
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    for route in [
        "morph-ultra/morph-dsv41flash",
        "direct:morph-ultra/morph-dsv41flash",
    ] {
        let dir = tempfile::tempdir().unwrap();
        let mut call = response("bad");
        call["choices"][0]["message"]["tool_calls"] = json!([{"name":"Bash"}]);
        let (owner, http) = server_for(
            dir.path(),
            "pi",
            route,
            vec![
                ("200 OK", response("no changes")),
                ("200 OK", call),
                (
                    "429 Too Many Requests\r\nRetry-After: 1800",
                    json!({"private":"limit"}),
                ),
            ],
        );
        let ask = JudgeAsk {
            harness: Some("pi".to_owned()),
            model: Some(route.to_owned()),
            effort: None,
            prompt: "private review instructions and a correction".to_owned(),
        };
        let review = || owner.judge_for(&ask, JudgePurpose::MemoryReview);
        assert_eq!(review().unwrap(), ("no changes".into(), None));
        assert!(review().unwrap_err().contains("incomplete"));
        assert!(review().unwrap_err().contains("429"));
        // The last attempt hits the shared provider cooldown locally.
        assert!(review().unwrap_err().contains("429"));
        let requests = http.join().unwrap();
        assert_eq!(requests.len(), 3);
        for request in requests {
            assert_eq!(
                request,
                json!({"model":"morph-dsv41flash","messages":[{"role":"user","content":ask.prompt}]})
            );
        }
        let rows = traces(dir.path());
        let events: Vec<_> = rows.iter().filter(|row| row["ev"] == "node").collect();
        assert_eq!(events.len(), 4);
        assert_eq!(events[3]["prompts"], 0);
        assert_eq!(events[3]["ok"], false);
        assert!(events[..3].iter().all(|row| row["node"] == "memory_review"
            && row["harness"] == "pi"
            && row["prompts"] == 1));
        assert_eq!(events[0]["usage"]["input"], 452);
        assert_eq!(events[1]["ok"], false);
        assert_eq!(events[2]["ok"], false);
        assert_ne!(events[0]["usage_key"], events[1]["usage_key"]);
        assert!(!format!("{rows:?}").contains("private"));
        assert!(
            owner
                .morph
                .as_ref()
                .unwrap()
                .nodes
                .lock()
                .unwrap()
                .is_empty()
        );
    }
}

#[test]
fn pi_review_rechecks_the_account_and_cancels_on_a_switch_before_http() {
    use crate::brain::ReactionJudge;
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    use optchat_host::CompactModel;
    let dir = tempfile::tempdir().unwrap();
    let (mut owner, http) = server_for(dir.path(), "pi", MODEL, vec![]);
    let ask = JudgeAsk {
        harness: Some("pi".to_owned()),
        model: Some(MODEL.to_owned()),
        effort: None,
        prompt: "private content".to_owned(),
    };
    let route = Arc::get_mut(&mut owner).unwrap().morph.as_mut().unwrap();
    let resolve = std::mem::replace(&mut route.resolve, Box::new(|_, _, _| unreachable!()));
    let attempts = AtomicU64::new(0);
    route.resolve = Box::new(move |owner, model, purpose| {
        if attempts.fetch_add(1, Ordering::Relaxed) == 0 {
            return Ok(None);
        }
        owner.route_changed();
        resolve(owner, model, purpose)
    });
    let attempt = || {
        owner
            .judge_for(&ask, JudgePurpose::MemoryReview)
            .unwrap_err()
    };
    assert!(attempt().contains("Cannot verify"));
    assert!(attempt().contains("route changed"));
    let rows = traces(dir.path());
    let events: Vec<_> = rows.iter().filter(|row| row["ev"] == "node").collect();
    assert_eq!(events.len(), 2);
    assert!(
        events
            .iter()
            .all(|row| row["prompts"] == 0 && row["ok"] == false)
    );
    assert!(!format!("{rows:?}").contains("private content"));
    assert!(http.join().unwrap().is_empty());
}

#[test]
fn pi_review_observes_a_harness_change_but_not_a_summary_change_during_resolution() {
    use crate::brain::ReactionJudge;
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    use crate::compactor_follow::{FollowingCompactor, RouteInputs};
    use optchat_host::CompactModel;
    for switch_turn in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("engine.json");
        let mut choice = crate::engine::EngineChoice {
            harness: Some("pi".into()),
            model: Some(MODEL.into()),
            compactor_harness: Some("opencode".into()),
            compactor_model: Some("direct:morph-ultra/morph-dsv41flash".into()),
            ..Default::default()
        };
        crate::engine::save(&path, &choice).unwrap();
        let ask = JudgeAsk {
            harness: choice.harness.clone(),
            model: choice.model.clone(),
            effort: None,
            prompt: "private preferences".into(),
        };
        let (mut owner, http) = server_for(
            dir.path(),
            "pi",
            MODEL,
            if switch_turn {
                vec![]
            } else {
                vec![("200 OK", response("ok"))]
            },
        );
        let r = Arc::get_mut(&mut owner).unwrap().morph.as_mut().unwrap();
        let resolve = std::mem::replace(&mut r.resolve, Box::new(|_, _, _| unreachable!()));
        let engine = path.clone();
        if switch_turn {
            choice.harness = Some("codex".into());
            choice.model = Some("chat".into());
        } else {
            choice.compactor_model = Some("direct:morph-ultra/morph-kimik31".into());
        }
        r.resolve = Box::new(move |owner, model, purpose| {
            crate::engine::save(&engine, &choice).unwrap();
            // With summaries pinned, only the second edit changes the
            // summary route and invalidates this backend's summaries.
            if !switch_turn {
                owner.route_changed();
            }
            resolve(owner, model, purpose)
        });
        let follower = FollowingCompactor::from_engine(
            path,
            RouteInputs {
                followable: [
                    ("pi".into(), Family::Other),
                    ("codex".into(), Family::Codex),
                    ("opencode".into(), Family::Other),
                ]
                .into_iter()
                .collect(),
                ..Default::default()
            },
            Box::new(move |_| owner.clone()),
            Arc::new(|_| {}),
        );
        let before = follower.route();
        let result = follower.judge_for(&ask, JudgePurpose::MemoryReview);
        assert_eq!(before == follower.route(), switch_turn);
        if switch_turn {
            assert!(result.unwrap_err().contains("route changed"));
        } else {
            assert_eq!(result.unwrap().0, "ok");
        }
        assert_eq!(http.join().unwrap().len(), usize::from(!switch_turn));
    }
}

#[test]
fn pi_review_checks_the_pinned_hosts_live_pick_again_just_before_sending() {
    use crate::dream::{DreamModel, JudgeDream};
    let dir = tempfile::tempdir().unwrap();
    let (mut owner, http) = server_for(dir.path(), "pi", MODEL, vec![]);
    let r = Arc::get_mut(&mut owner).unwrap().morph.as_mut().unwrap();
    let resolve = std::mem::replace(&mut r.resolve, Box::new(|_, _, _| unreachable!()));
    let active = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let switched = active.clone();
    r.resolve = Box::new(move |owner, model, purpose| {
        switched.store(false, Ordering::SeqCst);
        resolve(owner, model, purpose)
    });
    let dream = JudgeDream {
        judge: owner,
        pick_route: Arc::new(move || {
            let model = active.load(Ordering::SeqCst).then(|| MODEL.to_owned());
            (Some("pi".into()), model)
        }),
    };
    assert!(
        dream
            .ask("review", "private")
            .unwrap_err()
            .contains("route changed")
    );
    assert!(http.join().unwrap().is_empty());
    let rows = traces(dir.path());
    assert!(
        rows.iter()
            .any(|row| row["node"] == "memory_review" && row["prompts"] == 0)
    );
}

#[test]
fn pi_review_on_another_model_keeps_the_summary_session_warm() {
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    use crate::compactor::{Warm, slot_preset};
    let dir = tempfile::tempdir().unwrap();
    let (owner, http) = server_for(dir.path(), "pi", MODEL, vec![]);
    // Another Family::Other summarizer can have the same slot range.
    // The mock rejects any request to end its warm session.
    owner.slots.put_warm(Warm {
        id: "warm-summary".into(),
        slot: 0,
        cwd: dir.path().join("shared"),
        preset: slot_preset(&owner.spec.preset, owner.spec.slot_offset),
        key: 23,
        system: None,
    });
    let ask = JudgeAsk {
        harness: Some("pi".into()),
        model: Some("direct:morph-ultra/morph-dsv41flash-1214".into()),
        effort: None,
        prompt: "review".into(),
    };
    let result = owner.pi_memory_review(
        &ask,
        JudgePurpose::MemoryReview,
        Some(&|| false),
        &ReviewAccount::default(),
    );
    assert_eq!(owner.slots.take_warm(23).unwrap().id, "warm-summary");
    assert!(result.unwrap().unwrap_err().contains("route changed"));
    assert!(http.join().unwrap().is_empty());
}

#[test]
fn pi_review_retries_one_short_capacity_refusal_without_repeating_the_whole_review() {
    use crate::brain::ReactionJudge;
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    let dir = tempfile::tempdir().unwrap();
    let route = "direct:morph-ultra/morph-kimik31";
    let (owner, http) = server_for(
        dir.path(),
        "pi",
        route,
        vec![
            (
                "429 Too Many Requests\r\nRetry-After: 1",
                json!({"private":"private rate reason"}),
            ),
            ("200 OK", response("recovered")),
        ],
    );
    let ask = JudgeAsk {
        harness: Some("pi".into()),
        model: Some(route.into()),
        effort: None,
        prompt: "private review".into(),
    };
    let began = std::time::Instant::now();
    let got = owner.judge_for(&ask, JudgePurpose::MemoryReview).unwrap();
    assert_eq!(got.0, "recovered");
    assert!(began.elapsed() >= Duration::from_secs(1));
    let sent = http.join().unwrap();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[0], sent[1]);
    let receipts = traces(dir.path());
    let nodes: Vec<_> = receipts
        .iter()
        .filter(|v| v["node"] == "memory_review")
        .collect();
    assert_eq!(nodes.len(), 2);
    assert_eq!(
        (nodes[0]["ok"].as_bool(), nodes[1]["ok"].as_bool()),
        (Some(false), Some(true))
    );
    assert!(nodes.iter().all(|n| n["prompts"] == 1));
    assert!(!format!("{nodes:?}").contains("private rate reason"));
}

#[test]
fn pi_review_never_retries_a_private_prompt_on_another_account_of_the_same_model() {
    use crate::brain::ReactionJudge;
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    let route = "direct:morph-ultra/morph-kimik31";
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let (mut owner, first) = server_for(
        a.path(),
        "pi",
        route,
        vec![("429 Too Many Requests\r\nRetry-After: 1", json!({}))],
    );
    let (other, second) = server_for(
        b.path(),
        "pi",
        route,
        vec![("200 OK", response("second account"))],
    );
    let next = Arc::clone(&other);
    let http = Arc::get_mut(&mut owner).unwrap().morph.as_mut().unwrap();
    let first_route = std::mem::replace(&mut http.resolve, Box::new(|_, _, _| unreachable!()));
    let tries = AtomicU64::new(0);
    http.resolve = Box::new(move |owner, model, purpose| {
        if tries.fetch_add(1, Ordering::Relaxed) == 0 {
            first_route(owner, model, purpose)
        } else {
            (next.morph.as_ref().unwrap().resolve)(&next, model, purpose)
        }
    });
    let mut ask = JudgeAsk {
        harness: Some("pi".into()),
        model: Some(route.into()),
        effort: None,
        prompt: "private to A".into(),
    };
    let review = owner.judge_for(&ask, JudgePurpose::MemoryReview);
    assert_eq!(first.join().unwrap().len(), 1);
    // Drain the other server with its own control request. In the buggy
    // case it already answered the first account's private retry.
    if review.is_err() {
        ask.prompt = "control B".into();
        other.judge_for(&ask, JudgePurpose::MemoryReview).unwrap();
    }
    let received = second.join().unwrap();
    assert_eq!(received.len(), 1);
    assert_eq!(received[0]["messages"][0]["content"], "control B");
    assert!(review.unwrap_err().contains("route changed"));
    let rows = traces(a.path());
    assert_eq!(
        rows.iter()
            .filter(|r| r["node"] == "memory_review")
            .map(|r| r["prompts"].as_u64().unwrap())
            .collect::<Vec<_>>(),
        [1, 0]
    );
    assert!(!format!("{rows:?}").contains("test-credential"));
}

#[test]
fn a_malformed_review_never_sends_a_memory_piece_to_another_account() {
    use crate::brain::ReactionJudge;
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    use crate::dream::{self, JudgeDream};
    let route = "direct:morph-ultra/morph-kimik31";
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let (mut owner, first) = server_for(
        a.path(),
        "pi",
        route,
        vec![("200 OK", response("no changes"))],
    );
    let (other, second) = server_for(
        b.path(),
        "pi",
        route,
        vec![("200 OK", response(r#"{"ops":[]}"#))],
    );
    let next = Arc::clone(&other);
    let http = Arc::get_mut(&mut owner).unwrap().morph.as_mut().unwrap();
    let first_route = std::mem::replace(&mut http.resolve, Box::new(|_, _, _| unreachable!()));
    let tries = AtomicU64::new(0);
    http.resolve = Box::new(move |owner, model, purpose| {
        if tries.fetch_add(1, Ordering::Relaxed) == 0 {
            first_route(owner, model, purpose)
        } else {
            (next.morph.as_ref().unwrap().resolve)(&next, model, purpose)
        }
    });
    let model = JudgeDream {
        judge: owner,
        pick_route: Arc::new(move || (Some("pi".into()), Some(route.into()))),
    };
    let files = crate::memory_files::MemoryFiles::open_in(&a.path().join("optchat")).unwrap();
    let db = a.path().join("memory.sqlite3");
    let now = chrono::DateTime::parse_from_rfc3339("2026-12-19T11:00:00-08:00").unwrap();
    rusqlite::Connection::open(&db).unwrap().execute_batch(
        "CREATE TABLE messages(id INTEGER PRIMARY KEY, kind TEXT, date TEXT, text TEXT, conv_msg TEXT);
         INSERT INTO messages VALUES(3,'user','2026-12-19T11:00:00-08:00','private to A',NULL);"
    ).unwrap();
    let review = dream::run(&model, route, &files, &db, None, now);
    assert!(
        first.join().unwrap()[0]
            .to_string()
            .contains("private to A")
    );
    if review.is_err() {
        other
            .judge_for(
                &JudgeAsk {
                    harness: Some("pi".into()),
                    model: Some(route.into()),
                    effort: None,
                    prompt: "control B".into(),
                },
                JudgePurpose::MemoryReview,
            )
            .unwrap();
    }
    let received = second.join().unwrap();
    assert_eq!(received.len(), 1);
    assert!(!received[0].to_string().contains("private to A"));
    assert_eq!(received[0]["messages"][0]["content"], "control B");
    assert!(review.err().unwrap().contains("route changed"));
    assert!(files.last_dream().unwrap().is_none());
}

#[test]
fn pi_review_does_not_retry_a_short_capacity_refusal_after_the_route_changes() {
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    let dir = tempfile::tempdir().unwrap();
    let route = "direct:morph-ultra/morph-kimik31";
    let (owner, http) = server_for(
        dir.path(),
        "pi",
        route,
        vec![("429 Too Many Requests\r\nRetry-After: 1", json!({}))],
    );
    let ask = JudgeAsk {
        harness: Some("pi".into()),
        model: Some(route.into()),
        effort: None,
        prompt: "private review".into(),
    };
    let ready = std::sync::atomic::AtomicBool::new(true);
    let active = || ready.load(Ordering::Acquire);
    std::thread::scope(|scope| {
        let review = scope.spawn(|| {
            owner
                .pi_memory_review(
                    &ask,
                    JudgePurpose::MemoryReview,
                    Some(&active),
                    &ReviewAccount::default(),
                )
                .unwrap()
        });
        assert_eq!(http.join().unwrap().len(), 1);
        ready.store(false, Ordering::Release);
        assert!(
            review
                .join()
                .unwrap()
                .unwrap_err()
                .contains("route changed")
        );
    });
}

#[test]
fn pi_review_limits_capacity_retries_to_one_and_preserves_the_last_failure() {
    use crate::brain::ReactionJudge;
    use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
    let dir = tempfile::tempdir().unwrap();
    let route = "direct:morph-ultra/morph-kimik31";
    let (owner, http) = server_for(
        dir.path(),
        "pi",
        route,
        vec![
            ("429 Too Many Requests\r\nRetry-After: 1", json!({})),
            ("503 Service Unavailable\r\nRetry-After: 1", json!({})),
        ],
    );
    let ask = JudgeAsk {
        harness: Some("pi".into()),
        model: Some(route.into()),
        effort: None,
        prompt: "private review".into(),
    };
    let error = owner
        .judge_for(&ask, JudgePurpose::MemoryReview)
        .unwrap_err();
    assert!(error.contains("503"), "{error}");
    let sent = http.join().unwrap();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[0], sent[1]);
    assert_eq!(
        traces(dir.path())
            .iter()
            .filter(|v| v["node"] == "memory_review")
            .count(),
        2
    );
}
