Mac delivery must not wait for or be skipped by the unrelated Cloud channel or
Linux release signing. Manual artifact repairs must publish the same live file
as a landing push. The payload maker re-downloads and hashes every Mac binary.
A PR head gets its own cmux-tui/<sha>/mac-live.json too, so `cmux app try PR` goes live for a daemon-only PR:
every non-main, non-lane/ branch push whose commit manifest published (cx-r2is), and every branch dispatch
(lane/ included), the on-request build of a PR head's tree since ci-min-per-pr-30. Only feat-cmux-next moves
cmux-tui/channels/mac-live.json (--commit-only below).
