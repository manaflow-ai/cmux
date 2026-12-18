# Moving a chat and its checkout

Run `acpmux session move CHAT --machine DEST`. An SSH checkout move carries
tracked edits, deletions, staging state and safe untracked files by default.
`--leave-dirty` explicitly leaves edits on the source. `--carry-changes`
remains accepted. A named `--cwd` uses the existing destination folder.

For an isolated daemon or a specific remote build, set `ACPMUX_MOVE_PEERS` on
this command's driver to a JSON object keyed by the **exact SSH destination**
from its peer configuration (for example `user@source`, not a display name):

```sh
ACPMUX_MOVE_PEERS='{"user@source":{"binary":"/tmp/source-acpmux","acpmux_home":"/tmp/source-state"},"user@destination":{"binary":"/tmp/destination-acpmux","acpmux_home":"/tmp/destination-state"}}' \
  acpmux session move CHAT --from SOURCE --machine DEST
```

Each selector accepts `binary`, `acpmux_home`, or both. Paths must be plain
absolute paths without `.` or `..` components. Unknown fields and invalid
selectors fail before move discovery. A selected state directory must already
exist with its daemon running; selection never installs a binary or creates a
daemon. It clears an inherited remote `ACPMUX_SOCKET` so that socket cannot
redirect discovery away from the selected state. The selected binary runs both
`daemon status` and `harness list`; the returned socket is used by subsequent
transfer RPCs and reconnection. This applies to SSH `--from`, named and automatic
SSH destinations, and stale-move recovery. An unmapped destination keeps its
normal binary/state discovery. The SSH user's login home still determines
checkout locations and free-space checks. Local and hub-only moves retain their
existing daemon selection.

A checkout can register build/cache directories in `.cmux/lane-data.json`:

```json
["target", "node_modules", ".cache/build"]
```

Paths are relative to the checkout root, including when the chat works in a
subfolder. Register only untracked directories the checkout owns; tracked data roots are refused. Repository metadata,
credential paths, overlapping roots and roots escaping through symlinks are
refused. Registered data transfers automatically; no move flag enables it.

The driver relays rsync between the source and destination, so they need not
reach each other. Both need rsync and Python 3 installed; source cleanup also
requires lsof. Destination-local staging owns its relay process group independently
of the async runtime and observes pipe-writer closure before reporting cleanup
complete. A live pass stages the data in a
private destination folder; after the chat freezes, a final delta includes
changed and deleted files. If the pre-copy stage and the prepared checkout are on different filesystems, the destination first copies that stage into a private checkout-local directory. This extra local copy contributes to the frozen interval; it is not network transfer accounting. The original stage stays recoverable until copying completes, and both stages are reclaimed on completion or a handled failure. Registered roots on additional nested mounts fail closed; use a destination without nested mount points. Installation precedes session commit. Failure keeps
the source chat recoverable and its files intact. Destination data roots must
be absent: existing data is never overwritten. If session commit fails after data
installation, that destination copy is retained for recovery and a retry needs
a fresh checkout or an explicit recovery of that copy.

While frozen, the command reads back every checkout entry, including registered
lane data, with content hashes. A mismatch aborts and keeps the source intact;
register ignored build directories so they travel too. This readback currently
hashes the full checkout and contributes to the measured pause. Before retirement,
Git metadata is streamed into an opaque archive in a private destination recovery
directory outside the active checkout. Its path is in
`receipt.readback.git_recovery`. Local branches, stashes, reflogs and repository
config/hooks are preserved without activating source hooks/config on the
destination. Linked worktrees include their private Git state and shared metadata
and objects, so later source pruning cannot remove the recovery copy. This archive
copy and its readback also contribute to pause; `git_archive_bytes` and
`git_archive_seconds` report their measured cost. This archive is for manual
recovery. Metadata symlink dependencies, object alternates and removing a
standalone repository that owns other linked worktrees are refused, preserving
their source dependencies. After the target
session commits and its identity/folder read back, the source checkout is retired
and removed. A changed source or an open source file/working directory fails cleanup and stays available for recovery.
A checkout still used by another local session stays until its last session moves.
`--leave-dirty` and a named `--cwd` keep their existing source-retention behavior.
A cleanup error reports that the session moved and the source cleanup is incomplete;
`receipt.source_retained` and `receipt.readback` expose those separate outcomes.

JSON output includes `moves[].receipt` with schema `move-receipt/1`. The driver
also appends it to `~/.cache/moves/receipts.jsonl`. Lane-data byte counters
measure the relayed rsync protocol, including framing, separately from history
and checkout patches/Git recovery metadata. Unmeasured counters and rollback outcomes remain null.
`pause_ms` measures the frozen interval; `seconds` measures the whole move.
This path uses existing session-transfer protocols and works with older peer
daemons. Hub-only and snapshot moves retain their existing folder behavior.
