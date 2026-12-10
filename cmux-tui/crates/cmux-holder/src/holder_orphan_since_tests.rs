use super::*;

/// A holder orphaned for a week of wall time, most of it asleep, still
/// counts the week (cmuxterm-hq#8377).
#[test]
fn an_orphan_wait_counts_the_time_the_mac_slept() {
    let since = OrphanSince::at(Instant::now());
    let awake_hour = since.awake + Duration::from_secs(60 * 60);
    let wall_week = since.wall + crate::ABANDONED_GRACE;
    assert!(since.elapsed_at(awake_hour, wall_week) >= crate::ABANDONED_GRACE);
}

/// A wall clock set back counts nothing; the awake time still counts.
#[test]
fn a_wall_clock_set_back_keeps_the_awake_time() {
    let since = OrphanSince::at(Instant::now());
    let awake_day = since.awake + Duration::from_secs(24 * 60 * 60);
    let wall_back = since.wall - Duration::from_secs(30 * 24 * 60 * 60);
    assert_eq!(since.elapsed_at(awake_day, wall_back), Duration::from_secs(24 * 60 * 60));
}

/// Only a token file that is gone, or names another token, makes a holder
/// unadoptable; an unreadable one keeps it (a CI Mac, 2026-11-27: holders of
/// deleted CI state roots kept 510 shells and every pty for a week).
#[test]
fn a_token_file_that_is_gone_or_replaced_makes_the_holder_unadoptable() {
    let dir = std::env::temp_dir().join(format!("cmux-holder-token-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("holder.token");
    let token = [0x5a; 32];
    let hex: String = token.iter().map(|byte| format!("{byte:02x}")).collect();
    std::fs::write(&path, format!("{hex}\n")).unwrap();
    assert!(token_file_adopts(&path, &token));
    std::fs::write(&path, "ab".repeat(32)).unwrap();
    assert!(!token_file_adopts(&path, &token), "another session's token");
    std::fs::write(&path, "half-written").unwrap();
    assert!(token_file_adopts(&path, &token), "a token file being written");
    std::fs::remove_file(&path).unwrap();
    assert!(!token_file_adopts(&path, &token), "the state root was deleted");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A socket file a sweeper deleted under a live holder is bound again, in a
/// folder made again; a file another holder bound there is left alone
/// (cosmic-gray, 2026-12-10: a /tmp sweeper took `/tmp/cmux-hd-501`, and 27
/// terminals read as ended while their shells still ran).
#[test]
fn a_deleted_socket_file_is_bound_again_and_a_foreign_one_is_kept() {
    let dir = std::env::temp_dir().join(format!("cmux-hd-rebind-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let path = dir.join("h.sock");
    std::fs::create_dir_all(&dir).unwrap();
    let first = UnixListener::bind(&path).unwrap();
    let first_id = file_id(&path).unwrap();
    assert!(rebind_if_gone(&path).is_none(), "a live socket file stays");
    std::fs::remove_dir_all(&dir).unwrap();
    assert!(UnixStream::connect(&path).is_err(), "unreachable once unlinked");
    let (listener, id) = rebind_if_gone(&path).expect("bound again");
    assert_ne!(id, first_id);
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
    let _client = UnixStream::connect(&path).expect("reachable again");
    assert!(listener.accept().is_ok());
    drop(first);
    let _ = std::fs::remove_dir_all(&dir);
}
