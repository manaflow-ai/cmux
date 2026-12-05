# Extensions hear typing and window focus, and play host effects (`terminal.input`, `window_record.changed`, `effect.sparks`, `effect.shake`)

- Section: Extensions
- Mac sends: daemon app stream `terminal.input` {terminal, count} (scope `terminal_typing:read`); `window_record.changed` after a window record write (records carry `selected_tabs`, `focused_pane`, `order`, `screen_id`); app host ops `effect.sparks {terminal?, intensity?, color?, text?}` and `effect.shake {intensity?}` (scope `effect:write`), answered by the Mac app
- Phone: none; the phone runs no extension hosts and writes no window records
- State: not from a phone
- Notes: effects are Mac window chrome (a spark burst and an optional short value such as a combo count at a terminal's cursor, a window nudge), off under Reduce Motion; extensions run in the Mac's or a Cloud machine's daemon, never on the phone.
