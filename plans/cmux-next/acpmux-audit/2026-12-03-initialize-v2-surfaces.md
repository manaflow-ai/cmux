# `initialize` names the `acpmux.v2` surfaces this daemon serves

Branch `chat-open-surfaces-acpmux`. A client learned that a daemon serves no v2 surface only by
asking for one and being refused. The agent pane asked for its chat rows on every new page: a host
open, an attach with `hold`, the sub's `surface_off`, a detach and a second attach, before the chat
drew from v1. `acpmux.v2` is empty by default, so that was every cold open of a chat.

- The `initialize` reply's `_meta.acpmux` gains `v2Surfaces: string[]`: `config.acpmux_v2.enabled()`
  of this run, sorted, `[]` when none (`server/requests/initialize.rs`). The set is the one
  `daemon.rs` `v2_handle` registers at start, and a config reload keeps it (`hub/catalog_reload.rs`),
  so it holds for the daemon's life.
- Sent to `Origin::Local` and `Origin::LocalApp` only. A Web or peer connection gets no field, as a
  daemon from before it: such a client asks as it did.
- A name in the list says the config has the surface on, not that a sub is granted: a daemon with a
  store in memory lists `chat` and still refuses the sub, and the client falls to v1 as before. A
  name not in the list is never served on this run.
- Left out while a config write holds the lock (`try_read`): the handler stays synchronous, and the
  client then asks.
- No new request, no change to the `_acpmux/v2` upgrade, no cost on any other path.
