use super::*;

#[test]
fn an_undecided_move_reads_as_a_line_that_offers_the_chat_back_once_offered() {
    assert_eq!(move_undecided_line(&json!({"moveUndecided": null}), 0), None);
    let asking = json!({"sessionId": "s1",
                        "moveUndecided": {"transferId": "t", "since": 1_000, "offeredAt": null}});
    let line = move_undecided_line(&asking, 121_000).unwrap();
    assert!(line.contains("still asking") && !line.contains("take-back"), "{line}");
    let offered = json!({"sessionId": "s1",
                         "moveUndecided": {"transferId": "t", "since": 1_000, "offeredAt": 600_000}});
    let line = move_undecided_line(&offered, 601_000).unwrap();
    assert!(line.contains("--abort --take-back s1"), "{line}");
}

#[test]
fn progress_reads_as_a_line() {
    let r = json!({"phase": "pre-copy", "round": 1, "totalBytes": 6_800_000_000u64,
                   "doneBytes": 120_300_000u64, "wireBytes": 12_100_000u64,
                   "bytesPerSec": 1_000_000u64, "etaSecs": 6720u64,
                   "target": "lane-vm-7"});
    assert_eq!(
        progress_text(&r),
        "pre-copy round 1 to lane-vm-7: 120.3 MB of 6.80 GB (wire 12.1 MB, 1.0 MB/s), \
             about 1h 52m left"
    );
    assert_eq!(move_progress_line(&json!({"moveProgress": null})), None);
    assert!(move_progress_line(&json!({"moveProgress": r})).unwrap().starts_with("move:"));
    assert_eq!(duration_text(9.0), "9s");
    assert_eq!(duration_text(843.0), "14m 03s");
}

#[test]
fn a_learned_level_reads_on_the_move_line() {
    let r = json!({"phase": "pre-copy", "round": 1, "totalBytes": 40_000_000u64,
                   "doneBytes": 4_000_000u64, "wireBytes": 400_000u64, "zstdLevel": 12u64,
                   "zstdLearned": 12u64, "linkClass": "ssh:lane-vm-7"});
    let line = progress_text(&r);
    assert!(line.contains("zstd 12 (learned 12 on ssh:lane-vm-7)"), "{line}");
    let fresh = json!({"phase": "pre-copy", "round": 1, "zstdLevel": 3u64});
    assert!(!progress_text(&fresh).contains("learned"));
}

#[test]
fn each_link_class_keeps_what_it_learned_and_a_new_one_takes_its_kinds_latest() {
    use cmux_bytes::serial::Learned;
    use move_levels::{class_of, kept_in, recall_in};
    let ssh = Reach::Ssh { host: "lane-vm-7".into(), socket: "/s".into() };
    assert_eq!(class_of(Some(&ssh)), ("ssh:lane-vm-7".to_owned(), "ssh"));
    let local = Reach::Socket { path: "/tmp/x.sock".into() };
    assert_eq!(class_of(Some(&local)), ("local".to_owned(), "local"));
    assert_eq!(class_of(None).1, "local");

    let relay = Learned { level: 12, link: 96e3, cpu: 1.0 };
    let lan = Learned { level: 1, link: 125e6, cpu: 0.8 };
    // Nothing kept, or a store that is not one: nothing recalled.
    assert_eq!(recall_in(&json!({}), "ssh:a", "ssh"), None);
    assert_eq!(recall_in(&json!([1]), "ssh:a", "ssh"), None);
    let store = kept_in(json!("garbage"), "ssh:relay", "ssh", relay, 1);
    let store = kept_in(store, "local", "local", lan, 2);
    let at = |s: &Value, c, k| recall_in(s, c, k).map(|l| l.level);
    assert_eq!(at(&store, "ssh:relay", "ssh"), Some(12));
    assert_eq!(at(&store, "local", "local"), Some(1));
    // An ssh host never seen starts from the last ssh host's, not from local's.
    assert_eq!(at(&store, "ssh:new", "ssh"), Some(12));
    // A second copy over the same class replaces its level and counts.
    let store = kept_in(store, "ssh:relay", "ssh", Learned { level: 9, ..relay }, 3);
    assert_eq!(at(&store, "ssh:relay", "ssh"), Some(9));
    assert_eq!(store["classes"]["ssh:relay"]["copies"], json!(2));
    // A kept level out of range is not recalled.
    let mut bad = store.clone();
    bad["classes"]["local"]["level"] = json!(40);
    bad["latest"]["local"]["level"] = json!(0);
    assert_eq!(at(&bad, "local", "local"), None);
}

