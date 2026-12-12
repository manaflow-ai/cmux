# Notice to PL-acpmux: fork lineage native-history reads (2026-12-12)

The forked-chat scrollback change adds bounded lineage traversal in `hub/fork_lineage.rs` and
connects it to `_acpmux/native_history`. A fork's `.forked-from` link is accepted only when its
parent's `.forks` record names the same child and both transcripts are regular files owned by the
same user. The page reader follows earlier sibling forks and then the parent, with one transcript
per chained cursor and a maximum depth of 31. The fixture tests cover sibling ordering, copied
message boundaries, duplicate suppression, missing or unconfirmed links and symlink rejection.

The hop reads link metadata and a bounded cursor mark before paging the older file. It does not add
work to the live token path. The existing native-history page bound and semaphore still apply to
each older transcript read.
