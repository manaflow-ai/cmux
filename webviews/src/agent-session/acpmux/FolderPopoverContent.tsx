import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import React, { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { Button } from "../../ui/Button";
import { Combobox } from "../../ui/Combobox";
import { Tooltip } from "../../ui/Tooltip";
import { Popover } from "../../ui/Popover";
import { focusRoute } from "../../ui/focusRoute";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import { BranchGlyph } from "./BranchGlyph";
import type { BrowseRequest, BrowseResult } from "./browseProject";
import { useLocationShortcut } from "./composerControls";
import { MenuFolderIcon, PlusIcon } from "./ComposerPickers";
import { ExtraFolderList } from "./ExtraFolderList";
import type { ExtraFolderRows } from "./extraFolders";
import { pushWidestLine, type FitLine } from "./folderFit";
import { LockIcon, GitHubGlyph } from "./GitHubIcons";
import { folderUsedAt, mergeByRecentUse, readAddedRepos, rememberAddedRepo, type AddedRepo } from "./addedRepos";
import { githubFolder, githubFolderRepo, type GitHubStatus, reopenAfterConnect } from "./githubRepos";
import { isGitHubLocation, keptRows, shownRows, type RowBlock, type ShownRows } from "./folderRows";
import { useT } from "./i18n";
import { FOLDER_MENU_LIST_CAP, folderMenuShortest, useLocationOpener, useLocationPopover } from "./locationPopover";
import { ProjectBadge } from "./ProjectBadge";
import { projectSuffixes } from "./projectSuffix";
import {
  folderRepo,
  groupByRepo,
  isMainCheckout,
  shownRepoRows,
  worktreeName,
  type ProjectRepo,
  type RepoGroup,
  belowCheckout,
} from "./projectRepos";
import { SourcePicker, type SourcePickerOptions } from "./SourcePicker";
import { matchesSourceQuery, menuCloudFolders } from "./sourcePickerModel";

const NO_REPOS: readonly AddedRepo[] = [];
const EMPTY_STRINGS: ReadonlySet<string> = new Set();
const EMPTY_SECTIONS: ReadonlyMap<string, string> = new Map();
const EMPTY_FIT: FitLine[] = [];
const EMPTY_ROW_BLOCKS: RowBlock[] = [];
const STATIC_VIRTUAL_ROWS = { estimate: 28 };
/// A folder named by a bare UUID (a chat's or a workspace's private folder): never a project to pick (cmux#53226).
const UUID_FOLDER = /\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/*$/i;
const ROOT_ONLY = /^\/+$/;
const PATH_PREFIX = /^(?:\/|~\/)/;

type PreparedFolderGroups = {
  current: string | undefined;
  groups: RepoGroup<FolderChoice>[];
  suffixes: Map<string, string>;
  cloned: ReadonlySet<string>;
  groupByMember: Map<string, RepoGroup<FolderChoice>>;
};
const EMPTY_PREPARED: PreparedFolderGroups = {
  current: undefined,
  groups: [],
  suffixes: new Map(),
  cloned: EMPTY_STRINGS,
  groupByMember: new Map(),
};
const preparedFolderGroupsCache = new WeakMap<readonly FolderChoice[], PreparedFolderGroups>();

function prepareFolderGroups(folders: readonly FolderChoice[], current: string | undefined): PreparedFolderGroups {
  const cached = preparedFolderGroupsCache.get(folders);
  if (cached && cached.current === current) return cached;
  const offered: FolderChoice[] = [];
  const cloned = new Set<string>();
  for (let i = 0; i < folders.length; i += 1) {
    const folder = folders[i]!;
    if (ROOT_ONLY.test(folder.id) || UUID_FOLDER.test(folder.id)) continue;
    offered.push(folder);
    const gh = folder.repo?.github;
    if (gh) cloned.add(gh.toLowerCase());
  }
  const groups = groupByRepo(offered, current, "main");
  const suffixes = projectSuffixes(groups.map((group) => ({ cwd: group.lead.id, label: group.name })));
  const groupByMember = new Map<string, RepoGroup<FolderChoice>>();
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    for (let m = 0; m < group.members.length; m += 1) {
      groupByMember.set(group.members[m]!.id, group);
    }
  }
  const prepared: PreparedFolderGroups = { current, groups, suffixes, cloned, groupByMember };
  preparedFolderGroupsCache.set(folders, prepared);
  return prepared;
}

export type FolderChoice = { id: string; label: string; repo?: ProjectRepo };

/// The composer folder chip. Projects scroll above the actions; Add project opens the source picker.
/// One list, most recently used first (cmux#53226): folders plus GitHub repos added as projects (addedRepos.ts),
/// never the whole account. A folder cloned from a repo (`origin`) is that repo's one row, with the GitHub glyph;
/// a repo is listed apart only while no folder is a clone of it. GitHub is read only when Add project opens.
/// A Cloud machine's folders keep their machine heading.
export function FolderPopoverContent({
  initialOpen = false,
  label,
  menu,
  face,
  folders,
  current,
  currentPeer,
  onPick,
  onBrowse,
  onNewWorktree,
  onNoProject,
  newProject = false,
  extra,
  sources,
  cloningRepository,
  pendingRepository,
  macPaths = false,
  remote = false,
}: {
  /// Open immediately on first commit after the lazy popup chunk resolves.
  initialOpen?: boolean;
  label: string;
  /// The name automation opens it by (`openPicker`).
  menu: string;
  /// The strip control's face (icon, name, chevron).
  face: React.ReactNode;
  folders: FolderChoice[];
  /// The folders belong to another machine (SSH environment, remote chat), so rows never ask this Mac for a project icon (ProjectBadge reads this Mac's disk).
  remote?: boolean;
  current?: string;
  currentPeer?: string;
  onPick(cwd: string): void;
  /// The host's folder panel: Add folder….
  onBrowse?(request?: BrowseRequest): Promise<BrowseResult> | BrowseResult | void;
  /// New Worktree of the current folder.
  onNewWorktree?(): void;
  /// Clear the selected folder so the chat starts in its private folder.
  onNoProject?(): void;
  /// A new empty project is chosen: it has no folder yet, but it is not No folder.
  newProject?: boolean;
  extra?: ExtraFolderRows;
  /// New-chat project sources. Other consumers open directly on the folder list.
  sources?: SourcePickerOptions;
  cloningRepository?: string;
  /// A GitHub repo picked with This Mac, not yet checked out: Return checks it out (cmux#53226).
  pendingRepository?: string;
  /// Cloud picked for a chat from this Mac, whose list is this Mac's folders (ComposerContext cloudListsThisMac):
  /// a typed Mac path is offered too, and the Cloud start copies it.
  macPaths?: boolean;
}) {
  const t = useT();
  const [query, setQuery] = useState("");
  const typed = query.trim();
  const [sourcesOpen, setSourcesOpen] = useState(false);
  // Add project's page to reopen on: GitHub, after a Connect to GitHub.
  const [sourcesPage, setSourcesPage] = useState<"github">();
  // Connect to GitHub sends the person to the browser and closes the palette. If it ends connected, the palette
  // reopens on its GitHub page (cmux#53226: "it should connect and then this menu should remain open with all of the github repositories afterwards").
  // Armed by that close with the status GitHub had; the next status read decides. Connected reopens; anything else
  // (cancelled in the browser) disarms, so a later connect elsewhere never opens it unasked.
  const [reopenGitHub, setReopenGitHub] = useState<{ from: GitHubStatus | undefined }>();
  const githubState = sources?.github?.state;
  const githubConnectOut = githubState !== undefined && (githubState.waiting || githubState.connecting === true);
  const reopen = reopenGitHub && githubState ? reopenAfterConnect(reopenGitHub.from, githubState) : "wait";
  if (reopenGitHub && reopen !== "wait") {
    setReopenGitHub(undefined);
    if (reopen === "reopen") {
      setSourcesPage("github");
      setSourcesOpen(true);
    }
  }
  const [cloning, setCloning] = useState<string>();
  const cloningName = cloning ?? cloningRepository;
  const cloudFolders = sources?.cloudFolders;
  const cloud = cloudFolders !== undefined;
  const github = sources?.github;
  // The repo wanted when Connect or Choose more repositories… started came back listed: it becomes the chat's
  // folder with no second click (Leo 2026-11-25).
  const returned = github?.state.returned;
  const takeReturned = github?.onTakeReturned;
  const returnedPrivate = github?.state.repos?.find((item) => item.fullName === returned)?.private ?? false;
  useEffect(() => {
    if (!returned) return;
    // Taken first: the store forgets it, so this runs once per return.
    takeReturned?.();
    rememberAddedRepo({ fullName: returned, private: returnedPrivate });
    if (githubFolder(returned) !== current) onPick(githubFolder(returned));
  }, [returned, takeReturned, returnedPrivate, current, onPick]);
  // Repos whose worktrees are open, by folder: a repo whose details arrive while open (new group key from its GitHub origin) stays open (`openKeys`).
  const [expanded, setExpanded] = useState<ReadonlySet<string>>(() => new Set());
  const [searchCollapsed, setSearchCollapsed] = useState<ReadonlySet<string>>(() => new Set());
  // A click on a worktree count holds the menu's height while the pointer stays in it. The menu fits its rows and is pinned at the chip, so opening or closing worktrees would move every row. Leaving or closing refits.
  const [heldHeight, setHeldHeight] = useState<number>();
  const heldMenuBox = useRef<HTMLElement | null>(null);
  const stopHoldLeave = useRef<(() => void) | undefined>(undefined);
  const hasHeldHeight = heldHeight !== undefined;
  useEffect(() => () => stopHoldLeave.current?.(), []);
  useEffect(() => {
    if (!hasHeldHeight) return;
    const clearHeld = () => {
      stopHoldLeave.current?.();
      stopHoldLeave.current = undefined;
      if (heldMenuBox.current) {
        delete heldMenuBox.current.dataset.holdBound;
        heldMenuBox.current = null;
      }
      setHeldHeight(undefined);
    };
    const doc = heldMenuBox.current?.ownerDocument ?? document;
    const stop = onPageVisibilityChange((hidden) => {
      if (hidden) clearHeld();
    }, doc);
    if (isPageHidden(doc)) clearHeld();
    return stop;
  }, [hasHeldHeight]);
  const highlighted = useRef<string | undefined>(undefined);
  const [highlightBy, setHighlightBy] = useState<"keyboard" | "pointer" | "none">("none");
  const trigger = useRef<HTMLButtonElement>(null);
  // Escape (not a blur) closes back to the strip's control.
  const escaped = useRef(false);
  // Its side is chosen for its own taller list and actions, not the shared location list's.
  const {
    control,
    anchor,
    open,
    setOpen: setPopoverOpen,
    side,
    flip,
  } = useLocationPopover({ listCap: FOLDER_MENU_LIST_CAP });
  // The filesystem root is no project; typing / still offers it as a path. A closed menu offers none: grouping thousands of folders by repo on every change cost about 7 ms a second per page at 10K chats (bench/session-scale-typing.bench.ts).
  // Cached per `folders` array identity so opening does not group twice and reopening stays O(1).
  const prepared = useMemo(
    () => (open ? prepareFolderGroups(folders, current) : EMPTY_PREPARED),
    [open, folders, current],
  );
  const { groups, suffixes, cloned, groupByMember } = prepared;
  const currentGroup = current !== undefined ? groupByMember.get(current) : undefined;
  const worktreeActionGroup = !cloud && onNewWorktree ? currentGroup?.key : undefined;
  const openKeys = useMemo(() => {
    if (expanded.size === 0) return EMPTY_STRINGS;
    const keys = new Set<string>();
    expanded.forEach((id) => {
      const group = groupByMember.get(id);
      if (group) keys.add(group.key);
    });
    return keys;
  }, [groupByMember, expanded]);
  const rows = useMemo(() => shownRepoRows(groups, query, openKeys), [groups, query, openKeys]);
  // Each shown folder's row: a repo's (`group` only) or a worktree's under it.
  const shown = useMemo(() => {
    const byValue = new Map<
      string,
      { group: (typeof groups)[number]; worktree?: FolderChoice; disclosure?: { count: number; open: boolean } }
    >();
    const hasSearchCollapsed = searchCollapsed.size > 0;
    const hasOpenKeys = openKeys.size > 0;
    for (let i = 0; i < rows.length; i += 1) {
      const { group, worktrees } = rows[i]!;
      const count = typed ? worktrees.length : group.members.length - 1;
      const isOpen = typed
        ? count > 0 && (!hasSearchCollapsed || !searchCollapsed.has(group.key))
        : hasOpenKeys && openKeys.has(group.key);
      const hasAction = !typed && group.key === worktreeActionGroup;
      byValue.set(group.lead.id, { group, disclosure: count > 0 || hasAction ? { count, open: isOpen } : undefined });
      if (hasAction && isOpen) {
        byValue.set(ACTION_WORKTREE, { group });
      }
      if (isOpen) {
        for (let w = 0; w < worktrees.length; w += 1) {
          const worktree = worktrees[w]!;
          byValue.set(worktree.id, { group, worktree });
        }
      }
    }
    return byValue;
  }, [openKeys, rows, searchCollapsed, typed, worktreeActionGroup]);
  const disclosureLabel = useCallback(
    ({ count, open: isOpen }: { count: number; open: boolean }) =>
      isOpen ? t("project.hideWorktrees") : count ? t("project.showWorktrees", { n: count }) : t("project.newWorktree"),
    [t],
  );
  const toggle = useCallback(
    (group: RepoGroup<FolderChoice>, nextOpen: boolean) => {
      if (typed) {
        setSearchCollapsed((before) => {
          if (before.has(group.key) === !nextOpen) return before;
          const next = new Set(before);
          if (nextOpen) next.delete(group.key);
          else next.add(group.key);
          return next;
        });
        return;
      }
      setExpanded((before) => {
        const ids = group.members.map((member) => member.id);
        if (ids.some((id) => before.has(id)) === nextOpen) return before;
        const next = new Set(before);
        for (const id of ids) {
          if (nextOpen) next.add(id);
          else next.delete(id);
        }
        return next;
      });
    },
    [typed],
  );
  const typedPath = (!cloud || macPaths) && PATH_PREFIX.test(typed) && !shown.has(typed) ? typed : undefined;
  // GitHub repos added as projects, read as the menu opens.
  const [added, setAdded] = useState<readonly AddedRepo[]>(NO_REPOS);
  const githubRows = useMemo(
    () =>
      new Map(
        added
          .filter((repo) => !cloned.has(repo.fullName.toLowerCase()) && matchesSourceQuery(repo.fullName, typed))
          .map((repo) => [GITHUB_REPO + repo.fullName, repo]),
      ),
    [added, cloned, typed],
  );
  const cloudRows = useMemo(
    () =>
      new Map(
        menuCloudFolders(cloudFolders ?? [])
          .filter((folder) => matchesSourceQuery(`${folder.label} ${folder.id} ${folder.machine}`, typed))
          .map((folder) => [`\u0000cloud:${folder.peer.length}:${folder.peer}:${folder.id}`, folder]),
      ),
    [cloudFolders, typed],
  );
  // Actions stay under the folders; arrows reach them after the last folder.
  // Add project… and No folder (always there; checked while nothing is picked and no new project is chosen).
  const hasSources = Boolean(sources);
  const hasNoProject = Boolean(onNoProject);
  const hasBrowse = Boolean(onBrowse);
  const pinned = useMemo(
    () => (hasSources ? [ACTION_ADD, ...(hasNoProject ? [ACTION_NONE] : [])] : hasBrowse ? [ACTION_BROWSE] : []),
    [hasSources, hasNoProject, hasBrowse],
  );
  const rowBlocks = useMemo(
    () => (typed ? EMPTY_ROW_BLOCKS : orderedRows({ cloud, cloudRows, githubRows, shown, typed, typedPath })),
    [cloud, cloudRows, githubRows, shown, typed, typedPath],
  );
  // The rows first shown, kept while the menu stays open with nothing typed (keptRows). Typing, or opening/closing a repo's worktrees, deliberately restarts from the current list.
  const folds = typed ? undefined : expanded;
  const [kept, setKept] = useState<ShownRows>();
  const keeping = open && !typed && rowBlocks.some((block) => block.rows.length > 0);
  let keptNow = keeping ? kept : undefined;
  if (keeping && (!keptNow || keptNow.folds !== folds)) keptNow = shownRows(rowBlocks, folds);
  if (keptNow !== kept) setKept(keptNow);
  const listValues = useMemo(() => {
    if (typed) {
      const values: string[] = [];
      shown.forEach((_place, value) => values.push(value));
      if (typedPath) values.push(typedPath);
      githubRows.forEach((_repo, value) => values.push(value));
      if (cloud) cloudRows.forEach((_folder, value) => values.push(value));
      return values;
    }
    if (keptNow) return keptRows(keptNow, rowBlocks, current);
    const out: string[] = [];
    for (let b = 0; b < rowBlocks.length; b += 1) {
      const blockRows = rowBlocks[b]!.rows;
      for (let i = 0; i < blockRows.length; i += 1) out.push(blockRows[i]!);
    }
    return out;
  }, [typed, shown, typedPath, githubRows, cloud, cloudRows, keptNow, rowBlocks, current]);
  // Each machine's heading sits on its first folder as shown: the kept order, not the live one, so a folder arriving first for its machine while open never takes the heading off shown rows.
  const recentCloud = useMemo(
    () => (typed || cloudRows.size === 0 ? NO_VALUES : recentCloudRows(cloudRows)),
    [cloudRows, typed],
  );
  const sections = useMemo(() => {
    if (cloudRows.size === 0) return EMPTY_SECTIONS;
    const headings = new Map<string, string>();
    let previousPeer: string | undefined;
    for (let i = 0; i < listValues.length; i += 1) {
      const value = listValues[i]!;
      const folder = cloudRows.get(value);
      // A recent Cloud folder sits among the recents, named with its machine on its own line: no heading.
      if (!folder || recentCloud.has(value)) continue;
      if (folder.peer !== previousPeer) headings.set(value, folder.machine);
      previousPeer = folder.peer;
    }
    return headings;
  }, [cloudRows, listValues, recentCloud]);
  const firstListValue = listValues[0];
  const suggestions = useMemo(
    () => (pinned.length > 0 ? [...pinned, ...listValues] : listValues),
    [pinned, listValues],
  );
  const actionCount = pinned.length + (!cloud ? (extra?.folders.length ?? 0) : 0);
  // A worktree or subfolder leading its row is named by branch or path; the main checkout needs none.
  const leadSuffix = useCallback(
    (folder: FolderChoice) =>
      folderRepo(folder) && !isMainCheckout(folder) ? worktreeName(folder) : suffixes.get(folder.id),
    [suffixes],
  );
  // The menu is as wide as its fullest row needs (composerLocation.css `.acpmux-folder-fit`).
  // The list mounts only visible rows, so they give the popup no width: the longest rows' words are listed again, unseen, and measured.
  // Only while open. Every worktree a repo can open counts, open or not, in one order expanding never changes: the widest lines are picked by estimate, so a different order measured a different line and moved the width a few px.
  const allRowsListed = Boolean(typed) || keptNow?.source === rowBlocks;
  const fit = useMemo(() => {
    if (!open) return EMPTY_FIT;
    const widest: FitLine[] = [];
    for (let i = 0; i < listValues.length; i += 1) {
      const value = listValues[i]!;
      if (value === ACTION_WORKTREE) continue;
      const place = shown.get(value);
      if (place?.worktree) continue;
      if (value === ACTION_NONE) {
        pushWidestLine(widest, t("project.noFolder"), "row");
        continue;
      }
      const repo = githubRows.get(value);
      if (repo) {
        pushWidestLine(widest, repo.fullName, repo.private ? "lock" : "row");
        continue;
      }
      const folder = cloudRows.get(value);
      if (folder) {
        pushWidestLine(widest, folder.label, "row");
        continue;
      }
      if (!place) {
        pushWidestLine(widest, t("project.usePath", { path: value }), "row");
        continue;
      }
      const suffix = leadSuffix(place.group.lead);
      const name = suffix ? `${place.group.name} · ${suffix}` : place.group.name;
      if (place.disclosure) {
        pushWidestLine(widest, place.disclosure.count ? `${name} ${place.disclosure.count}` : name, "count");
      } else {
        pushWidestLine(widest, name, "row");
      }
    }
    const listed = allRowsListed ? null : new Set(listValues);
    for (let i = 0; i < rows.length; i += 1) {
      const { group, worktrees } = rows[i]!;
      if (listed && !listed.has(group.lead.id)) continue;
      const members = typed ? worktrees : group.members;
      for (let m = 0; m < members.length; m += 1) {
        const member = members[m]!;
        if (!typed && member === group.lead) continue;
        pushWidestLine(widest, worktreeLabel(member), "worktree");
      }
    }
    if (!typed && worktreeActionGroup !== undefined) pushWidestLine(widest, t("project.newWorktree"), "worktree");
    return widest;
  }, [open, listValues, shown, githubRows, cloudRows, leadSuffix, allRowsListed, rows, typed, worktreeActionGroup, t]);
  const setOpen = (next: boolean) => {
    if (next && sourcesOpen) return;
    if (next) {
      setHighlightBy("none");
      if (!open) {
        // Repos added as projects, as now: one added since the last open is listed.
        // Only where a repo can be picked: none in a Sandboxed chat (no GitHub source) or a menu with no sources.
        // The chip's own repo, picked before this store kept them (or from another surface), is listed too, never an empty menu under a repo chip.
        const currentRepo = github && current ? githubFolderRepo(current) : undefined;
        const known = github ? readAddedRepos() : NO_REPOS;
        if (currentRepo && !known.some((repo) => repo.fullName.toLowerCase() === currentRepo.toLowerCase())) {
          rememberAddedRepo({
            fullName: currentRepo,
            private:
              github?.state.repos?.find((repo) => repo.fullName.toLowerCase() === currentRepo.toLowerCase())?.private ??
              false,
          });
          setAdded(readAddedRepos());
        } else setAdded(known);
        // Prime the cached grouping once at open so the opening render reuses it in O(1).
        const opening =
          current !== undefined ? prepareFolderGroups(folders, current).groupByMember.get(current) : undefined;
        if (opening && opening.lead.id !== current) {
          const ids = new Set<string>();
          for (let i = 0; i < opening.members.length; i += 1) ids.add(opening.members[i]!.id);
          setExpanded(ids);
        }
      }
    }
    if (!next) {
      setQuery("");
      setKept(undefined);
      setExpanded(new Set());
      setSearchCollapsed(new Set());
      setHeldHeight(undefined);
    }
    setPopoverOpen(next, folderMenuShortest(listValues.length, actionCount));
  };
  const press = usePopoverTrigger(open, setOpen);
  useLocationOpener(menu, () => setOpen(true));
  const didInitialOpen = useRef(false);
  const openNowRef = useRef(() => setOpen(true));
  useLayoutEffect(() => {
    openNowRef.current = () => setOpen(true);
  });
  useLayoutEffect(() => {
    if (!initialOpen || didInitialOpen.current) return;
    didInitialOpen.current = true;
    openNowRef.current();
  }, [initialOpen]);
  const shortcut = useLocationShortcut(menu);
  const close = () => {
    setOpen(false);
    if (escaped.current) focusRoute(trigger.current, "person", "the person pressed Escape to close the folder picker");
    escaped.current = false;
  };
  const browse = () => {
    close();
    void Promise.resolve()
      .then(() => onBrowse?.())
      .catch(() => undefined);
  };
  const submit = (value: string) => {
    if (value === ACTION_ADD) {
      // GitHub is read here as its repos are offered, never before (cmux#53226).
      github?.onOpen();
      if (github?.state.query) github.onSearch(null);
      close();
      setSourcesOpen(true);
      return;
    }
    if (value === ACTION_BROWSE) {
      browse();
      return;
    }
    const cloudFolder = cloudRows.get(value);
    const repo = githubRows.get(value);
    close();
    if (value === ACTION_NONE) onNoProject?.();
    else if (value === ACTION_WORKTREE) onNewWorktree?.();
    else if (cloudFolder) sources?.onCloudFolder?.(cloudFolder);
    else if (repo) {
      rememberAddedRepo(repo);
      const folder = githubFolder(repo.fullName);
      if (folder !== current) onPick(folder);
    } else if (value && value !== current && (shown.has(value) || value === typedPath)) onPick(value);
  };
  const row = useCallback(
    (value: string) => {
      if (value === ACTION_ADD || value === ACTION_BROWSE)
        return (
          <span className="acpmux-location-action" data-choose={value === ACTION_BROWSE ? "" : undefined}>
            <span className="acpmux-location-action-icon" aria-hidden="true">
              <PlusIcon />
            </span>
            <span className="acpmux-menu-label">{t(value === ACTION_ADD ? "project.add" : "composer.addFolder")}</span>
          </span>
        );
      if (value === ACTION_NONE)
        return (
          <span className="acpmux-location-row" data-no-folder="">
            <span className="acpmux-location-action-icon" aria-hidden="true">
              <MenuFolderIcon />
            </span>
            <span className="acpmux-menu-label">{t("project.noFolder")}</span>
            {!current && !newProject && <CheckIcon />}
          </span>
        );
      if (value === ACTION_WORKTREE)
        return (
          <span className="acpmux-location-row" data-worktree="">
            <span className="acpmux-location-branch-icon" aria-hidden="true">
              <BranchIcon />
            </span>
            <span className="acpmux-menu-label">{t("project.newWorktree")}</span>
          </span>
        );
      const githubRepo = githubRows.get(value);
      const cloudFolder = cloudRows.get(value);
      if (githubRepo || cloudFolder) {
        const checked = githubRepo
          ? githubFolder(githubRepo.fullName) === current
          : cloudFolder?.id === current && cloudFolder?.peer === currentPeer;
        return (
          <Tooltip label={cloudFolder?.id ?? ""} disabled={!cloudFolder?.id}>
            <span
              className="acpmux-location-row"
              data-path={cloudFolder?.id}
              data-section={sections.get(value)}
              data-divider={sections.has(value) && value !== firstListValue ? "" : undefined}
              data-github={githubRepo ? "" : undefined}
              data-current={checked ? "" : undefined}
            >
              <LocationIcon location={githubRepo ? githubFolder(githubRepo.fullName) : cloudFolder?.id} />
              <span className="acpmux-menu-text acpmux-location-name">
                <span className="acpmux-menu-label">{githubRepo?.fullName ?? cloudFolder?.label}</span>
                {cloudFolder && (
                  <span className="acpmux-menu-description">
                    {recentCloud.has(value) ? cloudFolder.machine : cloudFolder.id}
                  </span>
                )}
              </span>
              {githubRepo?.private && (
                <span className="acpmux-location-lock">
                  <LockIcon />
                  <span className="acpmux-env-status-text">{t("composer.githubPrivate")}</span>
                </span>
              )}
              {cloudFolder?.stage && <span className="acpmux-source-status">{cloudFolder.stage}</span>}
              <span className="acpmux-location-check" aria-hidden="true">
                {checked && <CheckIcon />}
              </span>
            </span>
          </Tooltip>
        );
      }
      const place = shown.get(value);
      if (!place)
        return (
          <span className="acpmux-location-row" data-use-path="">
            <span className="acpmux-location-action-icon" aria-hidden="true">
              <MenuFolderIcon />
            </span>
            <span className="acpmux-menu-label">{t("project.usePath", { path: value })}</span>
          </span>
        );
      const { group, worktree } = place;
      if (worktree)
        return (
          <Tooltip label={worktree.id}>
            <span
              className="acpmux-location-row"
              data-path={worktree.id}
              data-worktree=""
              data-current={worktree.id === current ? "" : undefined}
            >
              <span className="acpmux-location-branch-icon" aria-hidden="true">
                <BranchIcon />
              </span>
              <span className="acpmux-menu-text acpmux-location-name">
                <span className="acpmux-menu-label">{worktreeLabel(worktree)}</span>
              </span>
              <span className="acpmux-location-check" aria-hidden="true">
                {worktree.id === current && <CheckIcon />}
              </span>
            </span>
          </Tooltip>
        );
      const folder = group.lead;
      const suffix = leadSuffix(folder);
      const { disclosure } = place;
      const repo = folderRepo(folder);
      // With Cloud picked the chip names a clone of a GitHub repo by that repo.
      const leadCurrent =
        folder.id === current ||
        (repo?.github !== undefined && githubFolderRepo(current)?.toLowerCase() === repo.github.toLowerCase());
      return (
        <Tooltip label={folder.id}>
          <span
            className="acpmux-location-row"
            data-path={folder.id}
            data-current={leadCurrent ? "" : undefined}
            data-expanded={disclosure ? String(disclosure.open) : undefined}
          >
            {/* The project's own icon, as the chip draws it (ProjectBadge): a GitHub mark only for a repository
            from the GitHub connection, which is no folder here, and a plain folder for another machine's. */}
            {remote || isGitHubLocation(folder.id) ? (
              <LocationIcon location={folder.id} />
            ) : (
              <ProjectBadge project={{ cwd: folder.id, label: folder.label, ...(repo ? { repo } : {}) }} />
            )}
            <span className="acpmux-menu-text acpmux-location-name">
              <span className="acpmux-menu-label">{group.name}</span>
              {suffix && (
                <>
                  {" "}
                  <span className="acpmux-location-suffix-dot" aria-hidden="true">
                    ·
                  </span>{" "}
                  <span className="acpmux-location-suffix">{suffix}</span>
                </>
              )}
            </span>
            {disclosure && (
              // The count opens or closes the repo's other worktrees; pressing it never picks the row (arrows do the same from the field).
              <Button
                bare
                className="acpmux-location-worktrees"
                type="button"
                tabIndex={-1}
                aria-label={disclosureLabel(disclosure)}
                aria-expanded={disclosure.open}
                onPointerDown={(event) => {
                  event.preventDefault();
                  event.stopPropagation();
                }}
                onPointerUp={(event) => event.stopPropagation()}
                onMouseDown={(event) => event.stopPropagation()}
                onMouseUp={(event) => event.stopPropagation()}
                onClick={(event) => {
                  event.preventDefault();
                  event.stopPropagation();
                  const menuBox = event.currentTarget.closest<HTMLElement>(".acpmux-folder-popover");
                  if (menuBox && !isPageHidden(menuBox.ownerDocument)) {
                    const nextHeight = Math.round(menuBox.getBoundingClientRect().height);
                    heldMenuBox.current = menuBox;
                    setHeldHeight((prev) => (prev === undefined ? nextHeight : prev));
                    if (!menuBox.dataset.holdBound) {
                      menuBox.dataset.holdBound = "1";
                      const onLeave = () => {
                        stopHoldLeave.current = undefined;
                        delete menuBox.dataset.holdBound;
                        if (heldMenuBox.current === menuBox) heldMenuBox.current = null;
                        setHeldHeight(undefined);
                      };
                      menuBox.addEventListener("pointerleave", onLeave, { once: true });
                      stopHoldLeave.current = () => {
                        menuBox.removeEventListener("pointerleave", onLeave);
                      };
                    }
                  }
                  toggle(group, !disclosure.open);
                }}
              >
                <BranchIcon />
                {disclosure.count || undefined}
                <ChevronRightIcon />
              </Button>
            )}
            <span className="acpmux-location-check" aria-hidden="true">
              {leadCurrent && <CheckIcon />}
            </span>
          </span>
        </Tooltip>
      );
    },
    [
      t,
      current,
      newProject,
      githubRows,
      cloudRows,
      currentPeer,
      sections,
      firstListValue,
      recentCloud,
      shown,
      leadSuffix,
      remote,
      disclosureLabel,
      toggle,
    ],
  );
  const isItemCurrent = useCallback((value: string) => shown.has(value) && value === current, [shown, current]);
  const itemLabel = useCallback(
    (value: string) => {
      const place = shown.get(value);
      if (!place?.disclosure) return undefined;
      return [place.group.name, leadSuffix(place.group.lead), disclosureLabel(place.disclosure)]
        .filter(Boolean)
        .join(" · ");
    },
    [shown, leadSuffix, disclosureLabel],
  );
  const virtualRows = useMemo(() => {
    if (sections.size === 0) return STATIC_VIRTUAL_ROWS;
    return {
      estimate: 28,
      sizeKey: (value: string) =>
        (sections.get(value) ?? "") + (sections.has(value) && value !== firstListValue ? "" : "\u0000"),
    };
  }, [sections, firstListValue]);
  // While searching, horizontal arrows edit text until the person navigates to a row.
  const arrow = (key: string) => {
    if ((typed && highlightBy !== "keyboard") || (key !== "ArrowRight" && key !== "ArrowLeft")) return false;
    const place = highlighted.current ? shown.get(highlighted.current) : undefined;
    if (!place?.disclosure) return false;
    const open = key === "ArrowRight";
    if (place.disclosure.open === open) return false;
    toggle(place.group, open);
    return true;
  };

  return (
    <span ref={control} className="acpmux-location-picker">
      <Tooltip label={pendingRepository || current || label} shortcut={shortcut}>
        <Button
          bare
          ref={trigger}
          type="button"
          className="acpmux-location-button ui-ghost ui-ghost-sm"
          aria-label={label}
          data-tooltip-label={pendingRepository || current || label}
          data-tooltip-shortcut={shortcut}
          {...press}
        >
          {cloningName ? (
            <span className="acpmux-source-cloning">
              <GitHubGlyph /> {cloningName} · {t("source.url.cloning")}
            </span>
          ) : pendingRepository ? (
            <span className="acpmux-source-cloning" data-pending-repository="">
              <GitHubGlyph /> {pendingRepository}
            </span>
          ) : (
            face
          )}
        </Button>
      </Tooltip>
      <Popover
        id={press["aria-controls"]}
        open={open}
        onOpenChange={(next, details) => {
          if (!next && details?.escape) {
            escaped.current = true;
            close();
          } else setOpen(next);
        }}
        anchor={open ? anchor : null}
        label={label}
        className={
          "acpmux-menu acpmux-location-menu acpmux-folder-popover" +
          // Short of room the list keeps up to three rows over the actions (composerLocation.css).
          ` acpmux-folder-rows-${Math.min(3, listValues.length)}` +
          (sources ? " acpmux-folder-choices" : "") +
          (highlightBy === "none" && !typed ? " acpmux-folder-highlight-auto" : "") +
          (highlightBy === "keyboard" ? " acpmux-folder-highlight-keyboard" : "")
        }
        style={
          {
            "--acpmux-folder-held-height": heldHeight === undefined ? undefined : `${heldHeight}px`,
          } as React.CSSProperties
        }
        side={side}
        flip={flip}
        finalFocus={false}
        resize={{ id: "composer.folder", minHeight: 250, fitHeight: true }}
      >
        <div className="acpmux-folder-fit-clip">
          <div className="acpmux-folder-fit" aria-hidden="true">
            {fit.map((line) => (
              <span key={line.kind + line.text} data-text={line.text} data-kind={line.kind} />
            ))}
          </div>
        </div>
        <Combobox
          rootClassName="acpmux-folder-body"
          suggestions={suggestions}
          pinnedSuggestions={pinned}
          pinnedPlacement="bottom"
          cancelOnBlur={false}
          inputRef={focusFolderField}
          onQuery={(next) => {
            const nextTyped = next.trim();
            setQuery(next);
            if (nextTyped !== "") setKept(undefined);
            if (nextTyped !== typed && searchCollapsed.size) setSearchCollapsed(new Set());
          }}
          onSubmit={submit}
          onCancel={close}
          onHighlight={(value, by) => {
            highlighted.current = value;
            setHighlightBy(by);
          }}
          // Tab completes a folder's path into the field, never an action's or GitHub row's.
          onCommand={(event) => {
            if (event.nativeEvent.isComposing) return;
            const worktreeArrow =
              !event.altKey && !event.metaKey && !event.ctrlKey && !event.shiftKey && arrow(event.key);
            if (event.key === "Escape") escaped.current = true;
            if (worktreeArrow) event.preventDefault();
            if (
              event.key === "Tab" &&
              !event.shiftKey &&
              (highlighted.current ?? listValues[0] ?? pinned[0])?.startsWith("\u0000")
            ) {
              event.preventDefault();
              event.preventBaseUIHandler?.();
            }
          }}
          label={t("composer.folderSearch")}
          placeholder={t("composer.folderSearch")}
          inputClassName="acpmux-location-search"
          listClassName="acpmux-location-folders"
          itemClassName="acpmux-menu-item"
          isItemCurrent={isItemCurrent}
          itemLabel={itemLabel}
          renderItem={row}
          autoHighlight
          inline
          // Thousands of projects (Leo 2026-11-04): only visible rows mount.
          // A heading changes a row's margin, not its box, and a hairline makes it taller: either change remeasures.
          virtualRows={virtualRows}
          // The empty line sits in the list's place, over the actions.
          listEnd={
            listValues.length === 0 ? (
              <div className="acpmux-location-empty">{t(typed ? "composer.folderNone" : "composer.folderNoneYet")}</div>
            ) : undefined
          }
        />
        {extra && !cloud && <ExtraFolderList folders={extra.folders} onRemove={extra.onRemove} />}
      </Popover>
      {sources && sourcesOpen && (
        <SourcePicker
          open
          options={sources}
          current={current}
          currentPeer={currentPeer}
          {...(sourcesPage ? { startPage: sourcesPage } : {})}
          onClose={() => {
            setSourcesOpen(false);
            setSourcesPage(undefined);
            if (githubConnectOut) setReopenGitHub({ from: githubState?.status });
          }}
          onBrowse={onBrowse && browse}
          onPick={(value) => {
            // A GitHub repo added as a project is listed in this menu from now on (cmux#53226).
            const name = githubFolderRepo(value);
            if (name)
              rememberAddedRepo({
                fullName: name,
                private: github?.state.repos?.find((repo) => repo.fullName === name)?.private ?? false,
              });
            if (value !== current) onPick(value);
          }}
          onCloning={setCloning}
          returnFocus={trigger}
        />
      )}
    </span>
  );
}

