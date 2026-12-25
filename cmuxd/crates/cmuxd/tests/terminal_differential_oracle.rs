//! Gate 1 — Differential Conformance Oracle (`cmuxd` vs `cmux-tui` + real `GhosttyScreen` mirror).
//!
//! Runs deterministic & randomized scenarios against `cmuxd` AND (when `CMUX_ORACLE_TUI_BIN` is
//! set) side-by-side against `cmux-tui`, feeding each daemon's wire stream into a real second
//! `GhosttyScreen` (`libghostty-vt`) mirror and asserting bit-for-bit identical `screen_digest`
//! (every row hash, cursor `(x, y)`, `cols`, `rows`, `alt`), GHOSTSNP snapshot / raw-DEFLATE
//! history / `LocalReady` / 2s idle `digest` parity, overflow / backpressure, shared sizing,
//! hidden-tab batching, keys, paste, colors, scrollback, `clear-history`, and capability honesty.

#[cfg(all(unix, feature = "ghostty"))]
mod oracle_support;

#[cfg(all(unix, feature = "ghostty"))]
mod gate1 {
    use super::oracle_support::{
        GhosttyMirror, SpawnedDaemon, V12Client, WireFrame, inflate_raw_deflate,
        parse_ghostsnp_history_tags, validate_ghostsnp_ready,
    };
    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD as B64;
    use cmuxd_term::ScreenDigestData;
    use serde_json::{Value, json};
    use std::time::{Duration, Instant};

    async fn create_clean_surface(ctrl: &mut V12Client, cols: u16, rows: u16) -> u64 {
        let ws = ctrl
            .rpc(json!({"cmd": "create-workspace", "name": "oracle", "cwd": "/tmp"}))
            .await;
        assert_eq!(ws["ok"], true, "create-workspace failed: {ws}");
        let tab = ctrl
            .rpc(json!({
                "cmd": "new-tab",
                "workspace": ws["data"]["workspace"],
                "cols": cols,
                "rows": rows,
                "cwd": "/tmp",
                "env": {"TERM": "xterm-256color", "PS1": ""},
            }))
            .await;
        assert_eq!(tab["ok"], true, "new-tab failed: {tab}");
        tab["data"]["surface"].as_u64().expect("surface handle")
    }

    async fn pump_mirror_until_contains(
        att: &mut V12Client,
        mirror: &mut GhosttyMirror,
        needle: &str,
        timeout: Duration,
    ) -> usize {
        let deadline = Instant::now() + timeout;
        let mut resized_count = 0usize;
        while Instant::now() < deadline {
            if mirror.active_text().contains(needle) {
                return resized_count;
            }
            let rem = deadline.saturating_duration_since(Instant::now());
            let step = rem.min(Duration::from_millis(250));
            if let Some(frame) = att.next_frame(step).await {
                if let WireFrame::Json(ref v) = frame {
                    match v.get("event").and_then(Value::as_str) {
                        Some("resized") => resized_count += 1,
                        Some("overflow") => {
                            panic!("unexpected `overflow` while waiting for `{needle}`: {v}")
                        }
                        _ => {}
                    }
                }
                mirror.apply_wire_frame(&frame);
            }
        }
        panic!(
            "timed out waiting for `{needle}` in mirror active_text:\n--- MIRROR ---\n{}\n--- END ---",
            mirror.active_text()
        );
    }

    async fn drain_quiet(
        att: &mut V12Client,
        mirror: &mut GhosttyMirror,
        quiet: Duration,
    ) -> usize {
        let mut resized_count = 0usize;
        while let Some(frame) = att.next_frame(quiet).await {
            if let WireFrame::Json(ref v) = frame
                && v.get("event").and_then(Value::as_str) == Some("resized")
            {
                resized_count += 1;
            }
            mirror.apply_wire_frame(&frame);
        }
        resized_count
    }

    fn normalize_screen_digest_json(ev: &Value) -> ScreenDigestData {
        let s = &ev["screen"];
        let cursor = s["cursor"].as_array().expect("digest screen.cursor");
        let row_hashes = s["row_hashes"]
            .as_array()
            .expect("digest screen.row_hashes")
            .iter()
            .map(|h| u64::from_str_radix(h.as_str().expect("hex row hash"), 16).expect("parse hex"))
            .collect();
        ScreenDigestData {
            version: s["version"].as_u64().expect("version") as u32,
            alternate: s["alt"].as_bool().expect("alt"),
            cols: s["cols"].as_u64().expect("cols") as u16,
            rows: s["rows"].as_u64().expect("rows") as u16,
            cursor_x: cursor[0].as_u64().expect("cx") as u16,
            cursor_y: cursor[1].as_u64().expect("cy") as u16,
            row_hashes,
        }
    }

