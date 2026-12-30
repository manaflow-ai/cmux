//! The stat line of a process: the read of its bytes and the parse of its
//! fields. The tests give their own lines, so they run on each system.

use super::{parse_proc_stat, stat_line};

/// The fields after the name: ppid 77, utime 5, stime 6, start 987654.
const AFTER_THE_NAME: &str = " S 77 1234 1234 0 -1 4194304 0 0 0 0 5 6 0 0 20 0 1 0 987654 1 2 3";

#[test]
fn the_fields_are_read_after_the_last_close_for_each_program_name() {
    let names = [
        "plain",
        "a) S 1 1 1 0 -1",
        ") R 0 0 0 0 0 0",
        "x\ny) (z",
        "(((((((((((((((",
        ")))))))))))))))",
        "\u{fffd}\u{fffd})\u{fffd}",
        "a\u{85}b\u{a0}c) 1",
        "\u{2028}\u{2029})",
        " ",
        "\t\r\n) 0 0 0",
        "1 (2) 3 (4) 5",
    ];
    for name in names {
        let line = format!("1234 ({name}){AFTER_THE_NAME}\n");
        let Some(stat) = parse_proc_stat(&line) else { panic!("no answer for the name {name:?}") };
        assert_eq!(
            (stat.ppid, stat.cpu_ticks, stat.start_ticks, stat.name.as_str()),
            (77, 11, 987_654, name),
            "the name {name:?}"
        );
    }
}

#[test]
fn a_line_that_ends_before_the_start_gives_no_answer() {
    // 19 fields after the name: the start (index 19) is not there.
    let line = "1234 (plain) S 77 1234 1234 0 -1 4194304 0 0 0 0 5 6 0 0 20 0 1 0\n";
    assert!(parse_proc_stat(line).is_none());
}

#[test]
fn a_start_that_is_not_a_number_gives_no_answer() {
    let line = "1234 (plain) S 77 1234 1234 0 -1 4194304 0 0 0 0 5 6 0 0 20 0 1 0 -1 1 2 3\n";
    assert!(parse_proc_stat(line).is_none());
}

/// The line of a file whose name field ends in the first byte of a character
/// of 2 bytes, as the system writes it for a name that it cut there.
#[test]
fn the_line_is_read_for_each_program_name() {
    let dir = std::env::temp_dir().join(format!("cmux-stat-line-{}", std::process::id()));
    // An earlier process with this id can have left its folder.
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("stat");
    let mut bytes = b"1234 (".to_vec();
    bytes.extend_from_slice("\u{e9}".repeat(7).as_bytes());
    bytes.push(0xc3);
    bytes.extend_from_slice(format!("){AFTER_THE_NAME}\n").as_bytes());
    assert!(std::str::from_utf8(&bytes).is_err(), "the line of this test is not UTF-8");
    std::fs::write(&path, &bytes).unwrap();
    let line = stat_line(&path);
    let _ = std::fs::remove_dir_all(&dir);
    let stat = line.ok().and_then(|line| parse_proc_stat(&line));
    assert_eq!(stat.map(|stat| (stat.ppid, stat.start_ticks)), Some((77, 987_654)));
    assert!(stat_line(&path).is_err(), "a file that is gone gives an error");
}

#[cfg(feature = "full")]
#[test]
fn csr_child_index_and_walk_tree_handle_ordering_cycles_and_truncation() {
    use super::{ChildIndex, TreeNode, walk_tree};
    use std::collections::HashMap;

    let mut ppids = HashMap::new();
    ppids.insert(1, 0);
    ppids.insert(30, 1);
    ppids.insert(10, 1);
    ppids.insert(20, 1);
    ppids.insert(11, 10);
    ppids.insert(12, 10);
    // Self-parent edge must be ignored.
    ppids.insert(99, 99);

    let index = ChildIndex::from_ppid_map(&ppids);
    assert_eq!(index.children(1), vec![10, 20, 30]);
    assert_eq!(index.children(10), vec![11, 12]);
    assert_eq!(index.children(99), Vec::<u32>::new());

    let full = walk_tree(1, 16, |pid| index.children(pid));
    assert!(!full.truncated);
    assert_eq!(
        full.nodes,
        vec![
            TreeNode { pid: 1, parent: None },
            TreeNode { pid: 10, parent: Some(1) },
            TreeNode { pid: 20, parent: Some(1) },
            TreeNode { pid: 30, parent: Some(1) },
            TreeNode { pid: 11, parent: Some(10) },
            TreeNode { pid: 12, parent: Some(10) },
        ]
    );

    #[cfg(target_os = "linux")]
    {
        let sliced = super::tree::walk_tree_slice(1, 16, |pid| index.children_slice(pid));
        assert_eq!(sliced, full);
    }

    let capped = walk_tree(1, 3, |pid| index.children(pid));
    assert!(capped.truncated);
    assert_eq!(capped.nodes.len(), 3);

    let zero = walk_tree(1, 0, |pid| index.children(pid));
    assert!(zero.truncated);
    assert!(zero.nodes.is_empty());

    // Cycle protection: 1 -> 2 -> 1 terminates cleanly.
    let cyclic = walk_tree(1, 10, |pid| match pid {
        1 => vec![2],
        2 => vec![1],
        _ => Vec::new(),
    });
    assert!(!cyclic.truncated);
    assert_eq!(
        cyclic.nodes,
        vec![TreeNode { pid: 1, parent: None }, TreeNode { pid: 2, parent: Some(1) }]
    );
}

#[cfg(feature = "full")]
#[test]
fn parse_proc_stat_and_statm_cover_ascii_and_unicode_whitespace() {
    use super::parse_statm_resident_pages;

    let line = "42187 (cmux (dev) app) S 1234 42187 1234 0 -1 4194304 12345 0 0 0 88 12 0 0 20 0 12 0 987654321 0\n";
    let parsed = parse_proc_stat(line).expect("ascii stat");
    assert_eq!(parsed.name, "cmux (dev) app");
    assert_eq!(parsed.ppid, 1234);
    assert_eq!(parsed.cpu_ticks, 100);
    assert_eq!(parsed.start_ticks, 987_654_321);

    #[cfg(target_os = "linux")]
    assert_eq!(super::tree::parse_proc_stat_bytes(line.as_bytes()), Some(parsed.clone()));

    // Non-ASCII whitespace triggers the Unicode fallback and matches ASCII result.
    let unicode_ws = line.replace(" 1234 ", "\u{00A0}1234 ");
    assert_eq!(parse_proc_stat(&unicode_ws), Some(parsed));

    assert_eq!(parse_statm_resident_pages("245678 14321 4321 128 0 18432 0\n"), Some(14321));
    assert_eq!(parse_statm_resident_pages("  10\t20\n"), Some(20));
    assert_eq!(parse_statm_resident_pages("10\u{00A0}25 30"), Some(25));
    assert_eq!(parse_statm_resident_pages("only-one"), None);
    assert_eq!(parse_statm_resident_pages(""), None);
}

#[cfg(all(target_os = "linux", feature = "full"))]
#[test]
fn linux_sampler_finds_current_process_and_tree() {
    use super::Sampler;

    let pid = std::process::id();
    let sampler = Sampler::new();
    assert!(sampler.parent(pid).is_some(), "current process should have a parent pid");
    let sample = sampler.sample(pid).expect("current process sample");
    assert!(!sample.name.is_empty());
    let tree = sampler.tree(pid);
    assert!(!tree.nodes.is_empty());
    assert_eq!(tree.nodes[0].pid, pid);
}
