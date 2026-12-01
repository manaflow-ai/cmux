use super::LineRuns;

fn found(runs: &LineRuns, at: u64) -> Option<(Vec<u8>, u64, u64)> {
    runs.find(at).map(|c| (c.bytes.to_vec(), c.rows, c.to))
}

#[test]
fn a_line_inside_a_run_copies_to_the_runs_end() {
    let mut runs = LineRuns::default();
    runs.push(10, 12, b"ab", 1);
    runs.push(12, 13, b"cd", 2);
    runs.push(13, 15, b"ef", 1);
    assert_eq!(found(&runs, 10), Some((b"abcdef".to_vec(), 4, 15)));
    assert_eq!(found(&runs, 12), Some((b"cdef".to_vec(), 3, 15)));
    // Not a line start, or outside every run.
    assert_eq!(found(&runs, 11), None);
    assert_eq!(found(&runs, 15), None);
    assert_eq!(found(&runs, 9), None);
}

#[test]
fn older_lines_make_a_run_of_their_own_before_the_next() {
    let mut runs = LineRuns::default();
    runs.push(100, 101, b"new", 1);
    runs.push(50, 60, b"old", 1);
    runs.push(60, 100, b"er", 1);
    assert_eq!(found(&runs, 50), Some((b"older".to_vec(), 2, 100)));
    assert_eq!(found(&runs, 100), Some((b"new".to_vec(), 1, 101)));
}

#[test]
fn stale_runs_go() {
    let mut runs = LineRuns::default();
    runs.push(10, 20, b"a", 1);
    runs.push(30, 40, b"b", 1);
    // A line that starts inside a run, not at one of its lines.
    runs.push(15, 35, b"c", 1);
    assert_eq!(found(&runs, 10), None);
    assert_eq!(found(&runs, 30), None);
    assert_eq!(found(&runs, 15), Some((b"c".to_vec(), 1, 35)));
    runs.drop_before(35);
    assert_eq!(found(&runs, 15), None);
}
