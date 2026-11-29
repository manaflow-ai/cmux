use super::*;

#[test]
fn first_line_then_every_interval_and_every_change() {
    let start = Instant::now();
    let mut report = PathReport::default();
    assert_eq!(report.observe(start, LinkPath::Turn).map(|l| l.reason), Some(PathReportReason::Up));
    assert_eq!(report.observe(start + Duration::from_secs(3), LinkPath::Turn), None);
    let periodic = report.observe(start + PATH_REPORT_INTERVAL, LinkPath::Turn).unwrap();
    assert_eq!(periodic.reason, PathReportReason::Periodic);
    let changed =
        report.observe(start + PATH_REPORT_INTERVAL + Duration::from_secs(1), LinkPath::NoPath).unwrap();
    assert_eq!((changed.reason, changed.changes), (PathReportReason::Changed, 1));
    let back = report.observe(start + PATH_REPORT_INTERVAL + Duration::from_secs(2), LinkPath::Turn).unwrap();
    assert_eq!((back.reason, back.changes, back.path), (PathReportReason::Changed, 2, LinkPath::Turn));
}

#[test]
fn srtt_smooths_one_eighth() {
    let mut report = PathReport::default();
    report.sample(Duration::from_millis(80));
    report.sample(Duration::from_millis(160));
    let line = report.observe(Instant::now(), LinkPath::Direct).unwrap();
    assert_eq!((line.srtt_ms(), line.rtt_ms()), (Some(90), Some(160)));
}

#[tokio::test(start_paused = true)]
async fn run_writes_on_change_and_each_interval() {
    let (path_tx, path_rx) = watch::channel(LinkPath::Turn);
    let (rtt_tx, rtt_rx) = watch::channel(None);
    let lines = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let sink = std::sync::Arc::clone(&lines);
    let task = tokio::spawn(run(path_rx, rtt_rx, move |line| sink.lock().unwrap().push(line)));
    tokio::task::yield_now().await;
    rtt_tx.send_replace(Some(Duration::from_millis(40)));
    tokio::time::sleep(PATH_REPORT_INTERVAL + Duration::from_millis(1)).await;
    path_tx.send_replace(LinkPath::Direct);
    tokio::time::sleep(Duration::from_millis(1)).await;
    drop(path_tx);
    task.await.unwrap();
    let lines = lines.lock().unwrap();
    let reasons: Vec<_> = lines.iter().map(|l| l.reason).collect();
    assert_eq!(reasons, [PathReportReason::Up, PathReportReason::Periodic, PathReportReason::Changed]);
    assert_eq!(lines[1].srtt_ms(), Some(40));
    assert_eq!(lines[2].path, LinkPath::Direct);
}
