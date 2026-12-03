import { useEffect, useRef, useState } from "react";
import { folderActions, type EditorList, type FolderAction, type FolderHost } from "../folderActions";
import type { Translate } from "../i18n";

export interface HeaderWorktree {
  readonly branch: string;
  readonly base: string;
  readonly mainRoot: string;
  /// A merge, rebase, cherry-pick or revert stopped partway in the worktree: Apply is off until it ends.
  readonly inProgress?: boolean;
}

/// The worktree a `git.status` answer describes, or undefined for a plain checkout or detached head.
export function worktreeOf(value: unknown): HeaderWorktree | undefined {
  const raw = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
  const worktree = (raw.worktree && typeof raw.worktree === "object" ? raw.worktree : {}) as Record<string, unknown>;
  const text = (field: unknown) => (typeof field === "string" ? field : "");
  const branch = text(raw.branch);
  const mainRoot = text(worktree.main_root);
  if (raw.detached === true || !branch || !mainRoot) return undefined;
  return { branch, base: text(raw.base), mainRoot, ...(text(raw.in_progress) ? { inProgress: true } : {}) };
}

/// The last worktree read for each folder on this page: a chat in a folder read before draws its
/// pill in the first render and the read only refreshes it, instead of the pill leaving and coming
/// back (pushing the header tools) on every chat switch (Leo 2026-10-19).
const knownWorktrees = new Map<string, HeaderWorktree | undefined>();

/// The folders this page asked for: the first read of a folder never waits for the page to show.
const askedFolders = new Set<string>();

function subscribeShown(changed: () => void): () => void {
  document.addEventListener("visibilitychange", changed);
  return () => document.removeEventListener("visibilitychange", changed);
}

/// Whether someone can see the page: false behind another tab or in a workspace that does not show.
const pageShown = () => document.visibilityState !== "hidden";
/// `requestIdleCallback`, or a timeout where it is missing (Safari, the test DOM).
const whenIdle = (run: () => void): number =>
  typeof requestIdleCallback === "function" ? requestIdleCallback(run, { timeout: 500 }) : window.setTimeout(run, 0);
const cancelIdle = (id: number): void =>
  typeof cancelIdleCallback === "function" ? cancelIdleCallback(id) : window.clearTimeout(id);

/// The worktree of the chat's folder (a new chat's picked folder too), read again when the folder
/// changes and when `refresh` does (the chat starts or ends a turn, which may switch its branch). A
/// reply for a folder the chat has left does not show.
///
/// A chat nobody looks at holds its read back until it shows, and then reads once for all the turns
/// since: each read is a git process of the session host, and the chats that end turns in a burst
/// ran them in front of the `git.status` of the view the person looked at (Chrome throttles the work
/// of a page that is not shown the same way). The first read of a folder does not wait, so the pill
/// is there in the first frame the person sees. A page that shows again with nothing held back
/// reads nothing, and showing or hiding the page draws nothing by itself.
export function useWorktree(
  folder: string | undefined,
  readStatus: ((cwd: string) => Promise<unknown>) | undefined,
  refresh?: unknown,
): HeaderWorktree | undefined {
  const [found, setFound] = useState<{ folder: string; worktree: HeaderWorktree | undefined }>();
  // The read a page nobody sees holds back: the newest one, for the folder and turn of that moment.
  const owed = useRef<(() => void) | undefined>(undefined);
  useEffect(() => {
    if (!folder || !readStatus) return;
    let current = true;
    const read = () => {
      owed.current = undefined;
      askedFolders.add(folder);
      readStatus(folder).then(
        (value) => {
          const worktree = worktreeOf(value);
          knownWorktrees.set(folder, worktree);
          if (current) setFound({ folder, worktree });
        },
        // A folder that no longer reads (a removed worktree) shows no pill, and is forgotten.
        () => {
          knownWorktrees.delete(folder);
          if (current) setFound({ folder, worktree: undefined });
        },
      );
    };
    // A folder already read shows its pill from that read (`knownWorktrees`): its read again (a chat
    // switched to whose turn runs or ended, `refresh`) waits for an idle slot, out of the switch's commit
    // (settled-page bench, chat_switch stream: ~0.6 ms of `git.status` call on the switch).
    let idle: number | undefined;
    if (!askedFolders.has(folder)) read();
    else if (!pageShown()) owed.current = read;
    else idle = whenIdle(read);
    return () => {
      current = false;
      if (idle !== undefined) cancelIdle(idle);
      // The chat left this folder or this turn: the next effect owes its own read, if any.
      owed.current = undefined;
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- the status is the folder's: a new reader asks nothing new
  }, [folder, refresh]);
  useEffect(
    () =>
      subscribeShown(() => {
        if (pageShown()) owed.current?.();
      }),
    [],
  );
  if (!folder || !readStatus) return undefined;
  return found?.folder === folder ? found.worktree : knownWorktrees.get(folder);
}

/// The worktree pill's folder rows (the worktree is the chat's folder): Open in Editor, Reveal in
/// Finder, Open Terminal Here and Copy Path. The other editors stay in the chat menu's Folder ▸
/// Open In: the popover holds no submenu.
export function worktreeFolderActions(host: FolderHost, editors: EditorList | undefined, t: Translate): FolderAction[] {
  return folderActions(host, editors, t).filter((action) => action.key !== "openIn");
}
