//! `_acpmux/handoff_start {handoffId, promptId?}`: the target's first prompt (`hub/handoff/ops.rs`)
//! runs under its starter's control, its first prompt the person's only by the same proof as a
//! prompt's (`person_admitted`). A Local start from the phone served as the app names that phone
//! (`remote_guard::sending_device`), so the target's turn is the app's only while the phone's Full
//! access holds (`Hub::phone_as_app_ended`), as its prompt would be.

use super::*;

pub(super) async fn handle(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
) -> Result<Value, RpcError> {
    let control = super::super::remote_guard::control_of(conn.origin, conn.auth, params);
    // A Web start's target turn names no machine, as before (`Hub::full_access_hold`).
    let device = super::super::remote_guard::sending_device(conn, params)
        .filter(|_| control == crate::hub::Control::Local);
    let sender = (!person_admitted(conn, params))
        .then(|| crate::prompt_provenance::HandoffSender { transport: transport_of(conn) });
    hub.handoff_start(params, control, device, sender).await
}
