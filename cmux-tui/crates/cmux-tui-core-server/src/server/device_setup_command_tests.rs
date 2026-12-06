use super::*;

#[test]
fn a_step_line_streams_as_its_event_with_every_field() {
    let line = json!({"device": "studio-mac", "step": "app", "state": "ok",
                      "detail": "NIGHTLY 2100 is current", "fix": ""});
    assert_eq!(
        step_event(line),
        json!({"event": "device-setup-step", "device": "studio-mac", "step": "app",
               "state": "ok", "detail": "NIGHTLY 2100 is current", "fix": ""})
    );
}

#[test]
fn identify_lists_device_setup_v1_once_a_runner_is_installed() {
    fn fake(
        request: &DeviceSetupRequest,
        step: &mut dyn FnMut(Value),
    ) -> Result<Value, String> {
        step(json!({"device": request.device, "step": "reach", "state": "ok"}));
        Ok(json!({"device": request.device, "summary": true, "changed": [], "failed": []}))
    }
    device_setup::on_device_setup(fake);
    assert!(
        super::super::capabilities::advertised_capabilities(false)
            .contains(&device_setup::CAPABILITY)
    );
}
