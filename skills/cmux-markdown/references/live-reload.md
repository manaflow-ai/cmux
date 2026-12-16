# Live Reload Behavior

## cmux NEXT

The Markdown page subscribes to file changes. With no unsaved edits, a
changed file replaces the displayed text in place. Notifications carrying
the saved hash are ignored, and changes for a file the page has already
left are ignored. A disk change during a save is held until the save settles.

If the editor has unsaved text, a different disk version raises a conflict
banner and cancels pending autosave. **Reload** discards the local edits and
uses the disk text; **Keep Mine** explicitly saves the local version. A deleted
file raises the conflict banner without the Reload choice. Remote file
unavailability is a separate notice and leaves the displayed text intact.

Ordinary Cmd-R reloads the current file in place after saving pending edits;
a conflict, failed save or failed read can prevent it. Prefer leaving the tab
open while working, and inspect any conflict before writing again.

The implementation is in
[`webviews/src/pages/markdown/store.ts`](../../../webviews/src/pages/markdown/store.ts)
and its [host contract](../../../webviews/src/pages/markdown/host.ts). The
[file page watcher interface](../../../Packages/macOS/CmuxNext/Sources/CmuxNextFiles/FilePageWatching.swift)
covers local and remote files. These are the implementation's current
semantics; the Classic timing details below do not apply to NEXT.

## Classic cmux

The rest of this page describes the Classic Markdown panel.

The panel watches the file with a kernel-level watcher (`DispatchSource` with `O_EVTONLY`) for write, extend, delete, and rename events, and re-renders on change.

## Supported write patterns

Direct writes (`echo >>`), editor saves, atomic replace (write temp then rename), `sed -i`, VS Code/IDE saves, and progressive agent writes all work. Most of these are atomic replace under the hood.

## Atomic file replacement

An atomic replace shows up as a delete event followed by a new file at the same path. The panel detects it, re-reads immediately (in case the rename already landed), waits 500 ms and checks again if the file is missing, then reconnects the watcher to the new inode.

## File unavailable state

If the file is deleted and does not reappear within the retry window, the panel shows a "file unavailable" state with the original path and stays open until the user closes it. It does not reconnect if the file later reappears; close and reopen the panel.

## Performance

Re-reads are dispatched to the main thread and run synchronously, so files over ~100KB can cause brief UI hitches during re-render; split very large documents. The watcher itself runs on a low-priority background queue with negligible CPU impact.
