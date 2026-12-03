//! A connection's public id in the resource protocol: `client_` and the first 16 bytes of a hash
//! of the session's public id and the connection number. The connection layer names its clients
//! with it and the mux journals the local frontend as client 0, so it lives outside the
//! connection layer (RFD 0174 slice 5 step 4).

use sha2::{Digest, Sha256};

use crate::resource::{ClientPublicId, ResourceError, SessionPublicId};

pub(crate) fn public_client_id(
    session_id: &SessionPublicId,
    client: u64,
) -> Result<ClientPublicId, ResourceError> {
    let mut digest = Sha256::new();
    digest.update(b"cmux.protocol/2/client/");
    digest.update(session_id.as_str().as_bytes());
    digest.update(b"/");
    digest.update(client.to_be_bytes());
    let digest = digest.finalize();
    let payload = digest.iter().take(16).map(|byte| format!("{byte:02x}")).collect::<String>();
    ClientPublicId::parse(format!("client_{payload}"))
}