    /// Run a deterministic VT + 100-resize + CJK + DEC-2026 + alt-screen + DSR/CPR script against
    /// one daemon, returning its final byte-mirror `ScreenDigestData` AND snapshot 2s idle `digest`.
    async fn run_vt_and_resize_scenario(daemon: &SpawnedDaemon) -> (ScreenDigestData, Value) {
        let mut ctrl = daemon.connect().await;
        let ident = ctrl.rpc(json!({"cmd": "identify"})).await;
        assert_eq!(
            ident["ok"], true,
            "{} identify failed: {ident}",
            daemon.name
        );
        let caps = ident["data"]["capabilities"]
            .as_array()
            .expect("capabilities");
        assert!(
            caps.iter()
                .any(|c| c.as_str() == Some("terminal-snapshot-history-v1")),
            "{} missing terminal-snapshot-history-v1: {caps:?}",
            daemon.name
        );

        let surface = create_clean_surface(&mut ctrl, 80, 24).await;

        // Viewer 1: byte-mode attach with binary attach-frames-v1 + pending-sequence + color-overrides.
        let mut att = daemon.connect().await;
        let sci = att
            .rpc(json!({
                "cmd": "set-client-info",
                "name": "oracle-byte",
                "kind": "frontend",
                "device_kind": "mac",
                "device_name": "OracleMac",
                "capabilities": [
                    "view-attachment-lease-v1",
                    "view-attachment-detach-v1",
                    "attach-frames-v1",
                    "shared-sizing-v1",
                    "terminal-pending-sequence-v1",
                    "terminal-color-overrides-v1",
                ],
            }))
            .await;
        assert_eq!(sci["ok"], true);

        let att_reply = att
            .rpc(json!({"cmd": "attach-surface", "surface": surface, "cols": 80, "rows": 24}))
            .await;
        assert_eq!(
            att_reply["ok"], true,
            "{} attach failed: {att_reply}",
            daemon.name
        );
        let lease = att_reply["data"]["lease"]
            .as_str()
            .expect("lease")
            .to_string();

        // vt-state MUST arrive BEFORE the attach-surface reply.
        let pre_frames = att.take_buffered();
        assert!(
            pre_frames.iter().any(|f| matches!(
                f,
                WireFrame::Json(v) if v.get("event").and_then(Value::as_str) == Some("vt-state")
            )),
            "{} did not emit vt-state before attach-surface reply: {pre_frames:?}",
            daemon.name
        );

        let mut mirror = GhosttyMirror::new(80, 24);
        for f in &pre_frames {
            mirror.apply_wire_frame(f);
        }

        // Launch a clean subshell with zero PS1/PS2 prompt noise and run a deterministic script:
        // Split sentinel literals with printf %s so PTY echo of the command line NEVER matches!
        let script = concat!(
            "exec /bin/sh -c '",
            "printf \"\\033c\\033[2J\\033[H\";",
            // Long wrappable lines + 24-bit color + CJK + wide emoji
            "printf \"LINE01_WRAP_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789_中文テスト_🚀_END\\r\\n\";",
            "printf \"\\033[38;2;255;128;0mCOLOR_ROW\\033[0m 日本語ワイド文字\\r\\n\";",
            // DEC 2026 synchronized update frame
            "printf \"\\033[?2026hSYNC_FRAME_OK\\r\\n\\033[?2026l\";",
            // Alt-screen enter + draw + exit (primary screen must be intact)
            "printf \"\\033[?1049h\\033[2J\\033[HALT_ONLY_TEXT\\033[?1049l\";",
            // Position cursor at row 6, col 10 (1-based) and query DSR CSI 6 n -> expect ESC[6;10R
            "stty -echo raw;",
            "printf \"\\033[6;10H\\033[6n\";",
            "cpr=$(dd bs=1 count=7 2>/dev/null | od -An -tx1 | tr -d \" \\n\");",
            "stty sane;",
            "printf \"\\033[7;1HCPR=%s\\r\\n\" \"$cpr\";",
            "printf \"%s%s\\r\\n\" \"@@PHASE1_\" \"READY@@\";",
            // Wait for trigger on stdin before phase 2 (during which we fire 105 drag resizes!)
            "read _go;",
            "printf \"\\033[2J\\033[HFINAL_GRID_ROW1\\r\\n中文テスト_REF_ROW2\\r\\n%s%s\\r\\n\" \"@@ORACLE_\" \"DONE@@\";",
            "read _go2;",
            "printf \"LIVE_POST_READY_OK\\r\\n%s%s\\r\\n\" \"@@LIVE_\" \"DONE@@\";",
            "sleep 30",
            "'\n"
        );
        let sr = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "text": script}))
            .await;
        assert_eq!(sr["ok"], true, "{} send script failed: {sr}", daemon.name);

        pump_mirror_until_contains(
            &mut att,
            &mut mirror,
            "@@PHASE1_READY@@",
            Duration::from_secs(10),
        )
        .await;

        // Verify DSR/CPR reply was exact ESC[6;10R (1b 5b 36 3b 31 30 52) — zero stale coords!
        let phase1_text = mirror.active_text();
        assert!(
            phase1_text.contains("CPR=1b5b363b313052"),
            "{} wrong DSR/CPR cursor response in:\n{phase1_text}",
            daemon.name
        );
        assert!(
            !phase1_text.contains("ALT_ONLY_TEXT"),
            "{} leaked alt-screen text into primary screen",
            daemon.name
        );

        // Fire 105 rapid drag resizes (simulating live divider drags across narrow/wide widths
        // forcing continuous CJK/emoji/ASCII reflow!).
        let mut total_resized = 0usize;
        for step in 0..105u16 {
            let cols = 22 + ((step * 13) % 95);
            let rows = 12 + ((step * 7) % 28);
            let r = att
                .rpc(json!({
                    "cmd": "resize-attached-view",
                    "surface": surface,
                    "lease": lease,
                    "cols": cols,
                    "rows": rows,
                }))
                .await;
            assert_eq!(
                r["ok"], true,
                "{} resize step {step} failed: {r}",
                daemon.name
            );
            for f in att.take_buffered() {
                if let WireFrame::Json(ref v) = f
                    && v.get("event").and_then(Value::as_str) == Some("resized")
                {
                    total_resized += 1;
                }
                mirror.apply_wire_frame(&f);
            }
        }
        // Settle at final deterministic 64x20 geometry.
        let r_final = att
            .rpc(json!({
                "cmd": "resize-attached-view",
                "surface": surface,
                "lease": lease,
                "cols": 64,
                "rows": 20,
            }))
            .await;
        assert_eq!(r_final["ok"], true);
        total_resized += drain_quiet(&mut att, &mut mirror, Duration::from_millis(120)).await;
        assert!(
            total_resized >= 10,
            "{} emitted too few `resized` events across 105 drag resizes: {total_resized}",
            daemon.name
        );

        // Trigger phase 2 output on the final 64x20 grid.
        let go = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "text": "go\n"}))
            .await;
        assert_eq!(go["ok"], true);
        pump_mirror_until_contains(
            &mut att,
            &mut mirror,
            "@@ORACLE_DONE@@",
            Duration::from_secs(10),
        )
        .await;
        let _ = drain_quiet(&mut att, &mut mirror, Duration::from_millis(150)).await;

        let mirror_digest = mirror.digest();
        assert_eq!(mirror_digest.cols, 64);
        assert_eq!(mirror_digest.rows, 20);

        // Now attach a SECOND viewer in GHOSTSNP snapshot mode (non-counting so grid stays 64x20)
        // and verify READY + raw-DEFLATE history + 2s idle `digest` matches mirror BIT-FOR-BIT!
        let mut snap_att = daemon.connect().await;
        let s_sci = snap_att
            .rpc(json!({
                "cmd": "set-client-info",
                "name": "oracle-snap",
                "kind": "frontend",
                "device_kind": "mac",
                "capabilities": [
                    "view-attachment-lease-v1",
                    "view-attachment-detach-v1",
                    "attach-frames-v1",
                    "shared-sizing-v1",
                ],
            }))
            .await;
        assert_eq!(s_sci["ok"], true);
        let host_ver = cmuxd_term::host_snapshot_version();
        let s_reply = snap_att
            .rpc(json!({
                "cmd": "attach-surface",
                "surface": surface,
                "snapshot": "ghostsnp",
                "snapshot_version": host_ver,
                "snapshot_local_history": true,
            }))
            .await;
        assert_eq!(
            s_reply["ok"], true,
            "{} snapshot attach failed: {s_reply}",
            daemon.name
        );

        let snap_pre = snap_att.take_buffered();
        let ready_ev = snap_pre
            .iter()
            .find_map(|f| match f {
                WireFrame::Json(v)
                    if v.get("event").and_then(Value::as_str) == Some("snapshot")
                        && v.get("phase").and_then(Value::as_str) == Some("ready") =>
                {
                    Some(v.clone())
                }
                _ => None,
            })
            .unwrap_or_else(|| {
                panic!(
                    "{} did not send snapshot READY before attach reply: {snap_pre:?}",
                    daemon.name
                )
            });
        let ready_bytes = B64
            .decode(ready_ev["data"].as_str().expect("ready data"))
            .expect("decode ready b64");
        let (env_ver, _tags) = validate_ghostsnp_ready(&ready_bytes);
        assert_eq!(env_ver, host_ver);
        assert_eq!(ready_ev["cols"], 64);
        assert_eq!(ready_ev["rows"], 20);

        // Emit one live output chunk AFTER snapshot READY so BOTH cmuxd and cmux-tui arm the
        // 2s idle `digest` timer (neither emits redundant digests with zero output since READY!),
        // and pump our byte-mode mirror through that exact same live output!
        let go2 = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "text": "go2\n"}))
            .await;
        assert_eq!(go2["ok"], true);
        pump_mirror_until_contains(
            &mut att,
            &mut mirror,
            "@@LIVE_DONE@@",
            Duration::from_secs(6),
        )
        .await;
        let _ = drain_quiet(&mut att, &mut mirror, Duration::from_millis(150)).await;
        let mirror_digest = mirror.digest();

        // Collect history chunks (if any) AND wait for 2s idle `digest` event!
        let mut saw_digest: Option<Value> = None;
        let mut inflated_history = Vec::new();
        let mut saw_history_done = false;
        let deadline = Instant::now() + Duration::from_secs(7);
        while Instant::now() < deadline {
            let rem = deadline.saturating_duration_since(Instant::now());
            if let Some(WireFrame::Json(ev)) = snap_att.next_frame(rem).await {
                match ev.get("event").and_then(Value::as_str) {
                    Some("snapshot") if ev["phase"] == "history" => {
                        assert_eq!(ev["compression"], "deflate");
                        let raw_bytes = ev["raw_bytes"].as_u64().expect("raw_bytes") as usize;
                        let comp = B64
                            .decode(ev["data"].as_str().expect("history b64"))
                            .expect("decode history");
                        if raw_bytes == 0 {
                            assert!(comp.is_empty(), "zero raw_bytes must have empty data");
                        } else {
                            let plain = inflate_raw_deflate(&comp);
                            assert_eq!(plain.len(), raw_bytes);
                            inflated_history.extend_from_slice(&plain);
                        }
                        if ev["done"] == true {
                            saw_history_done = true;
                        }
                    }
                    Some("digest") => {
                        saw_digest = Some(ev);
                        break;
                    }
                    _ => {}
                }
            }
        }
        if !inflated_history.is_empty() {
            assert!(
                saw_history_done,
                "{} never sent history done=true",
                daemon.name
            );
            let htags = parse_ghostsnp_history_tags(&inflated_history);
            assert!(
                htags.contains(&6),
                "{} inflated history missing FINISH tag (6): {htags:?}",
                daemon.name
            );
        }
        let digest_ev = saw_digest
            .unwrap_or_else(|| panic!("{} did not emit 2s idle `digest` event", daemon.name));
        let daemon_digest = normalize_screen_digest_json(&digest_ev);

        // HARD ORACLE ASSERTION: Byte-mode GhosttyScreen mirror MUST match daemon's own
        // screen_digest BIT-FOR-BIT (every row hash, cursor_x, cursor_y, cols, rows, alt)!
        assert_eq!(
            mirror_digest, daemon_digest,
            "{}: byte-mode GhosttyScreen mirror DIVERGED from daemon screen_digest!",
            daemon.name
        );

        // Verify `LocalReady` is emitted on resize for snapshot_local_history viewer!
        let r_local = att
            .rpc(json!({
                "cmd": "resize-attached-view",
                "surface": surface,
                "lease": lease,
                "cols": 72,
                "rows": 22,
            }))
            .await;
        assert_eq!(r_local["ok"], true);
        let mut saw_local_ready = false;
        let lr_deadline = Instant::now() + Duration::from_secs(4);
        while Instant::now() < lr_deadline {
            let rem = lr_deadline.saturating_duration_since(Instant::now());
            if let Some(WireFrame::Json(ev)) = snap_att.next_frame(rem).await
                && ev["event"] == "snapshot"
                && ev["phase"] == "ready"
                && ev["cols"] == 72
            {
                assert_eq!(ev["rows"], 22);
                assert_eq!(
                    ev.get("history").and_then(Value::as_str),
                    Some("local"),
                    "{} expected LocalReady (history: \"local\") on host resize, got: {ev}",
                    daemon.name
                );
                let hd = ev["history_digest"].as_str().expect("history_digest hex");
                assert!(!hd.is_empty() && hd.bytes().all(|b| b.is_ascii_hexdigit()));
                saw_local_ready = true;
                break;
            }
        }
        assert!(
            saw_local_ready,
            "{} did not emit LocalReady on resize",
            daemon.name
        );

        (mirror_digest, digest_ev)
    }

    #[tokio::test]
    async fn gate1_differential_vt_105_resizes_cpr_dec2026_cjk_ghostsnp_and_digest_parity() {
        let cmuxd = SpawnedDaemon::spawn_cmuxd();
        let (cmuxd_digest, cmuxd_idle_ev) = run_vt_and_resize_scenario(&cmuxd).await;
        cmuxd.shutdown().await;

        if let Some(tui) = SpawnedDaemon::spawn_cmux_tui_if_configured() {
            let (tui_digest, tui_idle_ev) = run_vt_and_resize_scenario(&tui).await;
            tui.shutdown().await;
            assert_eq!(
                cmuxd_digest, tui_digest,
                "DIFFERENTIAL ORACLE MISMATCH: cmuxd vs cmux-tui screen_digest!\ncmuxd: {cmuxd_idle_ev}\ncmux-tui: {tui_idle_ev}"
            );
            assert_eq!(
                cmuxd_idle_ev["sha256"], tui_idle_ev["sha256"],
                "DIFFERENTIAL ORACLE MISMATCH: cmuxd vs cmux-tui GHOSTSNP READY sha256!"
            );
        }
    }

    #[tokio::test]
    async fn gate1_10mib_burst_flood_overflow_snapshot_resync_and_zero_cross_terminal_interference()
    {
        let cmuxd = SpawnedDaemon::spawn_cmuxd();
        let mut ctrl = cmuxd.connect().await;
        let surf_a = create_clean_surface(&mut ctrl, 80, 24).await;
        let surf_b = create_clean_surface(&mut ctrl, 80, 24).await;

        // 1. Attach a FAST reader to terminal B (must stay crisp during terminal A's 10 MiB flood!)
        let mut att_b = cmuxd.connect().await;
        let _ = att_b
            .rpc(json!({"cmd": "set-client-info", "capabilities": ["attach-frames-v1"]}))
            .await;
        let rep_b = att_b
            .rpc(json!({"cmd": "attach-surface", "surface": surf_b, "cols": 80, "rows": 24}))
            .await;
        assert_eq!(rep_b["ok"], true);
        let mut mirror_b = GhosttyMirror::new(80, 24);
        for f in att_b.take_buffered() {
            mirror_b.apply_wire_frame(&f);
        }

        // 2. Attach a SLOW snapshot viewer (tiny 64 KiB backlog) to terminal A — must NEVER drop
        //    silently or disconnect; instead it MUST automatically resync with a fresh READY!
        let mut slow_snap = cmuxd.connect().await;
        let _ = slow_snap
            .rpc(json!({"cmd": "set-client-info", "capabilities": ["attach-frames-v1"]}))
            .await;
        let host_ver = cmuxd_term::host_snapshot_version();
        let rep_snap = slow_snap
            .rpc(json!({
                "cmd": "attach-surface",
                "surface": surf_a,
                "snapshot": "ghostsnp",
                "snapshot_version": host_ver,
                "viewer_backlog_bytes": 65536,
            }))
            .await;
        assert_eq!(rep_snap["ok"], true);
        let _ = slow_snap.take_buffered();

        // 3. Attach a SLOW byte-mode viewer to terminal A — NOT drained during 10 MiB flood ->
        //    MUST receive explicit `overflow` event (ZERO silent drops!).
        let mut slow_byte = cmuxd.connect().await;
        let _ = slow_byte
            .rpc(json!({"cmd": "set-client-info", "capabilities": ["attach-frames-v1"]}))
            .await;
        let rep_slow_byte = slow_byte
            .rpc(json!({"cmd": "attach-surface", "surface": surf_a}))
            .await;
        assert_eq!(rep_slow_byte["ok"], true);
        let _ = slow_byte.take_buffered();

        // 4. Attach a FAST byte-mode viewer to terminal A, actively pumped concurrently in a task!
        let mut fast_a = cmuxd.connect().await;
        let _ = fast_a
            .rpc(json!({"cmd": "set-client-info", "capabilities": ["attach-frames-v1", "terminal-pending-sequence-v1"]}))
            .await;
        let rep_a = fast_a
            .rpc(json!({"cmd": "attach-surface", "surface": surf_a, "cols": 80, "rows": 24}))
            .await;
        assert_eq!(rep_a["ok"], true);
        let lease_a = rep_a["data"]["lease"]
            .as_str()
            .expect("lease_a")
            .to_string();
        let mut mirror_a = GhosttyMirror::new(80, 24);
        for f in fast_a.take_buffered() {
            mirror_a.apply_wire_frame(&f);
        }

        // Pump fast_a continuously in the background while resizing via control socket & flooding!
        let fast_task = tokio::spawn(async move {
            pump_mirror_until_contains(
                &mut fast_a,
                &mut mirror_a,
                "@@FLOOD_END_A@@",
                Duration::from_secs(20),
            )
            .await;
            let _ = drain_quiet(&mut fast_a, &mut mirror_a, Duration::from_millis(150)).await;
            (fast_a, mirror_a)
        });

        // Launch 20 MiB burst on terminal A while NOT reading from slow_byte or slow_snap!
        // (20 MiB exceeds both Linux AF_UNIX kernel socket buffer + 4 MiB byte tap queue!)
        let flood = ctrl
            .rpc(json!({
                "cmd": "send",
                "surface": surf_a,
                "text": "yes FLOOD_LINE_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ | head -c 20971520; printf '\\r\\n%s%s\\r\\n' '@@FLOOD_' 'END_A@@'\n"
            }))
            .await;
        assert_eq!(flood["ok"], true);

        // Concurrently type into terminal B during Terminal A's 10 MiB flood!
        let sb = ctrl
            .rpc(json!({"cmd": "send", "surface": surf_b, "text": "printf '%s%s\\r\\n' 'TERM_B_' 'ALIVE_OK'\n"}))
            .await;
        assert_eq!(sb["ok"], true);

        // Terminal B must respond promptly with zero interference from Terminal A's 10 MiB flood!
        pump_mirror_until_contains(
            &mut att_b,
            &mut mirror_b,
            "TERM_B_ALIVE_OK",
            Duration::from_secs(5),
        )
        .await;
        // Fast viewer A must see @@FLOOD_END_A@@ with ZERO overflow!
        let (mut fast_a, mut mirror_a) = fast_task.await.expect("fast_a task panicked");

        // Slow byte viewer MUST have received explicit `overflow` (never silent drop)!
        let mut saw_overflow = false;
        let mut slow_bytes = 0usize;
        let mut slow_events = Vec::new();
        let ov_dl = Instant::now() + Duration::from_secs(6);
        while Instant::now() < ov_dl {
            let Some(frame) = slow_byte.next_frame(Duration::from_millis(400)).await else {
                break;
            };
            match frame {
                WireFrame::BinaryOutput { payload, .. } => {
                    slow_bytes += payload.len();
                }
                WireFrame::Json(ev) => {
                    if ev["event"] == "overflow" && ev["scope"] == "surface" {
                        saw_overflow = true;
                        break;
                    }
                    slow_events.push(ev["event"].as_str().unwrap_or("?").to_string());
                }
            }
        }
        assert!(
            saw_overflow,
            "slow byte viewer did NOT receive explicit `overflow` during 20 MiB flood! (received {slow_bytes} bytes, events={slow_events:?})"
        );

        // Now fire concurrent resizes + follow-up output and verify fast_a + slow_snap resync
        // settle to the exact same BIT-FOR-BIT screen_digest!
        for (cols, rows) in [(90, 28), (70, 22), (80, 24)] {
            let r = ctrl
                .rpc(json!({
                    "cmd": "resize-attached-view",
                    "surface": surf_a,
                    "lease": lease_a,
                    "cols": cols,
                    "rows": rows,
                }))
                .await;
            assert_eq!(r["ok"], true);
        }
        let _ = ctrl
            .rpc(json!({
                "cmd": "send",
                "surface": surf_a,
                "text": "printf '%s%s\\r\\n' '@@AFTER_RESIZE_' 'OK@@'\n"
            }))
            .await;
        pump_mirror_until_contains(
            &mut fast_a,
            &mut mirror_a,
            "@@AFTER_RESIZE_OK@@",
            Duration::from_secs(5),
        )
        .await;
        let _ = drain_quiet(&mut fast_a, &mut mirror_a, Duration::from_millis(200)).await;
        let fast_a_digest = mirror_a.digest();

        // Drain slow_snap: it MUST receive a READY resync from the flood + resizes, then send one
        // tiny follow-up byte if needed after READY so the 2s idle digest fires!
        let mut resync_readies = 0usize;
        let mut slow_digest: Option<Value> = None;
        let mut nudged = false;
        let dl = Instant::now() + Duration::from_secs(10);
        while Instant::now() < dl {
            let rem = dl.saturating_duration_since(Instant::now());
            let step = rem.min(Duration::from_millis(300));
            let Some(frame) = slow_snap.next_frame(step).await else {
                if !nudged && resync_readies >= 1 {
                    nudged = true;
                    let _ = ctrl
                        .rpc(json!({"cmd": "send", "surface": surf_a, "text": "printf '%s%s\\r\\n' '@@DIGEST_' 'ARM@@'\n"}))
                        .await;
                    pump_mirror_until_contains(
                        &mut fast_a,
                        &mut mirror_a,
                        "@@DIGEST_ARM@@",
                        Duration::from_secs(5),
                    )
                    .await;
                    let _ =
                        drain_quiet(&mut fast_a, &mut mirror_a, Duration::from_millis(150)).await;
                }
                continue;
            };
            if let WireFrame::Json(ev) = frame {
                if ev["event"] == "snapshot" && ev["phase"] == "ready" {
                    resync_readies += 1;
                } else if ev["event"] == "digest" {
                    slow_digest = Some(ev);
                    break;
                }
            }
        }
        assert!(
            resync_readies >= 1,
            "slow snapshot viewer must have received a READY resync after flood + resizes"
        );
        let slow_d = normalize_screen_digest_json(&slow_digest.expect("slow snapshot idle digest"));
        let fast_a_digest = if nudged {
            mirror_a.digest()
        } else {
            fast_a_digest
        };
        assert_eq!(
            fast_a_digest, slow_d,
            "fast byte viewer mirror diverged from daemon digest after 10 MiB flood + concurrent resizes!"
        );

        cmuxd.shutdown().await;
    }

    #[tokio::test]
    async fn gate1_shared_sizing_hidden_visibility_cell_pixels_keys_paste_colors_scrollback_and_capabilities()
     {
        let cmuxd = SpawnedDaemon::spawn_cmuxd();
        let mut ctrl = cmuxd.connect().await;

        // 1. Capability honesty audit: zero unimplemented fake stubs advertised!
        let ident = ctrl.rpc(json!({"cmd": "identify"})).await;
        let caps: Vec<&str> = ident["data"]["capabilities"]
            .as_array()
            .expect("caps")
            .iter()
            .filter_map(Value::as_str)
            .collect();
        for forbidden_stub in [
            "terminal-reap-v1",
            "terminal-reaper-active-v1",
            "notification-ack-v1",
            "tab-restart-v1",
            "split-client-keys-v1",
            "split-before-v1",
            "split-around-v1",
            "tree-selection-deltas-v1",
        ] {
            assert!(
                !caps.contains(&forbidden_stub),
                "HONESTY AUDIT FAILED: unimplemented capability `{forbidden_stub}` advertised!"
            );
        }
        for required_real in [
            "shared-sizing-v1",
            "open-device-kinds-v1",
            "attach-visibility-v1",
            "terminal-snapshot-v1",
            "terminal-snapshot-history-v1",
            "terminal-snapshot-local-history-v1",
            "terminal-pending-sequence-v1",
            "terminal-color-overrides-v1",
            "send-key-v1",
            "send-typed-submit-v1",
            "launch-snapshot-v1",
            "launch-snapshot-flush-v1",
        ] {
            assert!(
                caps.contains(&required_real),
                "missing real capability `{required_real}` in {caps:?}"
            );
        }

        // Unimplemented commands must return method_not_found, NEVER fake ok({})!
        for removed_stub in [
            "ack-tab-notifications",
            "set-terminal-keep",
            "set-tab-pinned",
            "apps-provider-register",
        ] {
            let r = ctrl.rpc(json!({"cmd": removed_stub})).await;
            assert_eq!(
                r["ok"], false,
                "HONESTY AUDIT FAILED: removed stub `{removed_stub}` returned ok: {r}"
            );
        }

        let surface = create_clean_surface(&mut ctrl, 80, 24).await;

        // 2. Split + persistent resize-split ratio in get-tree!
        let sp = ctrl.rpc(json!({"cmd": "split", "dir": "right"})).await;
        assert_eq!(sp["ok"], true);
        let rs = ctrl
            .rpc(json!({"cmd": "resize-split", "split": 1, "ratio": 0.35}))
            .await;
        assert_eq!(rs["ok"], true);
        let tree = ctrl.rpc(json!({"cmd": "get-tree"})).await;
        let ratio = tree["data"]["workspaces"][0]["screens"][0]["layout"]["ratio"]
            .as_f64()
            .expect("layout ratio");
        assert!((ratio - 0.35).abs() < 0.01, "expected 0.35, got {ratio}");

        // 3. set-cell-pixels + get-cell-pixels round-trip!
        let cp = ctrl
            .rpc(json!({"cmd": "set-cell-pixels", "width_px": 11, "height_px": 23}))
            .await;
        assert_eq!(cp["ok"], true);
        let gp = ctrl.rpc(json!({"cmd": "get-cell-pixels"})).await;
        assert_eq!(gp["data"]["width_px"], 11);
        assert_eq!(gp["data"]["height_px"], 23);

        // 4. Multi-viewer shared sizing (`mac` 110x32 vs `ios` 50x18) + hidden visibility batching!
        let mut mac = cmuxd.connect().await;
        let _ = mac
            .rpc(json!({
                "cmd": "set-client-info",
                "device_kind": "mac",
                "device_name": "MacBook",
                "capabilities": ["shared-sizing-v1", "open-device-kinds-v1", "terminal-color-overrides-v1"],
            }))
            .await;
        let mac_att = mac
            .rpc(json!({"cmd": "attach-surface", "surface": surface, "cols": 110, "rows": 32}))
            .await;
        assert_eq!(mac_att["ok"], true);
        assert_eq!(mac_att["data"]["size_state"]["cols"], 110);
        assert_eq!(mac_att["data"]["size_state"]["rows"], 32);
        let _ = mac.take_buffered();

        let mut ios = cmuxd.connect().await;
        let _ = ios
            .rpc(json!({
                "cmd": "set-client-info",
                "device_kind": "ios",
                "device_name": "iPhone",
                "capabilities": ["shared-sizing-v1", "open-device-kinds-v1"],
            }))
            .await;
        let host_ver = cmuxd_term::host_snapshot_version();
        let ios_att = ios
            .rpc(json!({
                "cmd": "attach-surface",
                "surface": surface,
                "cols": 50,
                "rows": 18,
                "snapshot": "ghostsnp",
                "snapshot_version": host_ver,
            }))
            .await;
        assert_eq!(ios_att["ok"], true);
        let ios_lease = ios_att["data"]["lease"]
            .as_str()
            .expect("ios lease")
            .to_string();
        assert_eq!(ios_att["data"]["size_state"]["cols"], 50);
        assert_eq!(ios_att["data"]["size_state"]["rows"], 18);
        let _ = ios.take_buffered();

        // Passive non-owner resize-attached-view under `latest` MUST NOT steal the grid!
        let pol_latest = ctrl
            .rpc(
                json!({"cmd": "set-size-policy", "surface": surface, "policy": {"mode": "latest"}}),
            )
            .await;
        assert_eq!(pol_latest["ok"], true);
        let claim_mac = mac
            .rpc(json!({"cmd": "set-client-sizing", "surface": surface, "enabled": true, "exclusive": true}))
            .await;
        assert_eq!(claim_mac["ok"], true);
        let passive_ios = ios
            .rpc(json!({
                "cmd": "resize-attached-view",
                "surface": surface,
                "lease": ios_lease,
                "cols": 48,
                "rows": 16,
            }))
            .await;
        assert_eq!(passive_ios["ok"], true);
        let st_latest = ctrl
            .rpc(json!({"cmd": "get-size-state", "surface": surface}))
            .await;
        assert_eq!(
            st_latest["data"]["state"]["cols"], 110,
            "passive non-owner resize-attached-view must not steal latest grid: {st_latest}"
        );
        assert_eq!(st_latest["data"]["state"]["rows"], 32);
        let pol_back = ctrl
            .rpc(json!({"cmd": "set-size-policy", "surface": surface, "policy": {"mode": "smallest"}}))
            .await;
        assert_eq!(pol_back["ok"], true);

        // Hide iOS viewer (`set-size-counts: false` + `set-attach-visibility: false`):
        // Grid MUST return to Mac (110x32) and iOS output must be held until visible: true!
        let sc = ios
            .rpc(json!({
                "cmd": "set-size-counts",
                "surface": surface,
                "lease": ios_lease,
                "counts": false,
            }))
            .await;
        assert_eq!(sc["ok"], true);
        let vis_off = ios
            .rpc(json!({"cmd": "set-attach-visibility", "surface": surface, "visible": false}))
            .await;
        assert_eq!(vis_off["data"]["viewers"], 1);

        let st = ctrl
            .rpc(json!({"cmd": "get-size-state", "surface": surface}))
            .await;
        assert_eq!(st["data"]["state"]["cols"], 110);
        assert_eq!(st["data"]["state"]["rows"], 32);

        // Drain any pending history/events on iOS, then send output: while hidden it's batched;
        // flipping visible: true flushes immediately!
        while ios.next_frame(Duration::from_millis(80)).await.is_some() {}
        let _ = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "text": "printf 'HIDDEN_FLUSH_OK\\r\\n'\n"}))
            .await;
        let vis_on = ios
            .rpc(json!({"cmd": "set-attach-visibility", "surface": surface, "visible": true}))
            .await;
        assert_eq!(vis_on["data"]["viewers"], 1);
        let mut saw_hidden_flush = false;
        let dl = Instant::now() + Duration::from_secs(3);
        while Instant::now() < dl {
            if let Some(WireFrame::Json(ev)) = ios.next_frame(Duration::from_millis(250)).await
                && ev["event"] == "output"
                && let Some(d) = ev["data"].as_str()
                && String::from_utf8_lossy(&B64.decode(d).unwrap_or_default())
                    .contains("HIDDEN_FLUSH_OK")
            {
                saw_hidden_flush = true;
                break;
            }
        }
        assert!(
            saw_hidden_flush,
            "hidden snapshot batch did not flush on visible: true"
        );

        // 5. snapshot-request throttle/collapse semantics!
        let sr1 = ios
            .rpc(json!({"cmd": "snapshot-request", "surface": surface, "request_id": "req-1", "reason": "test"}))
            .await;
        assert_eq!(sr1["ok"], true);
        let status1 = sr1["data"]["status"].as_str().unwrap_or("");
        assert!(
            matches!(status1, "accepted" | "snapshot_throttled"),
            "unexpected snapshot-request status: {sr1}"
        );
        let sr2 = ios
            .rpc(json!({"cmd": "snapshot-request", "surface": surface, "request_id": "req-2"}))
            .await;
        assert_eq!(sr2["data"]["status"], "collapsed");

        // 6. set-default-colors + DECSCUSR + OSC 10/11 color propagation!
        let dc = ctrl
            .rpc(json!({
                "cmd": "set-default-colors",
                "fg": "#d0d0d0",
                "bg": "#101018",
                "cursor": "#ff8800",
                "cursor_style": "bar",
                "cursor_blink": false,
            }))
            .await;
        assert_eq!(dc["ok"], true);
        let vt = ctrl
            .rpc(json!({"cmd": "vt-state", "surface": surface}))
            .await;
        assert_eq!(vt["data"]["colors"]["fg"], "#d0d0d0");
        assert_eq!(vt["data"]["colors"]["bg"], "#101018");
        assert_eq!(vt["data"]["colors"]["cursor"], "#ff8800");
        assert_eq!(vt["data"]["colors"]["cursor_style"], "bar");
        assert_eq!(vt["data"]["colors"]["cursor_blink"], false);

        // 7. send-key (KeyEncoder) + bracketed paste + send {key} dedup + styled scrollback + clear-history!
        let k1 = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "key": "idem-key-1", "text": "printf '%s%s\\r\\n' 'IDEM_' 'ONCE'\n"}))
            .await;
        assert_eq!(k1["ok"], true);
        let k2 = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "key": "idem-key-1", "text": "printf '%s%s\\r\\n' 'IDEM_' 'TWICE_BUG'\n"}))
            .await;
        assert_eq!(k2["ok"], true);

        let sk = ctrl
            .rpc(json!({
                "cmd": "send-key",
                "surface": surface,
                "keys": ["enter"],
            }))
            .await;
        assert_eq!(sk["ok"], true);

        // Generate 120 lines of scrollback (above the 32-row active viewport -> >= 80 scrollback rows),
        // verify IDEM_ONCE present and IDEM_TWICE_BUG absent, read styled scrollback, then clear-history!
        let _ = ctrl
            .rpc(json!({
                "cmd": "send",
                "surface": surface,
                "text": "i=1; while [ $i -le 120 ]; do printf '\\033[32mSCROLL_%03d\\033[0m\\r\\n' $i; i=$((i+1)); done; printf '%s%s\\r\\n' '@@SCROLL_' 'READY@@'\n"
            }))
            .await;
        let dl = Instant::now() + Duration::from_secs(6);
        loop {
            let rs = ctrl
                .rpc(json!({"cmd": "read-screen", "surface": surface}))
                .await;
            let txt = rs["data"]["text"].as_str().unwrap_or("");
            assert!(
                !txt.contains("IDEM_TWICE_BUG"),
                "send {{key}} failed to deduplicate retry!"
            );
            if txt.contains("@@SCROLL_READY@@") {
                break;
            }
            assert!(
                Instant::now() < dl,
                "timed out waiting for scrollback generation"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let sb_before = ctrl
            .rpc(json!({"cmd": "read-scrollback", "surface": surface, "limit": 200}))
            .await;
        assert_eq!(sb_before["ok"], true);
        let total_before = sb_before["data"]["total"].as_u64().expect("total");
        assert!(
            total_before >= 60,
            "expected >= 60 scrollback rows, got {total_before}"
        );
        let rows = sb_before["data"]["rows"]
            .as_array()
            .expect("scrollback rows");
        assert!(!rows.is_empty());
        assert!(rows[0]["runs"].is_array());
        assert!(sb_before["data"]["epoch"].as_u64().is_some());

        // Send exact Swift `ClearHistoryRequest(surface:, fallbackKey: .command("k"))` wire payload!
        let ch = ctrl
            .rpc(json!({
                "cmd": "clear-history",
                "surface": surface,
                "fallback_key": {
                    "key": "k",
                    "mods": {
                        "shift": false, "control": false, "alt": false,
                        "super": true, "caps_lock": false, "num_lock": false,
                    },
                    "consumed_mods": {
                        "shift": false, "control": false, "alt": false,
                        "super": false, "caps_lock": false, "num_lock": false,
                    },
                    "utf8": "",
                    "unshifted_codepoint": "k",
                    "action": "press",
                    "macos_option_as_alt": true,
                },
            }))
            .await;
        assert_eq!(
            ch["ok"], true,
            "clear-history with Cmd-K fallback_key failed: {ch}"
        );
        let sb_after = ctrl
            .rpc(json!({"cmd": "read-scrollback", "surface": surface, "limit": 200}))
            .await;
        let total_after = sb_after["data"]["total"]
            .as_u64()
            .expect("total after clear");
        assert!(
            total_after < total_before,
            "clear-history did not shrink scrollback: before={total_before} after={total_after}"
        );

        // 8. Bracketed paste wrapping + spoofed ESC[201~ sanitization!
        let _ = ctrl
            .rpc(json!({
                "cmd": "send",
                "surface": surface,
                "text": "printf '\\033[?2004h'; stty -echo raw; dd bs=1 count=20 2>/dev/null | od -An -tx1 | tr -d ' \\n' > /tmp/cmuxd_paste_check; stty sane; printf 'PASTE=%s\\r\\n' \"$(cat /tmp/cmuxd_paste_check)\"\n"
            }))
            .await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        let p_res = ctrl
            .rpc(json!({
                "cmd": "send",
                "surface": surface,
                "paste": true,
                "text": "AB\x1b[201~CD",
            }))
            .await;
        assert_eq!(p_res["ok"], true);
        // Send padding so dd completes even though spoofed ESC[201~ (6 bytes) was stripped:
        // Wrapped payload is "\x1b[200~ABCD\x1b[201~" (16 bytes) + 4 pad bytes = 20 bytes!
        let _ = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "text": "ZZZZ"}))
            .await;
        let dl_p = Instant::now() + Duration::from_secs(4);
        loop {
            let rs = ctrl
                .rpc(json!({"cmd": "read-screen", "surface": surface}))
                .await;
            let txt = rs["data"]["text"].as_str().unwrap_or("");
            // Expected hex of "\x1b[200~ABCD\x1b[201~ZZZZ":
            // 1b5b3230307e 41424344 1b5b3230317e 5a5a5a5a
            if txt.contains("PASTE=1b5b3230307e414243441b5b3230317e5a5a5a5a") {
                break;
            }
            assert!(
                Instant::now() < dl_p,
                "bracketed paste failed or did not strip spoofed ESC[201~]:\n{txt}"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        // 9. move-tab-to-workspace (new workspace) + close-tabs rejects unknown/already-closed surface!
        let tree_before = ctrl.rpc(json!({"cmd": "list-workspaces"})).await;
        let old_ws = tree_before["data"]["workspaces"][0]["id"]
            .as_u64()
            .expect("old workspace id");
        let mv = ctrl
            .rpc(json!({"cmd": "move-tab-to-workspace", "surface": surface, "workspace": Value::Null}))
            .await;
        assert_eq!(mv["ok"], true, "move-tab-to-workspace failed: {mv}");
        assert_eq!(mv["data"]["moved"], true);
        let moved_ws = mv["data"]["workspace"].as_u64().expect("moved workspace");
        assert_ne!(
            moved_ws, old_ws,
            "move-tab-to-workspace with workspace: null must create a NEW workspace"
        );
        let cl_ws = ctrl
            .rpc(json!({"cmd": "close-workspace", "workspace": moved_ws, "end_terminals": true}))
            .await;
        assert_eq!(cl_ws["ok"], true);
        let cl_again = ctrl
            .rpc(json!({"cmd": "close-tabs", "surfaces": [surface]}))
            .await;
        assert_eq!(
            cl_again["ok"], false,
            "close-tabs on already-closed surface must return error: {cl_again}"
        );

        cmuxd.shutdown().await;
    }

    async fn run_mid_escape_pending_sequence_resize(daemon: &SpawnedDaemon) -> ScreenDigestData {
        let mut ctrl = daemon.connect().await;
        let surface = create_clean_surface(&mut ctrl, 80, 24).await;

        let mut att = daemon.connect().await;
        let _ = att
            .rpc(json!({
                "cmd": "set-client-info",
                "capabilities": [
                    "view-attachment-lease-v1",
                    "view-attachment-detach-v1",
                    "attach-frames-v1",
                    "terminal-pending-sequence-v1",
                    "shared-sizing-v1",
                ],
            }))
            .await;
        let rep = att
            .rpc(json!({"cmd": "attach-surface", "surface": surface, "cols": 80, "rows": 24}))
            .await;
        assert_eq!(rep["ok"], true);
        let lease = rep["data"]["lease"].as_str().expect("lease").to_string();
        let mut mirror = GhosttyMirror::new(80, 24);
        for f in att.take_buffered() {
            mirror.apply_wire_frame(&f);
        }

        // Write an UNFINISHED CSI SGR sequence (`\x1b[38;2;255;`), wait on read (with -echo so tty
        // input echo doesn't inject bytes into the unfinished escape sequence!), then finish `128;0mAFTER_SPLIT\x1b[0m`
        let script = concat!(
            "exec /bin/sh -c '",
            "stty -echo;",
            "printf \"\\033c\\033[2J\\033[HBEFORE_SPLIT\\r\\n\";",
            "printf \"%s%s\" \"@@PRE_\" \"SPLIT@@\";",
            "printf \"\\033[38;2;255;\";",
            "read _cont;",
            "printf \"128;0mAFTER_SPLIT\\033[0m\\r\\n%s%s\\r\\n\" \"@@POST_\" \"SPLIT@@\";",
            "sleep 30",
            "'\n"
        );
        let _ = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "text": script}))
            .await;
        pump_mirror_until_contains(
            &mut att,
            &mut mirror,
            "@@PRE_SPLIT@@",
            Duration::from_secs(6),
        )
        .await;
        // Let the unfinished `\x1b[38;2;255;` bytes settle inside Ghostty's parser!
        let _ = drain_quiet(&mut att, &mut mirror, Duration::from_millis(120)).await;

        // Resize RIGHT IN THE MIDDLE of the unfinished CSI sequence!
        let r = att
            .rpc(json!({
                "cmd": "resize-attached-view",
                "surface": surface,
                "lease": lease,
                "cols": 60,
                "rows": 20,
            }))
            .await;
        assert_eq!(r["ok"], true);
        let mut saw_pending = false;
        let dl = Instant::now() + Duration::from_secs(3);
        while Instant::now() < dl {
            let Some(frame) = att.next_frame(Duration::from_millis(150)).await else {
                break;
            };
            if let WireFrame::Json(ref ev) = frame
                && ev["event"] == "resized"
                && let Some(p) = ev.get("pending").and_then(Value::as_str)
            {
                let decoded = B64.decode(p).expect("pending b64");
                assert_eq!(
                    decoded, b"\x1b[38;2;255;",
                    "{} wrong pending sequence bytes: {:?}",
                    daemon.name, decoded
                );
                saw_pending = true;
            }
            mirror.apply_wire_frame(&frame);
        }
        assert!(
            saw_pending,
            "{} did not preserve unfinished CSI sequence in `resized.pending`!",
            daemon.name
        );

        // Resume the second half of the escape sequence (`128;0mAFTER_SPLIT`) — must render cleanly
        // with NO literal `128;0m` garbage leaked onto the screen!
        let _ = ctrl
            .rpc(json!({"cmd": "send", "surface": surface, "text": "go\n"}))
            .await;
        pump_mirror_until_contains(
            &mut att,
            &mut mirror,
            "@@POST_SPLIT@@",
            Duration::from_secs(6),
        )
        .await;
        let _ = drain_quiet(&mut att, &mut mirror, Duration::from_millis(150)).await;
        let txt = mirror.active_text();
        assert!(
            txt.contains("AFTER_SPLIT") && !txt.contains("128;0m"),
            "{} corrupted mid-escape-sequence resume:\n{txt}",
            daemon.name
        );
        mirror.digest()
    }

    #[tokio::test]
    async fn gate1_mid_escape_sequence_pending_resize_differential_parity() {
        let cmuxd = SpawnedDaemon::spawn_cmuxd();
        let d_cmuxd = run_mid_escape_pending_sequence_resize(&cmuxd).await;
        cmuxd.shutdown().await;

        if let Some(tui) = SpawnedDaemon::spawn_cmux_tui_if_configured() {
            let d_tui = run_mid_escape_pending_sequence_resize(&tui).await;
            tui.shutdown().await;
            assert_eq!(
                d_cmuxd, d_tui,
                "DIFFERENTIAL ORACLE MISMATCH on mid-escape-sequence resize!"
            );
        }
    }
}
