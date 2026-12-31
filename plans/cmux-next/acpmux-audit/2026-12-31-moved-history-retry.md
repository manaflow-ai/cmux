# Retrying a prompt after the rest of a moved chat arrives

A client can send a prompt while the destination holds only the last turns.
If that loads the prompt index, installing the older segment now discards
the partial index. The next lookup rebuilds it from the complete log using
the existing off-worker scan. This can cost one extra index load for such a
move. It adds no work to an ordinary send in a chat that stayed in place.

From `cmux-tui`, run `cargo test -p acpmux --test hub_integration retries_after_a_tail_first_move`.
The second connection retries a prompt from the older segment and then sends
the same text under a fresh ID. Only the fresh ID should reach the agent.
