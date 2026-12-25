//! `cas/1`, the content-addressed bulk class of RFD 0166 ("Our own CDN").
//!
//! A CDN serves URLs; it cannot see what the client already holds. `cas/1` names every artifact
//! (a web bundle, a binary, a seed) by a [`Manifest`] of [FastCDC](cdc) chunks, so an update moves
//! only `manifest - have` ([`plan::want`]). The chunks live in a local [`Store`] and, as the HTTPS
//! floor, in R2 [pack files](pack) a client reads with coalesced Range GETs. A channel names its
//! current manifest with a [signed pointer](pointer) in the `cmux-signed-envelope` the web OTA
//! and Cloud machine channel already use, and [`assemble`] rebuilds the tree bit-exact, checking
//! every file's hash.
//!
//! Peer to peer, the same chunks ride any byte stream as versioned [`wire`] frames (`HAVE`,
//! `WANT`, `DATA`, `NOPE`, each tagged so either end of a link upgrades first), answered and
//! checked by [`peer`].
//!
//! Grown from `cmux-session-pack` (`store.rs`, `ship.rs`): the same BLAKE3 ids, zstd chunk files
//! written beside their name and renamed into place, and "ship only what the far end lacks".
//! The differences: ids hash the bytes alone (`BLAKE3(bytes)`, so public artifacts dedup
//! globally) or a team key (`BLAKE3_keyed`, private data, no cross-user equality), and chunk
//! boundaries come from content, not from event lines.

#[cfg(feature = "store")]
pub mod assemble;
pub mod cdc;
#[cfg(feature = "public")]
pub mod cold;
#[cfg(feature = "store")]
pub mod dedup;
#[cfg(feature = "store")]
pub mod fetch;
#[cfg(feature = "store")]
pub mod id;
#[cfg(feature = "store")]
pub mod lazy;
#[cfg(feature = "store")]
pub mod manifest;
#[cfg(feature = "store")]
pub mod pack;
#[cfg(feature = "store")]
pub mod patch;
#[cfg(feature = "store")]
pub mod peer;
#[cfg(feature = "store")]
pub mod plan;
#[cfg(feature = "pointer")]
pub mod pointer;
#[cfg(feature = "public")]
pub mod public;
#[cfg(feature = "store")]
pub mod publish;
#[cfg(feature = "public")]
pub mod seed;
#[cfg(feature = "store")]
pub mod store;
#[cfg(feature = "store")]
pub mod wire;

#[cfg(feature = "store")]
pub use id::Id;
#[cfg(feature = "store")]
pub use manifest::Manifest;
#[cfg(feature = "store")]
pub use store::Store;

/// The crate's error: a message is enough for every caller.
pub type Error = Box<dyn std::error::Error + Send + Sync>;
/// `Result` with [`Error`].
pub type Result<T> = std::result::Result<T, Error>;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn cdc_chunks_available_without_optional_features() {
        let data = vec![0xA5u8; crate::cdc::MIN * 2];
        let chunks = crate::cdc::chunks(&data);
        let covered: usize = chunks.iter().map(|&(_, len)| len).sum();
        assert_eq!(covered, data.len());
    }

    #[cfg(feature = "store")]
    #[test]
    fn store_reexports_available_with_store_feature() {
        let id = crate::Id::of(b"cas/1");
        assert_eq!(id.hex().len(), 64);
    }
}
