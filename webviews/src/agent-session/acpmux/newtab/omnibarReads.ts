// The omnibar's late sources (plans/cmux-next/omnibar-suggestions.md, phase B): reads that answer
// after the keystroke that asked, never inside it. The rows draw from what the page already holds
// on every key (launchRows.ts); this adds a typed path's subfolders once the field stays still,
// and a read for older text is dropped when it lands.
import { useEffect, useMemo, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { FolderListing } from "./launchRows";

/// How long before a typed path's folder is listed: a path is typed a part at a time.
export const FOLDER_LIST_SETTLE_MS = 60;
/// Folder answers kept per page (a path typed back and forth reads each folder once).
const LISTINGS_KEPT = 32;
const NOOP = () => {};
const RETURN_UNDEF = () => undefined;
const EMPTY_LISTINGS: ReadonlyMap<string, readonly string[]> = new Map();
const EMPTY_FOLDERS: readonly string[] = [];

/// The host's `folder.complete`: the subfolders of an absolute folder, names only.
export type CompleteFolder = (path: string) => Promise<readonly string[] | undefined>;

/// The subfolders of `parent` (absolute), once its listing lands; undefined before that, for no
/// parent and when the host cannot list it. A folder read before shows its last answer at once
/// and is read again each time the path comes back to it, so a folder made since shows.
export function useFolderListing(parent: string | undefined, complete: CompleteFolder | undefined) {
  const [listings, setListings] = useState<ReadonlyMap<string, readonly string[]>>(EMPTY_LISTINGS);
  const known = parent ? listings.get(parent) : undefined;
  // `complete` may be a new function on every parent render: keep the latest in a ref, so a render
  // never restarts the wait or drops an answer on its way. Written after commit, never during render.
  const latest = useRef(complete);
  useEffect(() => {
    latest.current = complete;
  });
  const can = Boolean(complete);
  useEffect(() => {
    if (!parent || !can) return undefined;
    let live = true;
    let done = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: () => void = NOOP;
    const start = Date.now();
    const dueAt = start + FOLDER_LIST_SETTLE_MS;
    const trigger = () => {
      if (done || !live) return;
      done = true;
      timer = undefined;
      unsubscribe();
      const read = latest.current;
      if (!read) return;
      Promise.resolve(read(parent))
        .then((folders) => {
          if (!live) return;
          const answer = folders ?? EMPTY_FOLDERS;
          setListings((before) => {
            const was = before.get(parent);
            if (was && sameNames(was, answer)) return before;
            const next = new Map(before);
            next.delete(parent);
            next.set(parent, answer);
            while (next.size > LISTINGS_KEPT) next.delete(next.keys().next().value!);
            return next;
          });
        })
        .catch(RETURN_UNDEF);
    };
    const arm = (now = Date.now()) => {
      if (done || !live || timer !== undefined || isPageHidden()) return;
      const remaining = Math.max(0, dueAt - now);
      if (remaining === 0) {
        trigger();
        return;
      }
      // timeout: debounce omnibar folder completion until typing settles (hibernates while hidden)
      timer = setTimeout(trigger, remaining);
    };
    arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
          return;
        }
        arm();
      });
    }
    return () => {
      live = false;
      done = true;
      unsubscribe();
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [parent, can]);
  return useMemo(
    () => (parent && known ? ({ parent, folders: known } satisfies FolderListing) : undefined),
    [parent, known],
  );
}

function sameNames(a: readonly string[], b: readonly string[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}
