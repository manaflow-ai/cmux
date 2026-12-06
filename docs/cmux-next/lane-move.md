# Moving a chat and its checkout

Run `acpmux session move CHAT --machine DEST`. An SSH checkout move carries
tracked edits, deletions, staging state and safe untracked files by default.
`--leave-dirty` explicitly leaves edits on the source. `--carry-changes`
remains accepted. A named `--cwd` uses the existing destination folder.

A checkout can register build/cache directories in `.cmux/lane-data.json`:

```json
["target", "node_modules", ".cache/build"]
```

Paths are relative to the checkout root, including when the chat works in a
subfolder. Register only untracked directories the checkout owns; tracked data roots are refused. Repository metadata,
credential paths, overlapping roots and roots escaping through symlinks are
refused. Registered data transfers automatically; no move flag enables it.

The driver relays rsync between the source and destination, so they need not
reach each other. Both need rsync installed. A live pass stages the data in a
private destination folder; after the chat freezes, a final delta includes
changed and deleted files. Installation precedes session commit. Failure keeps
the source chat recoverable and its files intact. Destination data roots must
be absent: existing data is never overwritten. If session commit fails after data
installation, that destination copy is retained for recovery and a retry needs
a fresh checkout or an explicit recovery of that copy. Moving back to a
retained checkout with registered data has the same requirement.

The source checkout and registered data stay available for recovery. The
session transfer fences the source writer through its moved-to record.
Physical source deletion is outside this command.

JSON output includes `moves[].receipt` with schema `move-receipt/1`. The driver
also appends it to `~/.cache/moves/receipts.jsonl`. Lane-data byte counters
measure the relayed rsync protocol, including framing, separately from history
and checkout patches. Unmeasured counters and rollback outcomes remain null.
`pause_ms` measures the frozen interval; `seconds` measures the whole move.
This path uses existing session-transfer protocols and works with older peer
daemons. Hub-only and snapshot moves retain their existing folder behavior.