/// The list's values in order: each repo's rows (lead, New Worktree, open worktrees) stay together, placed by its newest folder's use, with added repos among them by theirs. With words typed: folders in search order, the typed path, then matching repos. Cloud appends each machine's folders.
function orderedRows({
  cloud,
  cloudRows,
  githubRows,
  shown,
  typed,
  typedPath,
}: {
  cloud: boolean;
  cloudRows: ReadonlyMap<string, { at?: number | undefined }>;
  githubRows: ReadonlyMap<string, AddedRepo>;
  shown: ReadonlyMap<string, { group: { key: string; members: readonly FolderChoice[] } }>;
  typed: string;
  typedPath: string | undefined;
}): RowBlock[] {
  const repos: { repo: { at: number }; block: RowBlock }[] = [];
  githubRows.forEach((repo, value) => repos.push({ repo, block: { key: value, rows: [value], ids: [value] } }));
  // With nothing typed, the Cloud folders chats worked in last join the recents by when (recentCloudRows); the rest
  // stay under their machines after the one list.
  const recentCloud = typed ? NO_VALUES : recentCloudRows(cloudRows);
  if (!typed) {
    recentCloud.forEach((value) => {
      const at = cloudRows.get(value)?.at;
      if (at !== undefined) repos.push({ repo: { at }, block: { key: value, rows: [value], ids: [value] } });
    });
    repos.sort((a, b) => b.repo.at - a.repo.at);
  }
  const needUseTime = !typed && repos.length > 0;
  const blocks: { block: RowBlock; at: number | undefined }[] = [];
  let previous: string | undefined;
  shown.forEach((place, value) => {
    const group = place.group;
    if (group.key !== previous) {
      const members = group.members;
      const ids: string[] = [];
      for (let i = 0; i < members.length; i += 1) ids.push(members[i]!.id);
      blocks.push({
        block: { key: "\u0000repo:" + group.key, rows: [], ids },
        at: needUseTime ? newestUse(members) : undefined,
      });
      previous = group.key;
    }
    blocks[blocks.length - 1]!.block.rows.push(value);
  });
  const path = typedPath ? [{ key: typedPath, rows: [typedPath], ids: [typedPath] }] : [];
  // Cloud: the machines' own folders under their headings, after the one list.
  const machines = cloud
    ? [...cloudRows.keys()]
        .filter((value) => !recentCloud.has(value))
        .map((value) => ({ key: value, rows: [value], ids: [value] }))
    : [];
  if (typed) return [...blocks.map(({ block }) => block), ...path, ...repos.map(({ block }) => block), ...machines];
  if (repos.length === 0 && path.length === 0 && machines.length === 0) return blocks.map(({ block }) => block);
  return [...mergeByRecentUse(blocks, repos), ...path, ...machines];
}

