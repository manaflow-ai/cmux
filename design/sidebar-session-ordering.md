# Claude sidebar session ordering proposal

Leo said, “Claude sidebar sessions keep switching order.” This proposal makes the row order predictable while preserving the existing workspace, group, pin, fold, and machine placement rules in [the sidebar spec](https://github.com/manaflow-ai/cmux/blob/feat-cmux-next/design/sidebar.md).

## Problem

A Claude session can receive a status, title, or transcript update while the person is reading another row. If the projection derives its array from the latest activity on every update, that session moves under the pointer and the reader loses their place. A session should change position only for an explicit ordering action or for a clearly chosen policy.

The existing placement pipeline remains the source of truth:

- `SidebarSessionTreeFeed` resolves session identity and parent lineage.
- `SidebarSessionTree` builds the visible tree.
- `SidebarLayout.make` projects rows into the current section.
- `KeyboardReorder` maps a drag or keyboard move to a stored insertion slot.
- `RustSidebarDocListing` preserves group sort and stored order.

This proposal changes the ordering policy at the projection boundary. It does not add a second session registry.

## Shared rules

- Match by the existing agent-session record and stable session id. Never use the display title as an identity.
- Keep a session in its current section, group, machine header, fold, and pin state.
- A title, status, token-count, transcript, or harness update never changes stored order by itself.
- Drag, keyboard reorder, pin/unpin, move-to-group, and an explicit sort command are the only user actions that write order.
- Rows keep their current identity and frame when an update arrives. A visible row may update its subtitle and badge in place.
- A session that is newly created gets one insertion slot. The slot is retained after the session is closed and reopened.
- When a session is missing temporarily, retain its slot. If the persisted record is authoritatively closed, prune it using the existing closed-history rules.
- All variants use one scroll area and keep the existing compact and comfortable row metrics.

## Variant A — pinned position

The first placement is sticky until the person moves the row. Activity never reorders a section.

### Mockup

```text
Sidebar · Claude sessions                         Cmd-Opt-↑/↓ reorder
┌────────────────────────────────────────────────────────────────────┐
│ This Mac                                                          │
│   ● fix auth timeout                         working               │
│   ● update docs                             finished              │
│   ● investigate flaky test                  needs you             │
│                                                                    │
│ [new session] inserts below the selected row, then stays there    │
└────────────────────────────────────────────────────────────────────┘
```

### State transition

```text
initial order       [auth, docs, flaky]
docs receives text  [auth, docs, flaky]   (subtitle changes in place)
drag flaky above    [auth, flaky, docs]   (persist insertion slot)
flaky receives text [auth, flaky, docs]   (no jump)
```

### Strengths and costs

- Strongest spatial memory. A reader can leave and return to the same row.
- Lowest implementation and rendering risk because the current stored order remains authoritative.
- Recency is visible through badges and subtitles, not position.
- People who use the sidebar as a recent list must explicitly reorder or choose another policy.

## Variant B — last-touched, stable while visible

A session may move toward the top of its section after activity, but only while it is outside the visible viewport. A visible row stays put until the reader leaves that viewport. The next move is coalesced and animated once, after the row is no longer visible.

### Mockup

```text
Sidebar · Claude sessions                         last touched
┌────────────────────────────────────────────────────────────────────┐
│ This Mac                                                          │
│   ● auth timeout                         selected · visible         │
│   ● docs                                  visible                   │
│   ● flaky test                            below viewport            │
│                                                                    │
│ flaky receives text → stays below while visible                   │
│ scroll down → [flaky, auth, docs] moves once, with one insertion  │
└────────────────────────────────────────────────────────────────────┘
```

### State transition

```text
initial order       [auth, docs, flaky]
flaky receives text [auth, docs, flaky]   (flaky is visible, queue touch)
reader scrolls      [auth, docs, flaky]   (no jump while visible)
flaky leaves view   [flaky, auth, docs]   (one coalesced move)
```

### Guardrails

- “Visible” means the row intersects the sidebar list viewport, including the warm virtualizer window.
- The selected row is always stable while selected.
- Coalesce repeated updates to one pending move per session.
- Do not move a row across a group, machine section, pinned block, or fold.
- Announce a move through the existing accessibility update, with the destination section and position.

### Strengths and costs

- Gives recent work a useful position without moving content under the pointer.
- Adds viewport bookkeeping and a pending-move state.
- A reader who scrolls continuously can see a row move when it leaves the viewport, so the transition needs a single, calm animation.

## Variant C — manual order

The sidebar never infers order. Every section exposes a visible “Organize” menu with Manual selected by default. Manual order is changed only by drag or keyboard actions. The menu can later host an explicit “Recent” policy without changing the stored manual order.

### Mockup

```text
Sidebar · Claude sessions                  Organize ▾  Manual ✓
┌────────────────────────────────────────────────────────────────────┐
│ This Mac                                                          │
│   ⠿ auth timeout                           working                 │
│   ⠿ docs                                   finished                │
│   ⠿ flaky test                             needs you               │
│                                                                    │
│ Organize                                                         │
│   ✓ Manual      Name       Recent                                │
└────────────────────────────────────────────────────────────────────┘
```

### State transition

```text
manual order         [auth, docs, flaky]
docs receives text   [auth, docs, flaky]   (no reorder)
Organize → Recent   [flaky, auth, docs]   (projection only)
Organize → Manual   [auth, docs, flaky]   (stored order returns)
```

### Strengths and costs

- Makes the policy explicit and gives people a direct way to opt into recency.
- Preserves manual order when switching away from and back to Manual.
- Adds a menu, sort indicator, and accessibility labels.
- A “Recent” projection must follow the existing group-sort contract. It must never rewrite the stored insertion slots.

## Recommendation

Recommend **Variant A, pinned position**, for the first fix. It directly removes the disruptive reorder, requires no new default, and matches the current sidebar rule that a sort never rewrites stored order. Variant C is the follow-up if people ask for a visible policy switch. Variant B is appropriate only if a measured use case shows that recency is more valuable than spatial memory.

## Acceptance matrix

| Scenario | A pinned | B stable-while-visible | C manual |
|---|---:|---:|---:|
| Transcript update to a visible row | stays | stays | stays |
| Transcript update to an off-screen row | stays | moves once outside viewport | stays |
| Title change | stays | stays | stays |
| Drag or Cmd-Opt-Up/Down | moves and persists | moves and persists | moves and persists |
| Close and reopen | returns to slot | returns to slot unless a pending move was committed | returns to slot |
| Group or machine move | explicit action only | explicit action only | explicit action only |
| Scroll position under update | unchanged | unchanged while visible | unchanged |
| Stored order rewritten by projection | never | never | never |

## Verification plan

The implementation PR should add reducer and view tests for each row in the matrix, including a 3,000-session virtualized list, a selected row receiving rapid updates, and a row entering/leaving the viewport with pending touches. The UI shell gallery should show all three mockups in compact and comfortable density, light and dark appearance.

The DEV verification receipt must include:

- exact PR head and the `cmux-ci compile-check --app` result;
- a live DEV screenshot of each variant with one selected, one working, and one finished session;
- a scroll test proving a visible row does not move after a transcript update;
- the persisted insertion slot after close and reopen.

This is a design proposal only. Pick among the three variants with design-propose (cmuxterm-hq
docs/design/design-propose.md) before an implementation merges.
