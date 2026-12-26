//! What only tests ask of a [`WgNet`].

use super::*;

impl WgNet {
    /// A tunnel that behaves as a build without the in-tunnel ultra hello:
    /// it sends in `mode` only, sends no hello, and treats a hello as an
    /// ordinary packet. For tests of compatibility with older peers.
    #[doc(hidden)]
    pub fn start_without_hello(
        config: WgConfig,
        underlay: impl Underlay,
        mode: UltraMode,
    ) -> Result<Self, WgError> {
        Self::start_negotiating(config, underlay, mode, Negotiation::without_hello(mode), None)
    }

    /// Whether this tunnel took [`crate::testing::pin_loss_based_congestion`]'s
    /// controller. A test that pins it asks each tunnel, so a tunnel started
    /// outside the pin cannot measure the default controller unseen.
    #[doc(hidden)]
    pub fn uses_loss_based_congestion(&self) -> bool {
        self.congestion == smoltcp::socket::tcp::CongestionControl::Cubic
    }
}
