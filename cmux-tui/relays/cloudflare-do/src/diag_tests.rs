use super::*;

#[test]
fn params_default_and_bound() {
    let none: [(&str, &str); 0] = [];
    assert_eq!(parse_params(none), Ok(ProbeParams { daemon: "wnam", rounds: 5 }));
    assert_eq!(
        parse_params([("daemon", "weur"), ("n", "10"), ("other", "x")]),
        Ok(ProbeParams { daemon: "weur", rounds: 10 })
    );
    assert!(parse_params([("n", "0")]).is_err());
    assert!(parse_params([("n", "11")]).is_err());
    assert!(parse_params([("n", "-1")]).is_err());
    assert!(parse_params([("n", "4294967296")]).is_err());
    assert!(parse_params([("n", "")]).is_err());
    assert!(parse_params([("daemon", "mars")]).is_err());
    assert!(parse_params([("daemon", "WNAM")]).is_err());
}

#[test]
fn percentile_is_nearest_rank() {
    assert_eq!(percentile(&[], 50), None);
    assert_eq!(percentile(&[7], 50), Some(7));
    assert_eq!(percentile(&[5, 1, 3, 2, 4], 50), Some(3));
    assert_eq!(percentile(&[1, 2, 3, 4, 5, 6, 7, 8, 9, 10], 90), Some(9));
    assert_eq!(percentile(&[1, 2, 3, 4], 50), Some(2));
    assert_eq!(percentile(&[1, 2, 3, 4], 100), Some(4));
    assert_eq!(percentile(&[4, 3], 0), Some(3));
}

#[test]
fn trace_colo_reads_only_a_plain_code() {
    assert_eq!(trace_colo("fl=1\nh=x\ncolo=FRA\nhttp=http/2\n"), Some("FRA".into()));
    assert_eq!(trace_colo("fl=1\n"), None);
    assert_eq!(trace_colo("colo=\n"), None);
    assert_eq!(trace_colo("colo=<script>\n"), None);
}

#[test]
fn path_sum_needs_both_legs() {
    assert_eq!(add(Some(2), Some(3)), Some(5));
    assert_eq!(add(None, Some(3)), None);
}
