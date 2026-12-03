use super::*;

/// The matrix every consumer is held to (OptChat's turn and compactor test against it too). Its
/// rows live in `cases.tsv`, which the TypeScript port (web/services/upstreamError.ts) reads as
/// well, so a row added here holds every surface to it.
#[test]
fn capacity_account_limit_and_retry_after_matrix() {
    let mut rows = 0;
    for line in include_str!("../cases.tsv").lines() {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let cols: Vec<&str> = line.split('\t').collect();
        let [message, capacity, limit, wait] = cols[..] else {
            panic!("cases.tsv row needs four tab-separated columns: {line:?}");
        };
        let wait = (wait != "-").then(|| Duration::from_secs(wait.parse().expect("seconds")));
        assert_eq!(is_capacity(message), capacity == "true", "is_capacity({message})");
        assert_eq!(is_account_limit(message), limit == "true", "is_account_limit({message})");
        assert_eq!(retry_after(message), wait, "retry_after({message})");
        rows += 1;
    }
    assert_eq!(rows, 12, "cases.tsv rows");
}

#[test]
fn a_status_is_a_number_of_its_own() {
    assert!(has_status("http 503 unavailable", "503"));
    assert!(!has_status("took 2503s", "503"));
    assert!(!has_status("id 5290", "529"));
}
