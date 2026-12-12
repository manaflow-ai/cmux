The signed apt and yum archive (cmuxterm-hq docs/design/linux-signed-packages.md phase 4): the .deb
and .rpm the Linux release file above names (built before it was signed), and repositories signed with the
archive key's signing subkey (Leo, 2026-11-22, d-fce10e3659: "a certify-only primary stays out
of CI. Only a signing subkey with an expiry sits in the artifacts environment."). Until the secret
and the committed public keyring exist it publishes nothing, with a warning; like the release file
it is delivery, not a gate, so a failure never fails the job.
