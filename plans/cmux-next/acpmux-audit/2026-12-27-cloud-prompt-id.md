# Retrying a prompt in an existing Cloud chat

For an ordinary Cloud v2 turn, acpmux sends the accepted prompt ID in
`_meta.acpmux.promptId`. The bridge can then ask Control about the same
submission after a lost reply. This reads in-memory metadata and the matching
turn before the existing write. It adds no daemon RPC or disk access. Steers
and other harnesses keep their previous wire format.

The hub test checks both harnesses. The Cloud integration test counts loopback
requests and disposable writes across retries from separate local stores.