#[test]
fn the_store_keeps_at_most_its_bound_of_classes_dropping_the_oldest() {
    use cmux_bytes::serial::Learned;
    let l = Learned { level: 9, link: 1e6, cpu: 1.0 };
    let mut store = json!({});
    for i in 0..80u64 {
        store = move_levels::kept_in(store, &format!("ssh:h{i}"), "ssh", l, i);
    }
    let classes = store["classes"].as_object().unwrap();
    assert_eq!(classes.len(), 64);
    assert!(!classes.contains_key("ssh:h0") && classes.contains_key("ssh:h79"));
}

#[cfg(unix)]
mod pipeline_tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
    use tokio::net::UnixListener;

    async fn spawn_mock_rpc<F, Fut>(name: &str, handler: F) -> (tempfile::TempDir, Arc<Client>)
    where
        F: Fn(String, Value) -> Fut + Send + Sync + 'static,
        Fut: std::future::Future<Output = Result<Value, crate::rpc::RpcError>> + Send + 'static,
    {
        let dir = cmux_unix_socket::short_test_dir(name);
        let sock = dir.path().join("mock.sock");
        let listener = UnixListener::bind(&sock).unwrap();
        let handler = Arc::new(handler);
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let handler = handler.clone();
                tokio::spawn(async move {
                    let (rd, mut wr) = stream.into_split();
                    let (tx, mut rx) = tokio::sync::mpsc::channel::<String>(256);
                    tokio::spawn(async move {
                        while let Some(line) = rx.recv().await {
                            if wr.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                        }
                    });
                    let mut lines = BufReader::new(rd).lines();
                    while let Ok(Some(line)) = lines.next_line().await {
                        let Ok(crate::rpc::Message::Request { id, method, params }) =
                            crate::rpc::Message::parse(&line)
                        else {
                            continue;
                        };
                        let params = params.unwrap_or(Value::Null);
                        if method == method::INITIALIZE {
                            let reply = crate::rpc::Message::ok(
                                id,
                                json!({"protocolVersion": 1, "_meta": {"acpmux": {"capabilities": ["transfer-live-v1"]}}}),
                            );
                            let _ = tx.send(format!("{}\n", reply.to_value())).await;
                            continue;
                        }
                        let handler = handler.clone();
                        let tx = tx.clone();
                        tokio::spawn(async move {
                            let msg = match handler(method, params).await {
                                Ok(v) => crate::rpc::Message::ok(id, v),
                                Err(e) => crate::rpc::Message::err(id, e),
                            };
                            let _ = tx.send(format!("{}\n", msg.to_value())).await;
                        });
                    }
                });
            }
        });
        let client = Client::connect(&sock).await.unwrap();
        (dir, client)
    }

    #[tokio::test]
    async fn pipelined_page_files_cuts_multi_file_rtt_latency_and_preserves_bytes() {
        let file_count = 16usize;
        let rtt = Duration::from_millis(30);
        let payloads: Arc<HashMap<String, Vec<u8>>> = Arc::new(
            (0..file_count)
                .map(|i| {
                    let path = format!("native/part-{i:02}.jsonl");
                    let body =
                        format!("{{\"file\":{i},\"text\":\"{}\"}}\n", "x".repeat(256 + i * 7))
                            .into_bytes();
                    (path, body)
                })
                .collect(),
        );
        let manifest = json!({
            "files": payloads
                .iter()
                .map(|(path, bytes)| json!({"path": path, "size": bytes.len() as u64}))
                .collect::<Vec<_>>()
        });

        let src_data = payloads.clone();
        let (_src_dir, src_client) = spawn_mock_rpc("pipe-src", move |m, p| {
            let src_data = src_data.clone();
            async move {
                if m == "_acpmux/transfer_progress" {
                    return Ok(json!({}));
                }
                assert_eq!(m, "_acpmux/transfer_read");
                let path = p.get("path").and_then(Value::as_str).unwrap_or_default();
                let offset = p.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
                let bytes = src_data.get(path).cloned().unwrap_or_default();
                let slice = bytes.get(offset..).unwrap_or_default();
                Ok(json!({
                    "data": BASE64.encode(slice),
                    "next": bytes.len() as u64,
                    "eof": true
                }))
            }
        })
        .await;

        let received: Arc<StdMutex<HashMap<String, Vec<u8>>>> = Arc::new(StdMutex::default());
        let in_flight = Arc::new(AtomicUsize::new(0));
        let peak_in_flight = Arc::new(AtomicUsize::new(0));
        let dst_recv = received.clone();
        let dst_in_flight = in_flight.clone();
        let dst_peak = peak_in_flight.clone();
        let (_dst_dir, dst_client) = spawn_mock_rpc("pipe-dst", move |m, p| {
            let dst_recv = dst_recv.clone();
            let dst_in_flight = dst_in_flight.clone();
            let dst_peak = dst_peak.clone();
            async move {
                assert_eq!(m, "_acpmux/transfer_write");
                let cur = dst_in_flight.fetch_add(1, Ordering::SeqCst) + 1;
                dst_peak.fetch_max(cur, Ordering::SeqCst);
                tokio::time::sleep(rtt).await;
                dst_in_flight.fetch_sub(1, Ordering::SeqCst);

                let path = p.get("path").and_then(Value::as_str).unwrap_or_default().to_owned();
                let offset = p.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
                let raw = BASE64
                    .decode(p.get("data").and_then(Value::as_str).unwrap_or_default())
                    .unwrap();
                let bytes = if p.get("encoding").and_then(Value::as_str) == Some("zstd") {
                    zstd::bulk::decompress(&raw, 4 << 20).unwrap()
                } else {
                    raw
                };
                let mut map = dst_recv.lock_or_recover();
                let buf = map.entry(path).or_default();
                assert_eq!(buf.len(), offset, "writes for each file must stay strictly in order");
                buf.extend_from_slice(&bytes);
                Ok(json!({"next": buf.len() as u64}))
            }
        })
        .await;

        let mut src_end = MoveEnd::new("source", &src_client, None);
        let mut dst_end = MoveEnd::new("target", &dst_client, None);
        let mut pager = Pager::new("s-bench", Live::default(), true, None);
        pager.begin_round("freeze", &manifest);
        let started = Instant::now();
        page_files(
            &mut src_end,
            &mut dst_end,
            &manifest,
            &json!("t-1"),
            &json!("r-1"),
            Some(1),
            &HashMap::new(),
            &mut pager,
        )
        .await
        .unwrap();
        let elapsed = started.elapsed();
        let serial_floor = rtt * file_count as u32;
        eprintln!(
            "bench page_files ({file_count} files @ {}ms RTT): pipelined={}ms vs serial_floor={}ms ({:.2}x speedup, peak_in_flight={})",
            rtt.as_millis(),
            elapsed.as_millis(),
            serial_floor.as_millis(),
            serial_floor.as_secs_f64() / elapsed.as_secs_f64().max(1e-6),
            peak_in_flight.load(Ordering::SeqCst),
        );
        assert!(
            peak_in_flight.load(Ordering::SeqCst) >= 4,
            "expected concurrent pipelined transfer_write calls, peak was {}",
            peak_in_flight.load(Ordering::SeqCst)
        );
        assert!(
            elapsed < serial_floor / 2,
            "pipelined transfer took {:?}, expected < half of serial floor {:?}",
            elapsed,
            serial_floor
        );
        let got = received.lock_or_recover();
        assert_eq!(*got, *payloads);
    }

    #[tokio::test]
    async fn multi_page_file_overlaps_read_with_write_and_recovers_transfer_offset() {
        let chunk = 1024usize;
        let pages = 4usize;
        let full: Arc<Vec<u8>> = Arc::new((0..(chunk * pages)).map(|i| (i % 251) as u8).collect());
        let manifest = json!({"files": [{"path": "events.jsonl", "size": full.len() as u64}]});
        let read_delay = Duration::from_millis(20);
        let write_delay = Duration::from_millis(20);

        let src_full = full.clone();
        let (_src_dir, src_client) = spawn_mock_rpc("overlap-src", move |m, p| {
            let src_full = src_full.clone();
            async move {
                if m == "_acpmux/transfer_progress" {
                    return Ok(json!({}));
                }
                assert_eq!(m, "_acpmux/transfer_read");
                tokio::time::sleep(read_delay).await;
                let offset = p.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
                let end = (offset + chunk).min(src_full.len());
                Ok(json!({
                    "data": BASE64.encode(&src_full[offset..end]),
                    "next": end as u64,
                    "eof": end >= src_full.len(),
                }))
            }
        })
        .await;

        let received: Arc<StdMutex<Vec<u8>>> = Arc::new(StdMutex::new(Vec::new()));
        let injected = Arc::new(AtomicUsize::new(0));
        let dst_recv = received.clone();
        let dst_injected = injected.clone();
        let dst_full = full.clone();
        let (_dst_dir, dst_client) = spawn_mock_rpc("overlap-dst", move |m, p| {
            let dst_recv = dst_recv.clone();
            let dst_injected = dst_injected.clone();
            let dst_full = dst_full.clone();
            async move {
                assert_eq!(m, "_acpmux/transfer_write");
                tokio::time::sleep(write_delay).await;
                let offset = p.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
                // Simulate a lost reply on page 2 where dst already holds chunk*2 bytes.
                if offset == chunk && dst_injected.swap(1, Ordering::SeqCst) == 0 {
                    let mut buf = dst_recv.lock_or_recover();
                    buf.extend_from_slice(&dst_full[chunk..(chunk * 2)]);
                    return Err(crate::rpc::RpcError::internal("transfer.offset: already held")
                        .with_data(json!({"size": (chunk * 2) as u64})));
                }
                let raw = BASE64
                    .decode(p.get("data").and_then(Value::as_str).unwrap_or_default())
                    .unwrap();
                let bytes = if p.get("encoding").and_then(Value::as_str) == Some("zstd") {
                    zstd::bulk::decompress(&raw, 4 << 20).unwrap()
                } else {
                    raw
                };
                let mut buf = dst_recv.lock_or_recover();
                assert_eq!(buf.len(), offset);
                buf.extend_from_slice(&bytes);
                Ok(json!({"next": buf.len() as u64}))
            }
        })
        .await;

        let mut src_end = MoveEnd::new("source", &src_client, None);
        let mut dst_end = MoveEnd::new("target", &dst_client, None);
        let mut pager = Pager::new("s-overlap", Live::default(), true, None);
        pager.begin_round("pre-copy", &manifest);
        page_files(
            &mut src_end,
            &mut dst_end,
            &manifest,
            &json!("t-2"),
            &json!("r-2"),
            None,
            &HashMap::new(),
            &mut pager,
        )
        .await
        .unwrap();
        assert_eq!(injected.load(Ordering::SeqCst), 1);
        assert_eq!(*received.lock_or_recover(), *full);
    }

    #[tokio::test]
    async fn resume_offsets_pipelines_transfer_digest_requests() {
        let count = 8usize;
        let rtt = Duration::from_millis(25);
        let in_flight = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let s_in_flight = in_flight.clone();
        let s_peak = peak.clone();
        let (_src_dir, src_client) = spawn_mock_rpc("digest-src", move |m, p| {
            let s_in_flight = s_in_flight.clone();
            let s_peak = s_peak.clone();
            async move {
                assert_eq!(m, "_acpmux/transfer_digest");
                let cur = s_in_flight.fetch_add(1, Ordering::SeqCst) + 1;
                s_peak.fetch_max(cur, Ordering::SeqCst);
                tokio::time::sleep(rtt).await;
                s_in_flight.fetch_sub(1, Ordering::SeqCst);
                let path = p.get("path").and_then(Value::as_str).unwrap_or_default();
                let sha = if path.ends_with("0") { "mismatch" } else { "same-sha" };
                Ok(json!({"sha256": sha}))
            }
        })
        .await;

        let stage = json!({
            "have": (0..count)
                .map(|i| json!({"path": format!("f-{i}"), "bytes": (i as u64 + 1) * 100, "sha256": "same-sha"}))
                .collect::<Vec<_>>()
        });
        let mut src_end = MoveEnd::new("source", &src_client, None);
        let started = Instant::now();
        let offsets = resume_offsets(&mut src_end, "prep-1", &stage).await;
        let elapsed = started.elapsed();
        let serial_digest = rtt * count as u32;
        eprintln!(
            "bench resume_offsets ({count} files @ {}ms RTT): pipelined={}ms vs serial_floor={}ms ({:.2}x speedup, peak_in_flight={})",
            rtt.as_millis(),
            elapsed.as_millis(),
            serial_digest.as_millis(),
            serial_digest.as_secs_f64() / elapsed.as_secs_f64().max(1e-6),
            peak.load(Ordering::SeqCst),
        );
        assert!(peak.load(Ordering::SeqCst) >= 4, "expected concurrent digest RPCs");
        assert!(
            elapsed < rtt * (count as u32 / 2),
            "digest took {:?}, expected pipelined",
            elapsed
        );
        assert_eq!(offsets.get("f-0"), Some(&0));
        assert_eq!(offsets.get("f-7"), Some(&800));
    }

    #[tokio::test]
    async fn resume_offsets_reconnects_and_preserves_offsets_across_mid_flight_drop() {
        let dir = cmux_unix_socket::short_test_dir("digest-drop");
        let sock = dir.path().join("src.sock");
        let listener = UnixListener::bind(&sock).unwrap();
        let connections = Arc::new(AtomicUsize::new(0));
        let conns_srv = connections.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let conn_no = conns_srv.fetch_add(1, Ordering::SeqCst) + 1;
                tokio::spawn(async move {
                    let (rd, mut wr) = stream.into_split();
                    let mut lines = BufReader::new(rd).lines();
                    let mut digests = 0usize;
                    while let Ok(Some(line)) = lines.next_line().await {
                        let Ok(crate::rpc::Message::Request { id, method, params }) =
                            crate::rpc::Message::parse(&line)
                        else {
                            continue;
                        };
                        if method == method::INITIALIZE {
                            let ok = crate::rpc::Message::ok(id, json!({"protocolVersion": 1}));
                            let _ = wr.write_all(format!("{}\n", ok.to_value()).as_bytes()).await;
                            continue;
                        }
                        assert_eq!(method, "_acpmux/transfer_digest");
                        digests += 1;
                        // On the first connection, answer 2 digests then abruptly drop the link.
                        if conn_no == 1 && digests > 2 {
                            drop(wr);
                            break;
                        }
                        let path = params
                            .as_ref()
                            .and_then(|p| p.get("path"))
                            .and_then(Value::as_str)
                            .unwrap_or_default();
                        let sha = if path == "f-0" { "mismatch" } else { "same-sha" };
                        let ok = crate::rpc::Message::ok(id, json!({"sha256": sha}));
                        if wr.write_all(format!("{}\n", ok.to_value()).as_bytes()).await.is_err() {
                            break;
                        }
                    }
                });
            }
        });

        let client = Client::connect(&sock).await.unwrap();
        let reach = Reach::Socket { path: sock.clone() };
        let mut src_end = MoveEnd::new("source", &client, Some(reach))
            .with_waits(Duration::from_secs(5), Duration::from_secs(5));
        let stage = json!({
            "have": (0..12usize)
                .map(|i| json!({"path": format!("f-{i}"), "bytes": (i as u64 + 1) * 100, "sha256": "same-sha"}))
                .collect::<Vec<_>>()
        });
        let offsets = resume_offsets(&mut src_end, "prep-drop", &stage).await;
        assert_eq!(connections.load(Ordering::SeqCst), 2, "must reconnect once after drop");
        assert_eq!(offsets.get("f-0"), Some(&0));
        for i in 1..12usize {
            assert_eq!(
                offsets.get(&format!("f-{i}")),
                Some(&((i as u64 + 1) * 100)),
                "resumed offset for f-{i} must survive mid-flight disconnect"
            );
        }
    }

    #[tokio::test]
    async fn page_files_fails_fast_on_fatal_error_without_launching_queued_files() {
        let file_count = 16usize;
        let manifest = json!({
            "files": (0..file_count)
                .map(|i| json!({"path": format!("f-{i:02}.jsonl"), "size": 64u64}))
                .collect::<Vec<_>>()
        });
        let started_paths: Arc<StdMutex<HashSet<String>>> = Arc::new(StdMutex::default());
        let src_seen = started_paths.clone();
        let (_src_dir, src_client) = spawn_mock_rpc("failfast-src", move |m, p| {
            let src_seen = src_seen.clone();
            async move {
                if m == "_acpmux/transfer_progress" {
                    return Ok(json!({}));
                }
                assert_eq!(m, "_acpmux/transfer_read");
                let path = p.get("path").and_then(Value::as_str).unwrap_or_default().to_owned();
                src_seen.lock_or_recover().insert(path.clone());
                if path == "f-00.jsonl" {
                    return Err(crate::rpc::RpcError::internal("transfer.size: fatal test error"));
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
                Ok(json!({"data": BASE64.encode(vec![b'a'; 64]), "next": 64u64, "eof": true}))
            }
        })
        .await;
        let (_dst_dir, dst_client) =
            spawn_mock_rpc("failfast-dst", |_m, _p| async move { Ok(json!({"next": 64u64})) })
                .await;

        let mut src_end = MoveEnd::new("source", &src_client, None);
        let mut dst_end = MoveEnd::new("target", &dst_client, None);
        let mut pager = Pager::new("s-failfast", Live::default(), false, None);
        pager.begin_round("freeze", &manifest);
        let started = Instant::now();
        let err = page_files(
            &mut src_end,
            &mut dst_end,
            &manifest,
            &json!("t-ff"),
            &json!("r-ff"),
            Some(1),
            &HashMap::new(),
            &mut pager,
        )
        .await
        .unwrap_err();
        let elapsed = started.elapsed();
        assert!(format!("{err:#}").contains("transfer.size"), "unexpected error: {err:#}");
        assert!(
            elapsed < Duration::from_millis(300),
            "expected immediate fail-fast cancellation, took {elapsed:?}"
        );
        let launched = started_paths.lock_or_recover().len();
        assert!(
            launched <= FILE_PIPELINE,
            "queued files beyond FILE_PIPELINE ({FILE_PIPELINE}) must not launch after fatal error (launched {launched})"
        );
    }
}
