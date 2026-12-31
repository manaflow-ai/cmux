# Retrying a prompt while a moved chat loads its history

A client can send a prompt while the destination holds only the last turns.
If that loads the prompt index, installing the older segment now discards
the partial index. The next lookup rebuilds it from the complete log using
the existing off-worker scan. This can cost one extra index load for such a
move. It adds no work to an ordinary send in a chat that stayed in place.

On a moved chat, a marked resend checks the pending-history note off the
worker. While the note exists it also checks the prompt ledger and log
before claiming the ID. A missing ID gets a retryable error. This lets
fresh sends continue and leaves known IDs on their usual duplicate path.
An unmarked request with no visible record is indistinguishable from a new
send until the earlier segment arrives.

From `cmux-tui`, run `cargo test -p acpmux --test hub_integration retries_after_a_tail_first_move`.
Retry one ID before and after installation. The source ran it once. Only
fresh IDs should reach the destination agent, even for identical text.