/// How many Cloud folders join the recent list: the ones chats worked in last. With many Cloud chats the rest stay
/// under their machines, so This Mac's projects are never pushed out of view.
const RECENT_CLOUD_FOLDERS = 5;
const NO_VALUES: ReadonlySet<string> = new Set();

/// The Cloud folder rows that list among the recents (newest `RECENT_CLOUD_FOLDERS` with a known time).
function recentCloudRows(cloudRows: ReadonlyMap<string, { at?: number | undefined }>): ReadonlySet<string> {
  const timed: { value: string; at: number }[] = [];
  cloudRows.forEach((folder, value) => {
    if (folder.at !== undefined) timed.push({ value, at: folder.at });
  });
  timed.sort((a, b) => b.at - a.at);
  const out = new Set<string>();
  const limit = timed.length < RECENT_CLOUD_FOLDERS ? timed.length : RECENT_CLOUD_FOLDERS;
  for (let i = 0; i < limit; i += 1) out.add(timed[i]!.value);
  return out;
}

/// A row's icon for `location` (isGitHubLocation), marked with the one drawn (`data-icon`).
export function LocationIcon({ location }: { location: string | undefined }) {
  const github = isGitHubLocation(location);
  return (
    <span className="acpmux-location-action-icon" aria-hidden="true" data-icon={github ? "github" : "folder"}>
      {github ? <GitHubGlyph /> : <MenuFolderIcon />}
    </span>
  );
}

