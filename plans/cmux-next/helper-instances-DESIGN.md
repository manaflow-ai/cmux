# Helper app instances: identity and links

Requested 2026-12-21 (user): the same helper app used across several instances, each with a link so that it is
recoverable. A first version also stored each instance's data in cmux; on 2026-12-22 the user chose ids and links
only: a helper keeps its own data, under the id cmux gives it. The wire is PROTOCOL.md, "Tabs that last".

## Identity

The durable tab id (`tab_<32 hex>`) is the instance id; its link is `cmux://tab/<id>` in the running build's own scheme
(durable-links-DESIGN.md). No second id exists.

| Event | Id |
| --- | --- |
| Helper restart, crash, rebuild | same |
| cmux relaunch (the tab returns Paused, Start is the person's) | same |
| Tab moved to another pane or workspace of this Mac | same |
| Closed, then reopened by link, Reopen Closed Tab or a stash | same |
| Helper opened again, `surface.request` | new |

- The page tab store tells the page's provider which store tab a page is, instead of the provider asking which pane
  shows it: `store_tab` was null whenever the tab's workspace was not on screen.
- cmux sends `surface.open` once the id is known (the daemon's reply to the tab's creation), at most 5 seconds later, so
  a helper builds its view once, with its data.
- No id: a tab of this app only, a tab of another machine's workspace (cmux does not start this Mac's program from
  there after a relaunch), an incognito tab, a build in Preview, and every version 1 helper (it has no `surface.open`).
- Preview is told no tab because until Use This Build it can be anyone's code at that path. The click starts a version 2
  build again, now with its tabs; none of the person's input reached it before, so nothing is lost.

## When a tab is gone for good

The helper asks (`tabs.check`), cmux answers for each link. There is no event: a helper that was not running would miss
it, and cmux would have to store and retry it.

- The daemon decides (`closed.lookup`, a read only the verified Mac app may make). Its tab rows are never deleted, only
  marked closed, so it tells a tab it once had from one it never had. A closed tab comes back under its id only from a
  closed group or a stash; a tab named in neither is `gone`. The record is written in the transaction that closes the
  tab, so there is no moment between the two.
- Anything else is `unknown`: no such row, a daemon that is away, a link that is not this cmux's.
- A closed tab's row no longer says which helper it showed, so the app keeps the ids it gave each helper (the newest
  2,000, in its defaults) and answers a helper about those alone. Losing that list makes tabs `unknown`, never `gone`.

## Not here

Storage in cmux for helpers, an App Sandbox for them, and links to panes, workspaces and screens.
