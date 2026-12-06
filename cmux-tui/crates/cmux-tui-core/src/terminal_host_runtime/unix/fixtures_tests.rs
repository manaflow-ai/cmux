//! Shared Unix terminal-host test fixtures (`record_fixture`, `input_ack_surface_fixture`),
//! in a `*_tests.rs` file so `crash_ratchet` does not count test-only unwraps as daemon code.

use super::*;

pub fn record_fixture(name: &str) -> (PathBuf, TerminalHostRecord, sys::HostLivenessLease) {
    let root = std::env::temp_dir().join(format!(
        "cmux-host-record-{name}-{}-{}",
        std::process::id(),
        RECORD_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    prepare_private_dir(&root).unwrap();
    let terminal_id = TerminalId::random().unwrap();
    let incarnation = HostIncarnation::random().unwrap();
    let owner = CapabilityToken::random().unwrap();
    let nonce = CapabilityToken::random().unwrap();
    let terminal_hex = terminal_id.to_hex();
    let uid = fs::metadata(&root).unwrap().uid();
    let record = TerminalHostRecord {
        record_version: HOST_RECORD_VERSION,
        terminal_id: terminal_hex.clone(),
        incarnation: incarnation.to_hex(),
        endpoint: format!("/tmp/cmux-th-{uid}/{terminal_hex}.sock"),
        owner_token: encode_hex(owner.as_bytes()),
        host_pid: std::process::id(),
        host_start_nonce: encode_hex(nonce.as_bytes()),
        workspace_key: String::new(),
        supports_set_defaults: true,
        supports_clear_history: true,
        supports_terminate_ack: true,
        supports_input_ack: true,
        supports_terminal_metadata: true,
        supports_clipboard_read: false,
        supports_viewer_size_priority: true,
        supports_pty_custody: false,
        supports_program_status: false,
        supports_shell_activity: false,
        orphan_grace_secs: None,
    };
    let record_path = record.record_path(&root);
    let lease = sys::HostLivenessLease::acquire_deferring_sync(liveness_path(&record_path, &record))
        .unwrap()
        .0;
    write_record(&record_path, &record).unwrap();
    (record_path, record, lease)
}

pub(in super::super) fn test_kitty_state() -> KittyReplayState {
    KittyReplayState {
        limits: KittyGraphicsLimits { image_bytes: 1, inflight_bytes: 2, images: 3, placements: 4 },
        replay_cursor_offset: 0,
        replay_next_image_ids: KittyImageIdCursors { primary: 5, alternate: 7 },
        next_image_ids: KittyImageIdCursors { primary: 6, alternate: 8 },
    }
}

pub fn input_ack_surface_fixture() -> (HostAttachment, UnixStream) {
    let terminal_id = TerminalId::random().unwrap();
    let incarnation = HostIncarnation::random().unwrap();
    let owner = CapabilityToken::random().unwrap();
    let nonce = CapabilityToken::random().unwrap();
    let record = TerminalHostRecord {
        record_version: HOST_RECORD_VERSION,
        terminal_id: terminal_id.to_hex(),
        incarnation: incarnation.to_hex(),
        endpoint: "/tmp/cmux-input-ack-surface-test.sock".into(),
        owner_token: encode_hex(owner.as_bytes()),
        host_pid: std::process::id(),
        host_start_nonce: encode_hex(nonce.as_bytes()),
        workspace_key: String::new(),
        supports_set_defaults: false,
        supports_clear_history: false,
        supports_terminate_ack: false,
        supports_input_ack: true,
        supports_terminal_metadata: false,
        supports_clipboard_read: false,
        supports_viewer_size_priority: false,
        supports_pty_custody: false,
        supports_program_status: false,
        supports_shell_activity: false,
        orphan_grace_secs: None,
    };
    let record_path = std::env::temp_dir().join(format!(
        "cmux-input-ack-surface-{}-{}.json",
        std::process::id(),
        RECORD_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    let (client, host) = UnixStream::pair().unwrap();
    let reader = client.try_clone().unwrap();
    let attachment = HostAttachment {
        record,
        record_path,
        snapshot: HostSnapshot {
            cols: 80,
            rows: 24,
            cell_pixels: DEFAULT_CELL_PIXELS,
            replay: Vec::new(),
            kitty_image_aliases: Vec::new(),
            kitty_state: test_kitty_state(),
            sequence_boundary: 0,
            colors: TerminalColorOverrides::default(),
            pid: None,
            command: Vec::new(),
            cwd: None,
            osc_progress: String::new(),
            program_status: None,
            shell_activity: None,
        },
        protocol_version: PROTOCOL_VERSION,
        smart_renderer: false,
        reader: Some(reader),
        writer: Arc::new(Mutex::new(client)),
        control_responses: Arc::new(ControlResponses::new()),
        next_request: AtomicU64::new(2),
        viewer_size: Mutex::new(None),
        viewer_size_acks: false,
        launch_process: None,
        launch_activation_pending: false,
        pty_custody: None,
        input_order: None,
        input_room: Default::default(),
    };
    (attachment, host)
}
