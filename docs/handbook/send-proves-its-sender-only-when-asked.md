# Every CLI prompt proves its sender

A prompt sent through a local `cmux` or `acpmux` CLI must carry sender proof whenever it names a sender. This keeps the receiving chat from displaying a valid Chief or agent prompt as **Unverified sender**.

## Rule

All prompt-producing CLI paths, including `agents chat new`, `agents chat send`, `acpmux send`, fan-out, and queued or attached sends, use the host sender token belonging to the daemon they actually reached. The client learns that daemon's home during `initialize`, then reads `<home>/sender-token`. A caller's `ACPMUX_SESSION_TOKEN` is still used for caller authentication. The host token proves the named sender to the receiving daemon.

A sender token is included only for a local daemon that advertises sender-token support. Phone and other remote lanes receive no host token. Explicit caller tokens remain authoritative and are never overwritten.

## Regression coverage

The CLI send integration test asserts the token in the delivered prompt and fails when the token is omitted. The agent-message pump test covers the same behavior for `agents chat send` and the phone-lane test verifies that remote lanes do not receive a host token.