/// When a chat here last worked in any of `members`, if ever.
function newestUse(members: readonly FolderChoice[]): number | undefined {
  let at: number | undefined;
  members.forEach((member) => {
    const used = folderUsedAt(member.id);
    if (used !== undefined && (at === undefined || used > at)) at = used;
  });
  return at;
}

function focusFolderField(input: HTMLInputElement | null): void {
  focusRoute(input, "person", "the person opened the folder picker to type a filter");
}

function worktreeLabel(folder: FolderChoice): string {
  const name = worktreeName(folder);
  const prefix = "worktrees/";
  return name.startsWith(prefix) && name === belowCheckout(folder) ? name.slice(prefix.length) : name;
}

/// An action row's value: never a path.
const ACTION = "\u0000action:";
const ACTION_ADD = ACTION + "add";
const ACTION_BROWSE = ACTION + "browse";
const ACTION_NONE = ACTION + "none";
const ACTION_WORKTREE = ACTION + "worktree";
const GITHUB_REPO = "\u0000github:repo:";

function CheckIcon() {
  return (
    <svg
      className="acpmux-icon"
      width={12}
      height={12}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.75}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="m3.5 8.5 3 3 6-7" />
    </svg>
  );
}

/// The folder picker's branch glyph: the composer's ChatGPT/Claude one (BranchGlyph.tsx).
function BranchIcon() {
  return <BranchGlyph className="acpmux-icon" size={12} />;
}

function ChevronRightIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-worktrees-chevron"
      width={12}
      height={12}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.75}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="m6 3.5 4.5 4.5L6 12.5" />
    </svg>
  );
}
