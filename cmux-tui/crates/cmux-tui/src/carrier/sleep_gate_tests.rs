use super::*;

#[test]
fn the_look_is_ten_seconds_unless_the_environment_names_a_sane_one() {
    assert_eq!(look_from(None), LOOK);
    assert_eq!(look_from(Some("750")), Duration::from_millis(750));
    assert_eq!(look_from(Some("0")), LOOK);
    assert_eq!(look_from(Some("3600001")), LOOK);
    assert_eq!(look_from(Some("soon")), LOOK);
}

#[test]
fn the_pausing_gate_is_on_unless_the_environment_turns_it_off() {
    assert!(pausing_gate_from(None));
    assert!(!pausing_gate_from(Some("0")));
    assert!(!pausing_gate_from(Some(" false ")));
    assert!(pausing_gate_from(Some("yes")));
    assert!(pausing_gate_from(Some("1")));
    assert!(pausing_gate_from(Some(" true ")));
}

/// A source whose machine reads answer from a script, one per read; past its
/// end every read fails.
struct Reads(std::sync::Mutex<Vec<Result<&'static str, ()>>>);

#[async_trait]
impl CarrierSource for Reads {
    async fn fetch(
        &self,
        _: &str,
        _: Option<&[u8; 32]>,
    ) -> Result<super::super::answer::CarrierAnswer, super::super::answer::SourceError> {
        Err(super::super::answer::SourceError::fatal("not here"))
    }

    async fn machine_status(&self, _: &str) -> Result<String, super::super::answer::SourceError> {
        let mut reads = self.0.lock().unwrap();
        match (!reads.is_empty()).then(|| reads.remove(0)) {
            Some(Ok(status)) => Ok(status.to_owned()),
            _ => Err(super::super::answer::SourceError::fatal("read failed")),
        }
    }
}

fn gate(reads: Vec<Result<&'static str, ()>>, pausing_gate: bool) -> MachineSleep {
    MachineSleep {
        source: Arc::new(Reads(std::sync::Mutex::new(reads))),
        machine: "vm_x".into(),
        look: Duration::from_secs(1),
        pausing_gate,
        last_asleep: AtomicBool::new(false),
    }
}

#[tokio::test]
async fn with_the_pausing_gate_a_failed_read_during_a_pause_stays_asleep() {
    let on = gate(vec![Ok("pausing"), Err(()), Ok("running"), Err(())], true);
    assert!(on.read_while_busy());
    assert!(on.asleep().await, "pausing reads asleep");
    assert!(on.asleep().await, "a failed read after pausing stays asleep");
    assert!(!on.asleep().await, "running reads up");
    assert!(!on.asleep().await, "a failed read after running probes");
}

#[tokio::test]
async fn without_the_pausing_gate_a_failed_read_probes_as_before() {
    let off = gate(vec![Ok("paused"), Err(())], false);
    assert!(!off.read_while_busy());
    assert!(off.asleep().await);
    assert!(!off.asleep().await, "a failed read counts as up without the gate");
    let fresh = gate(vec![Err(())], true);
    assert!(!fresh.asleep().await, "a failed first read probes even with the gate");
}
