# 2026-12-24-swift-test-base-seed

Above `CMUX_FAST_TIER_OWNED_SEED` of `swift-test: Keep Swift package builds on this owned Mac` in
`.github/workflows/cmux-next.yml`.

The base seed is the same `swift build --build-tests` of CmuxNext at a recent base (cmux-next-fast-tier-seed.yml). On an
owned Mac the fast tier and daemon-test start from it at the seed root. swift-test leased a shared root without it and
relied on a build kept from an earlier job, which was evicted by the time the next one ran, so it built the whole
package every time.

So swift-test leases the seed root as daemon-test does, by the same steps (defined once here, aliased in daemon-test).
With no seed root free or no room for one, the lease falls back to the shared roots as before.
Off without a merge: the repository variable CI_SWIFT_TEST_OWNED_SEED=0.
