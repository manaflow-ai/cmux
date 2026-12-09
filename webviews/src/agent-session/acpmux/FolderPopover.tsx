import React, { useEffect, useMemo, useRef, useState } from "react";
import { Combobox } from "../../ui/Combobox";
import { Popover } from "../../ui/Popover";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import { BranchGlyph } from "./BranchGlyph";
import type { BrowseRequest, BrowseResult } from "./browseProject";
import { useLocationShortcut } from "./composerControls";
import { MenuFolderIcon, PlusIcon } from "./ComposerPickers";
import { ExtraFolderList } from "./ExtraFolderList";
import type { ExtraFolderRows } from "./extraFolders";
import { widestLines, type FitLine } from "./folderFit";
import { LockIcon, GitHubGlyph } from "./GitHubIcons";
import { folderUsedAt, mergeByRecentUse, readAddedRepos, rememberAddedRepo, type AddedRepo } from "./addedRepos";
import { githubFolder, githubFolderRepo, type GitHubStatus, reopenAfterConnect } from "./githubRepos";
import { isGitHubLocation, keptRows, shownRows, type RowBlock, type ShownRows } from "./folderRows";
import {
  completeNativeFolder,
  folderPathCompletion,
  folderPathRows,
  folderPathTarget,
  inferLocalHome,
  type FolderPathRow,
} from "./folderPathSearch";
import { useFolderListing, type CompleteFolder } from "./newtab/omnibarReads";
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
  belowCheckout,
} from "./projectRepos";
import { SourcePicker, type SourcePickerOptions } from "./SourcePicker";
import { matchesSourceQuery, menuCloudFolders } from "./sourcePickerModel";

