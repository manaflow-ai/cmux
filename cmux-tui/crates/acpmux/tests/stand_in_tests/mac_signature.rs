/// What an enrolled Mac signs (`hub/mac_approvers.rs`), written out here so
/// the test states the wire contract: ECDSA P-256 / SHA-256, raw r || s as
/// hex, over the domain and each part after a NUL.
#[allow(clippy::too_many_arguments)]
pub(super) fn mac_signature(
    key: &ring::signature::EcdsaKeyPair,
    instance: &str,
    mac: &str,
    session: &str,
    permission: &str,
    tool_call: &str,
    option: &str,
    nonce: &str,
    expires: u64,
) -> String {
    let expires = expires.to_string();
    let mut message = b"acpmux-mac-approver-decision-v1".to_vec();
    for part in [instance, mac, session, permission, tool_call, option, nonce, expires.as_str(), ""]
    {
        message.push(0);
        message.extend_from_slice(part.as_bytes());
    }
    let sig = key.sign(&ring::rand::SystemRandom::new(), &message).unwrap();
    sig.as_ref().iter().map(|b| format!("{b:02x}")).collect()
}
