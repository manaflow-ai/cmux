//! Deterministic public id for a connected client: `client_` followed by 32
//! lowercase hex digits of `SHA-256("cmux.protocol/2/client/<session>/<client>")`
//! so every client in a session has a stable, non-enumerable v2 identifier
//! without persisting an ephemeral map on disk (RFD 0174 slice 5 step 4).

use sha2::{Digest, Sha256};

use crate::resource::{ClientPublicId, ResourceError, SessionPublicId};

pub fn public_client_id(
    session_id: &SessionPublicId,
    client: u64,
) -> Result<ClientPublicId, ResourceError> {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut digest = Sha256::new();
    digest.update(b"cmux.protocol/2/client/");
    digest.update(session_id.as_str().as_bytes());
    digest.update(b"/");
    digest.update(client.to_be_bytes());
    let digest = digest.finalize();
    let mut out = vec![0u8; 39];
    if let Some(prefix) = out.get_mut(..7) {
        prefix.copy_from_slice(b"client_");
    }
    if let Some(hex_dst) = out.get_mut(7..) {
        for (pair, &byte) in hex_dst.chunks_exact_mut(2).zip(digest.iter().take(16)) {
            if let [hi, lo] = pair {
                *hi = HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
                *lo = HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
            }
        }
    }
    ClientPublicId::parse(String::from_utf8(out).unwrap_or_default())
}
