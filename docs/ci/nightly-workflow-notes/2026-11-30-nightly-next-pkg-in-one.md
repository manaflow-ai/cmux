# nightly-next: the pre-warming .pkg is built in nightly-next-one

Leo (2026-11-25): "the publishing notarizing step, like that doesn't need to take over the entire machine ... Just keep the train going like 24/7, constantly."

Measured 2026-11-30: each nightly-next build held a signer Mac about 40 minutes. The tail run's nightly-next-pkg
job took another whole-Mac hold, a 340 s runner drain and a 233 s download of the DMG the build had just made.
With two signers that caps the feed at about one build per 20 minutes (gaps of 20-69 minutes).

nightly-next-one now runs scripts/ci/nightly-steps/next-pkg.sh on its local DMG, after the feed is written and
before its keychain cleanup. It reuses the keychain and notary keys the job already has. It skips when the build
left the slot or a newer push is waiting, so it never delays the next build. When both R2 keys are uploaded, the step
outputs `uploaded=true`. The published-build record carries that as `one_pkg`, and the tail's nightly-next-pkg job
skips. Otherwise the tail job builds the package as before.

Off switch: repository variable NIGHTLY_NEXT_PKG_IN_ONE=off. Test: tests/test_nightly_next_pkg_in_one.py.

Since 2026-12-13 (RFD 0217) nightly-next-one no longer builds the package: it hands the build to
nightly-next-one-publish, and the tail's nightly-next-pkg job builds it. See 2026-12-13-nightly-next-one-publish.md.
