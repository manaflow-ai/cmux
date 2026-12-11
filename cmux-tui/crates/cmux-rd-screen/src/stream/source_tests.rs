use super::*;

#[test]
fn reports_the_first_reading_then_changes_until_stopped() {
    let mut m = SourceMonitor::new();
    assert_eq!(m.state(), None);
    assert_eq!(m.check(SourceState::Live), Some(SourceState::Live));
    assert_eq!(m.check(SourceState::Live), None);
    assert_eq!(m.check(SourceState::from_flags(true, true)), Some(SourceState::Locked));
    m.stop();
    assert_eq!(m.check(SourceState::Asleep), None);
    assert_eq!(m.state(), Some(SourceState::Locked));
}