const NO_FOLDERS: FolderChoice[] = [];
const NO_REPOS: readonly AddedRepo[] = [];
/// A folder named by a bare UUID (a chat's or a workspace's private folder): never a project to pick (cmux#53226).
const UUID_FOLDER = /\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/*$/i;

export type FolderChoice = { id: string; label: string; repo?: ProjectRepo };

/// The composer folder chip. Projects scroll above the actions; Add project opens the source picker.
/// One list, most recently used first (cmux#53226): folders plus GitHub repos added as projects (addedRepos.ts),
/// never the whole account. A folder cloned from a repo (`origin`) is that repo's one row, with the GitHub glyph;
/// a repo is listed apart only while no folder is a clone of it. GitHub is read only when Add project opens.
/// A Cloud machine's folders keep their machine heading.
export function FolderPopover({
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
  home,
  completeFolder,
}: {
  label: string;
  /// The name automation opens it by (`openPicker`).
  menu: string;
  /// The strip control's face (icon, name, chevron).
  face: React.ReactNode;
  folders: FolderChoice[];
  /// The folders belong to another machine (SSH environment, remote chat), so rows never ask this Mac for a project icon (ProjectBadge reads this Mac's disk).
  remote?: boolean;
  /// This Mac's home directory, for `~` path expansion and completion; inferred from local folders when omitted.
  home?: string;
  /// Host `folder.complete` override for tests and gallery; defaults to the native bridge on this Mac.
  completeFolder?: CompleteFolder;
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
  const offered = useMemo(
    () => (open ? folders.filter((folder) => !/^\/+$/.test(folder.id) && !UUID_FOLDER.test(folder.id)) : NO_FOLDERS),
    [open, folders],
  );
  const groups = useMemo(() => groupByRepo(offered, current, "main"), [offered, current]);
  const currentGroup = useMemo(
    () => groups.find((group) => group.members.some((member) => member.id === current)),
    [groups, current],
  );
  const worktreeActionGroup = !cloud && onNewWorktree ? currentGroup?.key : undefined;
  // Repos sharing a name (two clones called "cmux") are told apart by path.
  const suffixes = useMemo(
    () => projectSuffixes(groups.map((group) => ({ cwd: group.lead.id, label: group.name }))),
    [groups],
  );
  const openKeys = useMemo(
    () => new Set(groups.filter((group) => group.members.some((member) => expanded.has(member.id))).map((g) => g.key)),
    [groups, expanded],
  );
  const rows = useMemo(() => shownRepoRows(groups, query, openKeys), [groups, query, openKeys]);
  // Each shown folder's row: a repo's (`group` only) or a worktree's under it.
  const shown = useMemo(() => {
    const byValue = new Map<
      string,
      { group: (typeof groups)[number]; worktree?: FolderChoice; disclosure?: { count: number; open: boolean } }
    >();
    for (const { group, worktrees } of rows) {
      const count = typed ? worktrees.length : group.members.length - 1;
      const open = typed ? count > 0 && !searchCollapsed.has(group.key) : openKeys.has(group.key);
      const hasAction = !typed && group.key === worktreeActionGroup;
      byValue.set(group.lead.id, { group, disclosure: count > 0 || hasAction ? { count, open } : undefined });
      if (hasAction && open) {
        byValue.set(ACTION_WORKTREE, { group });
      }
      if (open) for (const worktree of worktrees) byValue.set(worktree.id, { group, worktree });
    }
    return byValue;
  }, [openKeys, rows, searchCollapsed, typed, worktreeActionGroup]);
  const disclosureLabel = ({ count, open }: { count: number; open: boolean }) =>
    open ? t("project.hideWorktrees") : count ? t("project.showWorktrees", { n: count }) : t("project.newWorktree");
  const toggle = (group: (typeof groups)[number], open: boolean) => {
    if (typed) {
      setSearchCollapsed((before) => {
        if (before.has(group.key) === !open) return before;
        const next = new Set(before);
        if (open) next.delete(group.key);
        else next.add(group.key);
        return next;
      });
      return;
    }
    setExpanded((before) => {
      const ids = group.members.map((member) => member.id);
      if (ids.some((id) => before.has(id)) === open) return before;
      const next = new Set(before);
      for (const id of ids) {
        if (open) next.add(id);
        else next.delete(id);
      }
      return next;
    });
  };
  const allowTypedPath = !cloud || macPaths;
  const resolvedHome = useMemo(
    () => (remote ? undefined : inferLocalHome(home, currentPeer && currentPeer !== "local" ? undefined : current, folders)),
    [remote, home, current, currentPeer, folders],
  );
  const pathTarget = useMemo(
    () => (allowTypedPath ? folderPathTarget(typed, resolvedHome, remote) : undefined),
    [allowTypedPath, typed, resolvedHome, remote],
  );
  const pathListing = useFolderListing(
    open && !remote ? pathTarget?.parent : undefined,
    remote ? undefined : (completeFolder ?? completeNativeFolder),
  );
  const pathEntries = useMemo(
    () => (pathTarget ? folderPathRows(pathTarget, offered, pathListing) : NO_PATH_ROWS),
    [pathTarget, offered, pathListing],
  );
  const pathByValue = useMemo(() => new Map(pathEntries.map((entry) => [entry.value, entry])), [pathEntries]);
  // Tab's text for a row. `Use {path}` already in the field (`~/`, `/Users/me/`) completes into its
  // first child instead, so Tab after a slash keeps stepping down as a shell does.
  const completionFor = (value: string) => {
    const own = folderPathCompletion(value, pathTarget, resolvedHome);
    if (pathByValue.get(value)?.kind !== "use" || own !== query) return own;
    const child = pathEntries.find((entry) => entry.kind === "directory");
    return child ? folderPathCompletion(child.value, pathTarget, resolvedHome) : own;
  };
  // GitHub repos added as projects, read as the menu opens.
  const [added, setAdded] = useState<readonly AddedRepo[]>(NO_REPOS);
  // Repos a listed folder is a clone of: that folder is their row. Listing account repos beside folders drew a local clone twice.
  const cloned = useMemo(
    () => new Set(offered.flatMap((folder) => (folder.repo?.github ? [folder.repo.github.toLowerCase()] : []))),
    [offered],
  );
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
          .map((folder) => [`\u0000cloud:${JSON.stringify([folder.peer, folder.id])}`, folder]),
      ),
    [cloudFolders, typed],
  );
  // Actions stay under the folders; arrows reach them after the last folder.
  // Add project… and No folder (always there; checked while nothing is picked and no new project is chosen).
  const pinned = sources ? [ACTION_ADD, ...(onNoProject ? [ACTION_NONE] : [])] : onBrowse ? [ACTION_BROWSE] : [];
  const rowBlocks = useMemo(
    () => orderedRows({ cloud, cloudRows, githubRows, shown, typed, pathEntries, pathTarget }),
    [cloud, cloudRows, githubRows, shown, typed, pathEntries, pathTarget],
  );
  // The rows first shown, kept while the menu stays open with nothing typed (keptRows). Typing, or opening/closing a repo's worktrees, deliberately restarts from the current list.
  const folds = typed ? undefined : expanded;
  const [kept, setKept] = useState<ShownRows>();
  const keeping = open && !typed && rowBlocks.some((block) => block.rows.length > 0);
  let keptNow = keeping ? kept : undefined;
  if (keeping && (!keptNow || keptNow.folds !== folds)) keptNow = shownRows(rowBlocks, folds);
  if (keptNow !== kept) setKept(keptNow);
  const listValues = useMemo(
    () => (keptNow ? keptRows(keptNow, rowBlocks, current) : rowBlocks.flatMap((block) => block.rows)),
    [keptNow, rowBlocks, current],
  );
  // Each machine's heading sits on its first folder as shown: the kept order, not the live one, so a folder arriving first for its machine while open never takes the heading off shown rows.
  const recentCloud = useMemo(() => (typed ? NO_VALUES : recentCloudRows(cloudRows)), [cloudRows, typed]);
  const sections = useMemo(() => {
    const headings = new Map<string, string>();
    let previousPeer: string | undefined;
    for (const value of listValues) {
      const folder = cloudRows.get(value);
      // A recent Cloud folder sits among the recents, named with its machine on its own line: no heading.
      if (!folder || recentCloud.has(value)) continue;
      if (folder.peer !== previousPeer) headings.set(value, folder.machine);
      previousPeer = folder.peer;
    }
    return headings;
  }, [cloudRows, listValues, recentCloud]);
  // A heading under other rows opens with a hairline; the list's first row has the field's line over it.
  const dividerOf = (value: string) => (sections.has(value) && value !== listValues[0] ? "" : undefined);
  const suggestions = [...pinned, ...listValues];
  const actionCount = pinned.length + (!cloud ? (extra?.folders.length ?? 0) : 0);
  // A worktree or subfolder leading its row is named by branch or path; the main checkout needs none.
  const leadSuffix = (folder: FolderChoice) =>
    folderRepo(folder) && !isMainCheckout(folder) ? worktreeName(folder) : suffixes.get(folder.id);
  // The menu is as wide as its fullest row needs (composerLocation.css `.acpmux-folder-fit`).
  // The list mounts only visible rows, so they give the popup no width: the longest rows' words are listed again, unseen, and measured.
  // Only while open. Every worktree a repo can open counts, open or not, in one order expanding never changes: the widest lines are picked by estimate, so a different order measured a different line and moved the width a few px.
  const listed = new Set(listValues);
  const worktreeLines: FitLine[] =
    open && pathEntries.length === 0
      ? rows
          .filter(({ group }) => listed.has(group.lead.id))
          .flatMap(({ group, worktrees }) =>
            (typed ? worktrees : group.members.filter((member) => member !== group.lead)).map((member): FitLine => ({
              text: worktreeLabel(member),
              kind: "worktree",
            })),
          )
      : [];
  if (open && !typed && worktreeActionGroup !== undefined)
    worktreeLines.push({ text: t("project.newWorktree"), kind: "worktree" });
  const fit = widestLines([
    ...(open ? listValues : [])
      .filter((value) => value !== ACTION_WORKTREE && (pathEntries.length > 0 || !shown.get(value)?.worktree))
      .map((value): FitLine => {
        if (value === ACTION_NONE) return { text: t("project.noFolder"), kind: "row" };
        const pathEntry = pathByValue.get(value);
        if (pathEntry)
          return {
            text: pathEntry.kind === "use" ? t("project.usePath", { path: pathEntry.label }) : pathEntry.label,
            kind: "row",
          };
        const repo = githubRows.get(value);
        if (repo) return { text: repo.fullName, kind: repo.private ? "lock" : "row" };
        const folder = cloudRows.get(value);
        if (folder) return { text: folder.label, kind: "row" };
        const place = shown.get(value);
        if (!place) return { text: t("project.usePath", { path: value }), kind: "row" };
        const suffix = leadSuffix(place.group.lead);
        const name = suffix ? `${place.group.name} · ${suffix}` : place.group.name;
        return place.disclosure
          ? { text: place.disclosure.count ? `${name} ${place.disclosure.count}` : name, kind: "count" }
          : { text: name, kind: "row" };
      }),
    ...worktreeLines,
  ]);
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
        // The closed menu grouped nothing: find the current folder's repo once, at open.
        const opening = groupByRepo(
          folders.filter((folder) => !/^\/+$/.test(folder.id)),
          current,
          "main",
        ).find((group) => group.members.some((member) => member.id === current));
        if (opening && opening.lead.id !== current) setExpanded(new Set(opening.members.map((member) => member.id)));
      }
    }
    if (!next) {
      setQuery("");
      setExpanded(new Set());
      setSearchCollapsed(new Set());
      setHeldHeight(undefined);
    }
    setPopoverOpen(next, folderMenuShortest(listValues.length, actionCount));
  };
  const press = usePopoverTrigger(open, setOpen);
  useLocationOpener(menu, () => setOpen(true));
  const shortcut = useLocationShortcut(menu);
  const close = () => {
    setOpen(false);
    if (escaped.current) trigger.current?.focus();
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
    // Combobox steps into these (opensOnly); never pick one.
    if (pathByValue.get(value)?.opensOnly) return;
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
    } else if (value && value !== current && (shown.has(value) || pathByValue.has(value))) onPick(value);
  };
  const row = (value: string) => {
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
        <span
          className="acpmux-location-row"
          // tooltip-allow: machine folders can share a name and their path can exceed the menu width.
          title={cloudFolder?.id}
          data-section={sections.get(value)}
          data-divider={dividerOf(value)}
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
      );
    }
    const pathEntry = pathByValue.get(value);
    if (pathEntry) {
      if (pathEntry.kind === "use")
        return (
          <span className="acpmux-location-row" data-use-path="" data-current={value === current ? "" : undefined}>
            <span className="acpmux-location-action-icon" aria-hidden="true">
              <MenuFolderIcon />
            </span>
            <span className="acpmux-menu-text acpmux-location-name">
              <span className="acpmux-menu-label">{t("project.usePath", { path: pathEntry.label })}</span>
            </span>
            <span className="acpmux-location-check" aria-hidden="true">
              {value === current && <CheckIcon />}
            </span>
          </span>
        );
      const known = pathEntry.known;
      return (
        <span
          className="acpmux-location-row"
          data-directory=""
          data-path={pathEntry.value}
          data-current={pathEntry.value === current ? "" : undefined}
        >
          {!remote && known ? (
            <ProjectBadge project={{ cwd: known.id, label: known.label, ...(known.repo ? { repo: known.repo } : {}) }} />
          ) : (
            <span className="acpmux-location-action-icon" aria-hidden="true">
              <MenuFolderIcon />
            </span>
          )}
          <span className="acpmux-menu-text acpmux-location-name">
            <span className="acpmux-menu-label">{pathEntry.label}</span>
          </span>
          <span className="acpmux-location-check" aria-hidden="true">
            {pathEntry.value === current && <CheckIcon />}
          </span>
        </span>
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
        <span
          className="acpmux-location-row"
          // tooltip-allow: the row shows the branch; the tooltip is the full path
          title={worktree.id}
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
      <span
        className="acpmux-location-row"
        // tooltip-allow: the row shows the name; the tooltip is the full path
        title={folder.id}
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
          <button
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
              if (menuBox && heldHeight === undefined) {
                setHeldHeight(Math.round(menuBox.getBoundingClientRect().height));
                menuBox.addEventListener("pointerleave", () => setHeldHeight(undefined), { once: true });
              }
              toggle(group, !disclosure.open);
            }}
          >
            <BranchIcon />
            {disclosure.count || undefined}
            <ChevronRightIcon />
          </button>
        )}
        <span className="acpmux-location-check" aria-hidden="true">
          {leadCurrent && <CheckIcon />}
        </span>
      </span>
    );
  };
  // While searching, horizontal arrows edit text until the person navigates to a row.
  const arrow = (key: string) => {
    if (pathTarget || (typed && highlightBy !== "keyboard") || (key !== "ArrowRight" && key !== "ArrowLeft")) return false;
    const place = highlighted.current ? shown.get(highlighted.current) : undefined;
    if (!place?.disclosure) return false;
    const open = key === "ArrowRight";
    if (place.disclosure.open === open) return false;
    toggle(place.group, open);
    return true;
  };

  return (
    <span ref={control} className="acpmux-location-picker">
      <button
        ref={trigger}
        type="button"
        className="acpmux-location-button ui-ghost ui-ghost-sm"
        aria-label={label}
        // tooltip-allow: the fixed footer column may truncate a long folder name; with none picked the tooltip names the control, so its key (data-tooltip-shortcut) still shows.
        title={pendingRepository || current || label}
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
      </button>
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
            setQuery(next);
            if (next.trim() !== typed && searchCollapsed.size) setSearchCollapsed(new Set());
          }}
          onSubmit={submit}
          onCancel={close}
          onHighlight={(value, by) => {
            highlighted.current = value;
            setHighlightBy(by);
          }}
          // Tab completes a folder's path into the field, never an action's or GitHub row's.
          completionText={completionFor}
          // `/`, `/Users`, `/home`: the host refuses them as a chat folder, so choosing one steps into it.
          opensOnly={(value) => pathByValue.get(value)?.opensOnly === true}
          onCommand={(event) => {
            if (event.nativeEvent.isComposing) return;
            const worktreeArrow =
              !event.altKey && !event.metaKey && !event.ctrlKey && !event.shiftKey && arrow(event.key);
            if (event.key === "Escape") escaped.current = true;
            if (worktreeArrow) event.preventDefault();
            if (event.key === "Tab" && !event.shiftKey) {
              const active =
                (highlighted.current && (listed.has(highlighted.current) || pinned.includes(highlighted.current))
                  ? highlighted.current
                  : undefined) ??
                listValues[0] ??
                pinned[0];
              if (
                active?.startsWith("\u0000") ||
                (pathTarget && active !== undefined && completionFor(active) === query)
              ) {
                event.preventDefault();
                event.preventBaseUIHandler?.();
              }
            }
          }}
          label={t("composer.folderSearch")}
          placeholder={t("composer.folderSearch")}
          inputClassName="acpmux-location-search"
          listClassName="acpmux-location-folders"
          itemClassName="acpmux-menu-item"
          isItemCurrent={(value) => (shown.has(value) || pathByValue.has(value)) && value === current}
          itemLabel={(value) => {
            if (pathByValue.has(value)) return undefined;
            const place = shown.get(value);
            if (!place?.disclosure) return undefined;
            return [place.group.name, leadSuffix(place.group.lead), disclosureLabel(place.disclosure)]
              .filter(Boolean)
              .join(" · ");
          }}
          renderItem={row}
          autoHighlight
          inline
          // Thousands of projects (Leo 2026-11-04): only visible rows mount.
          // A heading changes a row's margin, not its box, and a hairline makes it taller: either change remeasures.
          virtualRows={{
            estimate: 28,
            sizeKey: (value) => (sections.get(value) ?? "") + (dividerOf(value) ?? "\u0000"),
          }}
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

const NO_PATH_ROWS: readonly FolderPathRow[] = [];

/// The list's values in order: each repo's rows (lead, New Worktree, open worktrees) stay together, placed by its newest folder's use, with added repos among them by theirs. In path mode (typing `/…` or `~/…`), directory navigation rows lead alone. With words typed: folders in search order, then matching repos. Cloud appends each machine's folders.
function orderedRows({
  cloud,
  cloudRows,
  githubRows,
  shown,
  typed,
  pathEntries,
  pathTarget,
}: {
  cloud: boolean;
  cloudRows: ReadonlyMap<string, { id: string; at?: number | undefined }>;
  githubRows: ReadonlyMap<string, AddedRepo>;
  shown: ReadonlyMap<string, { group: { key: string; members: readonly FolderChoice[] } }>;
  typed: string;
  pathEntries: readonly FolderPathRow[];
  pathTarget: ReturnType<typeof folderPathTarget>;
}): RowBlock[] {
  if (pathEntries.length > 0) {
    const blocks = pathEntries.map((entry) => ({ key: entry.value, rows: [entry.value], ids: [entry.value] }));
    if (cloud && pathTarget && pathTarget.bare !== "/") {
      const needle = pathTarget.bare.toLowerCase();
      cloudRows.forEach((folder, value) => {
        if (folder.id.toLowerCase().startsWith(needle)) blocks.push({ key: value, rows: [value], ids: [value] });
      });
    }
    return blocks;
  }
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
  const blocks: { block: RowBlock; at: number | undefined }[] = [];
  let previous: string | undefined;
  shown.forEach((place, value) => {
    const group = place.group;
    if (group.key !== previous) {
      blocks.push({
        block: { key: "\u0000repo:" + group.key, rows: [], ids: group.members.map((member) => member.id) },
        at: newestUse(group.members),
      });
      previous = group.key;
    }
    blocks[blocks.length - 1]!.block.rows.push(value);
  });
  // Cloud: the machines' own folders under their headings, after the one list.
  const machines = cloud
    ? [...cloudRows.keys()]
        .filter((value) => !recentCloud.has(value))
        .map((value) => ({ key: value, rows: [value], ids: [value] }))
    : [];
  if (typed) return [...blocks.map(({ block }) => block), ...repos.map(({ block }) => block), ...machines];
  return [...mergeByRecentUse(blocks, repos), ...machines];
}

/// How many Cloud folders join the recent list: the ones chats worked in last. With many Cloud chats the rest stay
/// under their machines, so This Mac's projects are never pushed out of view.
const RECENT_CLOUD_FOLDERS = 5;
const NO_VALUES: ReadonlySet<string> = new Set();

/// The Cloud folder rows that list among the recents (newest `RECENT_CLOUD_FOLDERS` with a known time).
function recentCloudRows(cloudRows: ReadonlyMap<string, { at?: number | undefined }>): ReadonlySet<string> {
  const timed = [...cloudRows].filter(([, folder]) => folder.at !== undefined);
  timed.sort(([, a], [, b]) => b.at! - a.at!);
  return new Set(timed.slice(0, RECENT_CLOUD_FOLDERS).map(([value]) => value));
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
  input?.focus();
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
