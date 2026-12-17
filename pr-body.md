Leo, 2026-12-04: "closing tabs is really slow for some reason. it's like... waiting for a tab to load then closing instead of just closing it?"

## Cause

A person's close of a Chromium tab (Cmd-W, the close button) called `TryCloseBrowser` (`CEFTab.beginUserClose`). Chromium then sends the close's beforeunload to the renderer and waits for its answer before it closes the tab. Until it closes, the tab stays in its strip (`PageClosingTabs`). An idle renderer answers in a few ms. A renderer whose main thread is busy (a page still loading or running script) answers late, up to Chromium's 500 ms unload timeout. That matches "waiting for a tab to load then closing".

## Fix

Chromium runs a beforeunload question only for a page that had user activation. A page that no input ever reached cannot ask, so its close needs no round trip to the renderer.

- `CEFTab.mayHaveUserActivation` is a sticky flag. It is set by any of these:
  - the person's mouse down, mouse up or key on the page (`CEFLinkClickTracker.onGesture`)
  - an agent's script run with a gesture
  - any DevTools `Input.*` call, or a call with `userGesture: true`
  - any raw message from an agent's DevTools relay
- It is never cleared, so later documents in the tab err on the safe side.
- Without the flag, `beginUserClose` returns false and the tab closes now.
- A page that was used still decides as before: its dialog shows, and Stay keeps the tab.

## Before / after

Measured in a leased DEV build (real CEF) with the same harness, `scripts/cmux-next/tab-close-latency.py`, 15 rounds per case. Each value is ms from the request to the first frame without the tab.

| Close of | Before median | Before p90 | After median | After p90 |
|---|---|---|---|---|
| a page whose script still runs at load (Cmd-W) | 531.9 | 544.6 | **28.6** | **33.2** |
| a page whose script keeps its renderer busy (Cmd-W) | 100.2 | 388.6 | **28.6** | **33.0** |
| a fully loaded page (Cmd-W) | 44.8 | 61.5 | 43.9 | 56.1 |
| a page mid-load, slow server (Cmd-W) | 46.5 | 64.0 | 34.6 | 62.4 |
| a page navigating to a slow server (Cmd-W) | 46.6 | 56.0 | 46.2 | 50.6 |
| a used page whose beforeunload returns nothing (Cmd-W) | 42.6 | 57.8 | 46.7 | 70.6 |
| the shown tab, destination held (Cmd-W) | 40.2 | 49.7 | 46.2 | 62.6 |
| a background tab (close button) | 25.3 | 31.3 | 26.2 | 33.5 |
| a never-shown tab (close button) | 22.8 | 28.8 | 23.5 | 31.4 |
| 4 tabs, 4 Cmd-W at once (total, polled) | 108.8 | 117.7 | 107.9 | 120.5 |

- The used-page beforeunload row still goes through the page, as intended.
- A page whose handler asks still shows its question after the person's key (checked on the DEV build). Return (Leave) then closes it.
- Cmd-W and the close button were both measured. Only Cmd-W on a shown page with a busy renderer was slow.

## Test

`CEFUserCloseActivationTests` (Tests/CmuxNextBrowserTests/CEFHandoffCloseTests.swift):
- A page nobody used closes without `TryCloseBrowser`.
- A page the person clicked, or released on, still decides.
- A page an agent sent `Input.*` to still decides.

The first test fails with the guard off (commit e7ec706, put back in the next commit) and passes with it on.


Swift-growth: The deadlock fix keeps lifecycle and user-close coordination in the CEF Swift layer, where these AppKit/CEF callbacks and shutdown sequencing run.

🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-0f7b9b681f5afcda4b97)
