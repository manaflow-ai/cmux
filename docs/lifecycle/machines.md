# Lifecycle flow: machines (add, connect, lose the network, sleep and wake, remove)

Part 3 of the lifecycle-flows audit. Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to
audit and just have down pat for everybody".

Scope: a remote Mac or Linux VM the person adds to cmux NEXT (not a cmux Cloud machine, except where they share code).

## The path

| # | Step | What it should look like | Code |
|---|------|--------------------------|------|
| 1 | Add a machine | (mapping in progress) | |
| 2 | First connect | | |
| 3 | Network lost | | |
| 4 | Network back, reconnect | | |
| 5 | Local Mac sleeps and wakes | | |
| 6 | Remote machine sleeps and wakes | | |
| 7 | Remove the machine | | |

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty `ACPMUX_HOME`; add a second fleet Mac as the remote.
- Existing profile: the same, starting from a profile that already has machines, chats and terminals on them.

| Step | Fresh | Existing | Bug | PR |
|------|-------|----------|-----|----|
| (walk pending) | | | | |

## Journey test

(pending)
