The Linux nightly channel (cmux-tui/channels/linux-nightly.json, `install.sh --channel nightly`): the
signed Linux build of the commit the NEXT NIGHTLY ships, read from its appcast, re-signed for the
channel. A GitHub schedule fires only on main, and this job runs on every feat-cmux-next push with
the signing key already, so the channel follows a new NIGHTLY (or its rollback) at the next push.
Delivery, not a gate: a failure is a warning.
