use super::*;

fn database(name: &str) -> (PathBuf, Connection) {
    let dir = std::env::temp_dir().join(format!("wal-durability-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("r.sqlite");
    let connection = Connection::open(&path).unwrap();
    connection
        .execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; CREATE TABLE t(v);")
        .unwrap();
    (dir, connection)
}

#[test]
fn every_commit_is_counted_and_flushed() {
    let (dir, connection) = database("count");
    let durability = WalDurability::attach(&connection, &dir.join("r.sqlite"), None, false);
    connection.execute("INSERT INTO t VALUES (1)", []).unwrap();
    connection.execute("INSERT INTO t VALUES (2)", []).unwrap();
    durability.wait_durable();
    assert_eq!(durability.counts(), (2, 2));
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn each_commit_counts_the_wal_frame_bytes_it_appended() {
    let (dir, connection) = database("frame-bytes");
    let durability = WalDurability::attach(&connection, &dir.join("r.sqlite"), None, false);
    let page: i64 = connection.query_row("PRAGMA page_size", [], |row| row.get(0)).unwrap();
    let page = u64::try_from(page).unwrap();
    let frame = page + WAL_FRAME_HEADER_BYTES;
    // The first counted commit also counts the frames already in the WAL (here the CREATE TABLE): a reader
    // takes differences.
    connection.execute("INSERT INTO t VALUES (0)", []).unwrap();
    let base = durability.wal_frame_bytes();
    connection.execute("INSERT INTO t VALUES (1)", []).unwrap();
    let small = durability.wal_frame_bytes() - base;
    assert!(
        small >= frame && small <= 3 * frame,
        "a one-row commit appended {small} bytes ({frame} per frame)"
    );
    // A 256 KiB value: overflow pages, so at least its size in frames.
    connection.execute("INSERT INTO t VALUES (?1)", [vec![7u8; 256 * 1024]]).unwrap();
    let large = durability.wal_frame_bytes() - base - small;
    assert!(
        large >= 256 * 1024 && large <= 256 * 1024 + 16 * frame,
        "a 256 KiB commit appended {large} bytes"
    );
    // The same small commit again appends about what the first one did, not the WAL so far.
    let before = durability.wal_frame_bytes();
    connection.execute("INSERT INTO t VALUES (2)", []).unwrap();
    let again = durability.wal_frame_bytes() - before;
    assert!(again >= frame && again <= 3 * frame, "a second one-row commit appended {again} bytes");
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn an_answered_request_syncs_nothing_until_a_checkpoint_or_close() {
    let (dir, connection) = database("share");
    let durability = WalDurability::attach(&connection, &dir.join("r.sqlite"), None, false);
    for value in 0..5 {
        connection.execute("INSERT INTO t VALUES (?1)", [value]).unwrap();
    }
    durability.request_flush();
    std::thread::sleep(Duration::from_millis(50));
    assert_eq!(durability.counts(), (5, 0), "a small WAL was synced after a reply");
    durability.wait_durable();
    assert_eq!(durability.counts(), (5, 5));
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_commit_does_not_wait_for_a_slow_flush() {
    let (dir, connection) = database("slow");
    let durability = WalDurability::attach(
        &connection,
        &dir.join("r.sqlite"),
        Some(Duration::from_millis(300)),
        false,
    );
    let started = std::time::Instant::now();
    connection.execute("INSERT INTO t VALUES (1)", []).unwrap();
    assert!(started.elapsed() < Duration::from_millis(100));
    durability.wait_durable();
    assert!(started.elapsed() >= Duration::from_millis(300));
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_syncer_checkpoints_a_large_wal_and_commits_never_do() {
    let (dir, connection) = database("checkpoint");
    let durability = WalDurability::attach(&connection, &dir.join("r.sqlite"), None, false);
    let blob = vec![7u8; 64 * 1024];
    for _ in 0..CHECKPOINT_BYTES / blob.len() as u64 + 8 {
        connection.execute("INSERT INTO t VALUES (?1)", [&blob]).unwrap();
    }
    // A reply is out: the syncer looks at the WAL and checkpoints it.
    durability.request_flush();
    // The checkpoint follows the flush on the syncer thread.
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let db_len = loop {
        let db_len = std::fs::metadata(dir.join("r.sqlite")).unwrap().len();
        if db_len > 4 * 1024 * 1024 || std::time::Instant::now() > deadline {
            break db_len;
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    assert!(db_len > 4 * 1024 * 1024, "the database file is {db_len} bytes: no checkpoint ran");
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

/// SQLite keeps the WAL file's size when the WAL restarts from its first
/// frame (it cuts the file back only to `journal_size_limit`, 64 MiB), so
/// a WAL that passed the checkpoint size once kept a file above it for
/// good, and the syncer, which read the file's size, ran a checkpoint
/// (two fsyncs and a copy into the database) after every answered
/// request. One 10.8 GB registry: about 0.36 MiB written per commit that
/// appended about 60 KB of frames, 1,881 commits in ten minutes
/// (2026-11-12).
#[test]
fn a_wal_file_that_kept_its_size_is_not_checkpointed_after_every_request() {
    let (dir, connection) = database("kept-size");
    let path = dir.join("r.sqlite");
    let durability = WalDurability::attach(&connection, &path, None, false);
    // Commits of twice the checkpoint size: the WAL passes it once.
    let blob = vec![7u8; 64 * 1024];
    let fill = 2 * CHECKPOINT_BYTES / blob.len() as u64;
    for _ in 0..fill {
        connection.execute("INSERT INTO t VALUES (?1)", [&blob]).unwrap();
    }
    let large = durability.checkpoints_after_flush();
    assert!(large >= 1, "a WAL of twice the checkpoint size was not checkpointed");
    // The next commit restarts the WAL from its first frame; the file keeps its size.
    connection.execute("INSERT INTO t VALUES (0)", []).unwrap();
    let file = std::fs::metadata(dir.join("r.sqlite-wal")).unwrap().len();
    assert!(file > CHECKPOINT_BYTES, "the restarted WAL file is {file} bytes");
    // 100 answered requests of one small commit each: far under the checkpoint size, and no quiet period.
    for value in 1..=100 {
        connection.execute("INSERT INTO t VALUES (?1)", [value]).unwrap();
        durability.checkpoints_after_flush();
    }
    let ran = durability.checkpoints_after_flush() - large;
    assert!(
        ran <= 1,
        "100 one-row requests ran {ran} checkpoints of a WAL that held under 1 MiB of \
             frames (its file kept {file} bytes)"
    );
    // A WAL that fills again is still checkpointed.
    for _ in 0..fill {
        connection.execute("INSERT INTO t VALUES (?1)", [&blob]).unwrap();
    }
    let again = durability.checkpoints_after_flush() - large - ran;
    assert!(again >= 1, "a WAL that filled again was not checkpointed");
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Commits about one and a half [`WAL_SIZE_LIMIT_BYTES`] while a reader
/// holds its snapshot, as a long read of the registry does: no checkpoint
/// can copy past it. Returns the pinned WAL's size after the reader ended.
fn grow_a_pinned_wal(path: &Path, connection: &Connection, durability: &WalDurability) -> u64 {
    let reader = Connection::open(path).unwrap();
    reader.execute_batch("BEGIN").unwrap();
    let _: i64 = reader.query_row("SELECT COUNT(*) FROM t", [], |row| row.get(0)).unwrap();
    let blob = vec![7u8; 64 * 1024];
    let commits = (WAL_SIZE_LIMIT_BYTES * 3 / 2) / blob.len() as u64;
    for commit in 0..commits {
        connection.execute("INSERT INTO t VALUES (?1)", [&blob]).unwrap();
        if commit % 64 == 0 {
            durability.request_flush();
        }
    }
    durability.wait_durable();
    reader.execute_batch("COMMIT").unwrap();
    let mut wal = path.as_os_str().to_owned();
    wal.push("-wal");
    let pinned = std::fs::metadata(PathBuf::from(wal)).unwrap().len();
    assert!(pinned > WAL_SIZE_LIMIT_BYTES, "the pinned WAL is only {pinned} bytes");
    pinned
}

#[test]
fn a_wal_a_reader_pinned_shrinks_under_the_limit_once_the_reader_is_gone() {
    let (dir, connection) = database("pinned");
    let path = dir.join("r.sqlite");
    let durability = WalDurability::attach(&connection, &path, None, false);
    let wal = dir.join("r.sqlite-wal");
    let pinned = grow_a_pinned_wal(&path, &connection, &durability);
    // Answered requests go on: the syncer checkpoints the whole WAL, and
    // the next commit restarts it and cuts the file to the limit.
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let after = loop {
        connection.execute("INSERT INTO t VALUES (1)", []).unwrap();
        durability.request_flush();
        let len = std::fs::metadata(&wal).map_or(0, |meta| meta.len());
        if len <= WAL_SIZE_LIMIT_BYTES || std::time::Instant::now() > deadline {
            break len;
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    assert!(
        after <= WAL_SIZE_LIMIT_BYTES,
        "the WAL stayed at {after} bytes after its reader ended ({pinned} while pinned)"
    );
    let (now, high_water) = durability.wal_file_bytes();
    assert_eq!(now, after);
    assert!(high_water >= pinned, "a high-water mark of {high_water} bytes, {pinned} pinned");
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_transaction_that_reads_then_writes_never_gets_busy_while_the_syncer_checkpoints() {
    // A request transaction reads, then writes (an idle policy update).
    // The upgrade to a writer does not wait for a busy timeout: a
    // checkpoint that held the writer lock while it waited for this
    // transaction's read would fail the write at once.
    let (dir, connection) = database("read-then-write");
    let path = dir.join("r.sqlite");
    let durability = WalDurability::attach(&connection, &path, None, false);
    connection.busy_timeout(Duration::from_secs(5)).unwrap();
    grow_a_pinned_wal(&path, &connection, &durability);
    let wal = dir.join("r.sqlite-wal");
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let mut rounds = 0;
    while std::time::Instant::now() < deadline {
        durability.request_flush();
        let tx = connection.unchecked_transaction().unwrap();
        let _: i64 = tx.query_row("SELECT COUNT(*) FROM t", [], |row| row.get(0)).unwrap();
        std::thread::sleep(Duration::from_millis(10));
        if let Err(error) = tx.execute("INSERT INTO t VALUES (2)", []) {
            panic!("round {rounds}: the write after a read failed: {error}");
        }
        tx.commit().unwrap();
        rounds += 1;
        if rounds >= 20
            && std::fs::metadata(&wal).map_or(0, |meta| meta.len()) <= WAL_SIZE_LIMIT_BYTES
        {
            break;
        }
    }
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A database of the registry's shape for the journal: a journal row with a
/// payload and eight subject rows for each commit, the subject rows in a
/// table and an index keyed by a random id, over `rows` commits written
/// before the measure. The subjects of a commit are eight of
/// [`LIVE_SUBJECTS`], as the records of a session name its workspaces, tabs
/// and agents again and again.
fn journal_like(
    name: &str,
    policy: CheckpointPolicy,
    rows: u64,
) -> (PathBuf, Connection, WalDurability) {
    let (dir, connection) = database(name);
    connection
        .execute_batch(
            "CREATE TABLE journal(sequence INTEGER PRIMARY KEY, payload TEXT NOT NULL);
             CREATE TABLE subject(sequence INTEGER NOT NULL, kind TEXT NOT NULL, id TEXT NOT NULL,
               PRIMARY KEY(sequence, kind, id)) WITHOUT ROWID;
             CREATE INDEX subject_by_id ON subject(kind, id, sequence);",
        )
        .unwrap();
    connection.execute_batch("BEGIN").unwrap();
    for sequence in 1..=rows {
        journal_commit(&connection, sequence, 64);
    }
    connection.execute_batch("COMMIT; PRAGMA wal_checkpoint(TRUNCATE);").unwrap();
    set_checkpoint_policy_for_test(policy);
    let durability = WalDurability::attach(&connection, &dir.join("r.sqlite"), None, false);
    set_checkpoint_policy_for_test(CheckpointPolicy::DEFAULT);
    (dir, connection, durability)
}

/// Subjects the commits name: a session of about 1,500 workspaces
/// (2026-12-06).
const LIVE_SUBJECTS: u64 = 1_500;

/// A value that looks random and is the same in each run.
fn scattered(seed: u64) -> u64 {
    let mut value = seed.wrapping_add(0x9E37_79B9_7F4A_7C15);
    value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    value ^ (value >> 31)
}

/// One journal row of `payload` bytes and its eight subject rows.
fn journal_commit(connection: &Connection, sequence: u64, payload: usize) {
    connection
        .execute(
            "INSERT INTO journal VALUES (?1, ?2)",
            rusqlite::params![sequence as i64, "p".repeat(payload)],
        )
        .unwrap();
    for subject in 0..8 {
        let live = scattered(sequence * 8 + subject) % LIVE_SUBJECTS;
        let id = format!("tab_{:032x}", u128::from(scattered(live)) << 64);
        connection
            .execute(
                "INSERT OR IGNORE INTO subject VALUES (?1, 'tab', ?2)",
                rusqlite::params![sequence as i64, id],
            )
            .unwrap();
    }
}

/// What `mutations` answered requests of one journal commit each wrote to
/// the disk under `policy`: (checkpoints, WAL frame bytes, bytes the
/// checkpoints copied or still have to copy).
fn storm(name: &str, policy: CheckpointPolicy, mutations: u64) -> (u64, u64, CopiedBytes) {
    const ROWS_BEFORE: u64 = 40_000;
    let (dir, connection, durability) = journal_like(name, policy, ROWS_BEFORE);
    // The first counted commit also counts the frames the WAL held: none, after the TRUNCATE.
    for mutation in 1..=mutations {
        journal_commit(&connection, ROWS_BEFORE + mutation, 2048);
        durability.checkpoints_after_flush();
    }
    let counts = durability.checkpoint_counts();
    let frame_bytes = durability.wal_frame_bytes();
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
    let copied = CopiedBytes {
        page_bytes: counts.copied.page_bytes + counts.pending.page_bytes,
        host_page_bytes: counts.copied.host_page_bytes + counts.pending.host_page_bytes,
    };
    (counts.checkpoints, frame_bytes, copied)
}

/// REGISTRY WAL, the checkpoint: a daemon under a steady load restarted its
/// registry log every 2 s (2026-12-06: 10 restarts in 20 s for 12,487
/// frames) and each restart's checkpoint wrote almost one page for each
/// frame. The same commits under the rule before and the rule now: bytes on
/// the disk for each commit, counted, not timed.
#[test]
fn a_commit_storm_is_checkpointed_by_size_and_writes_fewer_bytes_a_commit() {
    const MUTATIONS: u64 = 3_000;
    let (before_checkpoints, before_frames, before_copied) =
        storm("storm-before", CheckpointPolicy::BEFORE, MUTATIONS);
    let (checkpoints, frames, copied) = storm("storm-now", CheckpointPolicy::DEFAULT, MUTATIONS);
    let each = |bytes: u64| bytes / MUTATIONS;
    println!(
        "registry_checkpoint_policy: mutations={MUTATIONS} \
         before: checkpoints={before_checkpoints} wal_bytes_per_mutation={} \
         copied_bytes_per_mutation={} copied_host_page_bytes_per_mutation={} \
         now: checkpoints={checkpoints} wal_bytes_per_mutation={} \
         copied_bytes_per_mutation={} copied_host_page_bytes_per_mutation={}",
        each(before_frames),
        each(before_copied.page_bytes),
        each(before_copied.host_page_bytes),
        each(frames),
        each(copied.page_bytes),
        each(copied.host_page_bytes),
    );
    // Control: both runs wrote the same commits.
    assert_eq!(before_frames, frames, "the two runs appended different frames");
    let size_each = |policy: CheckpointPolicy| frames / policy.size_bytes;
    assert!(
        before_checkpoints + 1 >= size_each(CheckpointPolicy::BEFORE).max(4),
        "control: the rule before ran {before_checkpoints} checkpoints for {frames} bytes of frames"
    );
    assert!(
        checkpoints <= size_each(CheckpointPolicy::DEFAULT) + 1,
        "{checkpoints} checkpoints for {frames} bytes of frames: more than one for each \
         {CHECKPOINT_BYTES} bytes"
    );
    assert!(
        copied.page_bytes * 4 <= before_copied.page_bytes * 3,
        "the checkpoints copy {} bytes a commit, {} before: not a quarter less",
        each(copied.page_bytes),
        each(before_copied.page_bytes)
    );
}

fn quiet_policy() -> CheckpointPolicy {
    CheckpointPolicy {
        size_bytes: CHECKPOINT_BYTES,
        idle_bytes: 256 * 1024,
        idle_after: Duration::from_millis(200),
    }
}

/// A database that stops writing with frames in its WAL is checkpointed one
/// time once it was quiet, and then the syncer sleeps with no deadline.
#[test]
fn a_quiet_database_is_checkpointed_one_time_and_then_nothing_wakes() {
    let (dir, connection) = database("quiet");
    set_checkpoint_policy_for_test(quiet_policy());
    let durability = WalDurability::attach(&connection, &dir.join("r.sqlite"), None, false);
    set_checkpoint_policy_for_test(CheckpointPolicy::DEFAULT);
    let blob = vec![7u8; 64 * 1024];
    for _ in 0..16 {
        connection.execute("INSERT INTO t VALUES (?1)", [&blob]).unwrap();
    }
    // The answered request checkpoints nothing: 1 MiB is far under the size rule.
    assert_eq!(durability.checkpoints_after_flush(), 0, "a 1 MiB WAL was checkpointed at once");
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while durability.checkpoint_counts().idle_checkpoints == 0
        && std::time::Instant::now() < deadline
    {
        std::thread::sleep(Duration::from_millis(20));
    }
    let after_quiet = durability.checkpoint_counts();
    assert_eq!(
        after_quiet.idle_checkpoints, 1,
        "the quiet WAL was not checkpointed: {after_quiet:?}"
    );
    assert_eq!(after_quiet.pending, CopiedBytes::default(), "frames were left to copy");
    assert_eq!(durability.counts(), (16, 16), "the quiet checkpoint synced the commits");
    // Ten quiet periods on: no further checkpoint and no further wait with a deadline.
    std::thread::sleep(quiet_policy().idle_after * 10);
    let later = durability.checkpoint_counts();
    assert_eq!(
        (later.checkpoints, later.timed_waits),
        (after_quiet.checkpoints, after_quiet.timed_waits),
        "a quiet database kept waking its syncer"
    );
    // The next commit restarts the WAL: one small commit is far under the quiet rule's size.
    connection.execute("INSERT INTO t VALUES (0)", []).unwrap();
    durability.checkpoints_after_flush();
    std::thread::sleep(quiet_policy().idle_after * 3);
    let small = durability.checkpoint_counts();
    assert_eq!(
        (small.checkpoints, small.timed_waits),
        (after_quiet.checkpoints, after_quiet.timed_waits),
        "a WAL of one small commit made the syncer wait with a deadline"
    );
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
}

/// While commits keep landing, the quiet rule runs no checkpoint: a burst is
/// one WAL.
#[test]
fn commits_closer_than_the_quiet_period_are_not_checkpointed_by_the_quiet_rule() {
    let (dir, connection) = database("busy");
    set_checkpoint_policy_for_test(quiet_policy());
    let durability = WalDurability::attach(&connection, &dir.join("r.sqlite"), None, false);
    set_checkpoint_policy_for_test(CheckpointPolicy::DEFAULT);
    let blob = vec![7u8; 64 * 1024];
    let pause = quiet_policy().idle_after / 8;
    // Four quiet periods of commits, each an eighth of a period after the last.
    for _ in 0..32 {
        connection.execute("INSERT INTO t VALUES (?1)", [&blob]).unwrap();
        durability.request_flush();
        std::thread::sleep(pause);
    }
    let counts = durability.checkpoint_counts();
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(counts.checkpoints, 0, "a WAL of 2 MiB under steady commits was checkpointed");
}

/// Commits that nobody announces (a background writer while no request is
/// answered) are checkpointed by the size rule too: the WAL does not grow
/// with them. One run wrote 10.8 GB of WAL beside a 2.9 GB database this
/// way (a test that used the registry with no request, 2026-12-07).
#[test]
fn commits_nobody_announces_are_checkpointed_by_size() {
    let (dir, connection) = database("unannounced");
    let durability = WalDurability::attach(&connection, &dir.join("r.sqlite"), None, false);
    let blob = vec![7u8; 64 * 1024];
    // Four times the checkpoint size, and no `request_flush`.
    let commits = 4 * CHECKPOINT_BYTES / blob.len() as u64;
    for commit in 0..commits {
        connection.execute("INSERT INTO t VALUES (?1)", [&blob]).unwrap();
        // As a writer with work between its commits: the syncer gets to run.
        if commit % 64 == 0 {
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while durability.checkpoint_counts().checkpoints < 2 && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    let counts = durability.checkpoint_counts();
    let (_, high_water) = durability.wal_file_bytes();
    drop(connection);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(
        counts.checkpoints >= 2,
        "{} checkpoints for {commits} commits of 64 KiB that nobody announced",
        counts.checkpoints
    );
    assert!(
        high_water < 3 * CHECKPOINT_BYTES,
        "the WAL grew to {high_water} bytes: {commits} commits of 64 KiB, checkpoint size \
         {CHECKPOINT_BYTES}"
    );
}
