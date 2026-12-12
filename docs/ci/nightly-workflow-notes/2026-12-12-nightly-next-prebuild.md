# 2026-12-12-nightly-next-prebuild

Above `- name: Seed the direct LAN handoff` (job `nightly-next-prebuild`) in `.github/workflows/nightly.yml`.

Seed the digest-addressed LAN cache before either remote upload; the LAN helper looks up by the
raw archive SHA-256, independent of GitHub's subsequently assigned artifact ID/ZIP digest.
