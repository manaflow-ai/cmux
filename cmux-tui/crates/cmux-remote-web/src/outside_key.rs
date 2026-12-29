//! A device key that this module never holds.
//!
//! The page keeps its key as a WebCrypto `CryptoKey` that no script can export, so the one
//! Diffie-Hellman step of Noise XX that needs it (the initiator's `se`, in its last message) is
//! done by the page. Noise gets the public key where it expects the private one, and the answer
//! of that step before it writes the message.

use std::sync::{Arc, Mutex};

use snow::Error;
use snow::params::{CipherChoice, DHChoice, HashChoice};
use snow::resolvers::{CryptoResolver, DefaultResolver};
use snow::types::{Cipher, Dh, Hash, Random};

const KEY_BYTES: usize = 32;

/// The peer key asked about, and the answer.
type Agreed = Arc<Mutex<Option<([u8; KEY_BYTES], [u8; KEY_BYTES])>>>;

#[derive(Debug, Clone)]
pub(crate) struct OutsideKey {
    pub(crate) public: [u8; KEY_BYTES],
    agreed: Agreed,
}

impl OutsideKey {
    pub(crate) fn new(public: [u8; KEY_BYTES]) -> Self {
        Self { public, agreed: Agreed::default() }
    }

    /// The key's Diffie-Hellman answer for `peer`, taken once.
    pub(crate) fn agree(&self, peer: [u8; KEY_BYTES], shared: [u8; KEY_BYTES]) {
        if let Ok(mut agreed) = self.agreed.lock() {
            *agreed = Some((peer, shared));
        }
    }

    pub(crate) fn resolver(&self) -> Box<dyn CryptoResolver + Send> {
        Box::new(Resolver(self.agreed.clone()))
    }
}

struct Resolver(Agreed);

impl CryptoResolver for Resolver {
    fn resolve_rng(&self) -> Option<Box<dyn Random>> {
        DefaultResolver.resolve_rng()
    }

    fn resolve_dh(&self, choice: &DHChoice) -> Option<Box<dyn Dh>> {
        let inner = DefaultResolver.resolve_dh(choice)?;
        Some(Box::new(EitherDh { inner, outside: None, agreed: self.0.clone() }))
    }

    fn resolve_hash(&self, choice: &HashChoice) -> Option<Box<dyn Hash>> {
        DefaultResolver.resolve_hash(choice)
    }

    fn resolve_cipher(&self, choice: &CipherChoice) -> Option<Box<dyn Cipher>> {
        DefaultResolver.resolve_cipher(choice)
    }
}

/// Noise sets its static key and generates its ephemeral one: a set key is the outside one, given
/// by its public half, and a generated one is an ordinary key of this handshake.
struct EitherDh {
    inner: Box<dyn Dh>,
    outside: Option<[u8; KEY_BYTES]>,
    agreed: Agreed,
}

impl Dh for EitherDh {
    fn name(&self) -> &'static str {
        self.inner.name()
    }

    fn pub_len(&self) -> usize {
        self.inner.pub_len()
    }

    fn priv_len(&self) -> usize {
        self.inner.priv_len()
    }

    fn set(&mut self, public: &[u8]) {
        self.outside = public.try_into().ok();
    }

    fn generate(&mut self, rng: &mut dyn Random) -> Result<(), Error> {
        self.outside = None;
        self.inner.generate(rng)
    }

    fn pubkey(&self) -> &[u8] {
        match &self.outside {
            Some(public) => public,
            None => self.inner.pubkey(),
        }
    }

    fn privkey(&self) -> &[u8] {
        match self.outside {
            Some(_) => &[],
            None => self.inner.privkey(),
        }
    }

    fn dh(&self, pubkey: &[u8], out: &mut [u8]) -> Result<(), Error> {
        if self.outside.is_none() {
            return self.inner.dh(pubkey, out);
        }
        let agreed = self.agreed.lock().map_err(|_| Error::Dh)?.take().ok_or(Error::Dh)?;
        let out = out.get_mut(..KEY_BYTES).ok_or(Error::Dh)?;
        // Noise gives its whole key buffer, longer than an X25519 key.
        if pubkey.first_chunk() != Some(&agreed.0) {
            return Err(Error::Dh);
        }
        out.copy_from_slice(&agreed.1);
        Ok(())
    }
}
