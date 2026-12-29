/// A Cloud chat with no folder is a first-class start (Leo, 2026-11-09: "We need
/// to be able to have it so, like, this no folder selected should be, like, good as well").
/// The page sends it with `home: true` (cloudRun.ts `cloudStartFolder`): nothing is copied, and the
/// machine's acpmux runs the chat in a fresh owner-only `~/chats/<chat>` (acpmux `server/remote_guard.rs`
/// `peer_scratch`, `cloud_chat_folder_under`), not the home folder, which holds machine state and
/// copies of other chats' folders (`~/work`). `/cd` or `cmux chat cd` adds a repository later.
/// The chip's words live only in `FOLDERLESS_CLOUD_LABELS` (keys in Localizable.xcstrings).

import { chatComputerId } from "./chatMachine";
import { emptyFolderLabel } from "./composerContextModel";
import type { AcpmuxSnapshot } from "./model";
import { isAgentHome, projectLabel } from "./sessionList";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

export const FOLDERLESS_CLOUD_LABELS = {
  /// Chip face for Cloud picked with no folder: a valid state, never "Choose folder".
  label: "composer.cloudNoFolder",
  /// Chip's accessible description (not a folder-menu line).
  detail: "composer.cloudNoFolderDetail",
} as const;

/// What the folder chip says:
/// - `folder`: a picked folder's name;
/// - `newProject`: New Project picked;
/// - `noProject`: no folder for a chat on this Mac (private folder);
/// - `cloudFresh`: Cloud, no folder: fresh folder on the machine;
/// - `choose`: nothing picked: No folder, settled (composerContextModel.ts emptyFolderLabel), no Cloud detail.
export type FolderChipState = "folder" | "newProject" | "noProject" | "cloudFresh" | "choose";

/// Chip words per state except `folder` (shows the folder's name).
export const FOLDER_CHIP_LABELS = {
  folder: emptyFolderLabel,
  newProject: "project.new",
  noProject: emptyFolderLabel,
  cloudFresh: FOLDERLESS_CLOUD_LABELS.label,
  choose: emptyFolderLabel,
} as const satisfies Record<FolderChipState, string>;

export function folderChipState({
  folder,
  newProject = false,
  noProject = false,
  cloud,
}: {
  folder: string | undefined;
  newProject?: boolean;
  noProject?: boolean;
  /// The chat runs on Cloud (picked for a new chat, or its machine is a Cloud one).
  cloud: boolean;
}): FolderChipState {
  if (newProject) return "newProject";
  if (folder) return "folder";
  if (cloud) return "cloudFresh";
  return noProject ? "noProject" : "choose";
}

/// `<home>/chats/<chat>`: a Cloud chat's fresh folder, as acpmux makes it.
const CLOUD_CHAT_FOLDER = /^((?:\/home\/[^/]+)|\/root)\/chats\/[^/]+\/*$/;
const CLOUD_MIRROR_FOLDER_RE = /\/chats\/folders\/[^/]+\//;
const TRAILING_SLASHES_RE = /\/+$/;

/// Whether `cwd` is the fresh folder of a folderless Cloud chat, so the chip reads `cloudFresh`, not
/// the generated name. Path shape only: callers ask only for Cloud machines (an SSH machine's
/// `~/chats/api` is the person's project).
export function isCloudChatFolder(cwd: string | undefined): boolean {
  return cwd !== undefined && CLOUD_CHAT_FOLDER.test(cwd);
}

/// `~/chats/folders/<session>/<name>`: a folder of this Mac a Cloud machine holds for one chat (cloud-ts
/// machine ext/folder.ts copies, ext/projection.ts overlays). Internal to that chat's start, never a
/// project of the machine: the Mac's own folder is the pick (cmux#76192: a failed start listed one under
/// its lease machine's raw name).
export function isCloudMirrorFolder(cwd: string | undefined): boolean {
  return cwd !== undefined && CLOUD_MIRROR_FOLDER_RE.test(`${cwd}/`);
}

/// The machine's home from a folderless Cloud chat's folder (`/home/cmux/chats/x` -> `/home/cmux`);
/// undefined otherwise. `/cd ~/work/api` goes there.
export function cloudChatHome(cwd: string | undefined): string | undefined {
  return cwd === undefined ? undefined : CLOUD_CHAT_FOLDER.exec(cwd)?.[1];
}

/// The folder the chip names for a chat: its cwd, unless that is its private folder (this Mac's
/// agent home, or a Cloud chat's `~/chats/<chat>`), which reads as folderless. `cloud`: the chat's
/// machine is Cloud (an SSH machine's `~/chats/api` is a project).
export function chatOwnFolder(cwd: string | undefined, cloud: boolean): string | undefined {
  if (!cwd || isAgentHome(cwd) || (cloud && isCloudChatFolder(cwd))) return undefined;
  return cwd.replace(TRAILING_SLASHES_RE, "") || "/";
}

/// The folder the composer names from its summary while `computer` (`chatComputerId`) is the chat's:
/// its own folder (`chatOwnFolder`), else none. The chip draws it and a Cloud start copies exactly it
/// (cloudRun.ts `composerCloudStartFolder`). A host-offered folder (a New Tab page's inherited
/// `cwd`) is not the chat's.
export function shownChatFolder(
  summary: Pick<Summary, "cwd" | "peer" | "host" | "hostKind"> | undefined,
  computer: string,
  cloud: boolean,
): string | undefined {
  if (!summary?.cwd || chatComputerId(summary) !== computer) return undefined;
  return chatOwnFolder(summary.cwd, cloud);
}

/// Chip face for a chat's cwd: state and, for a folder, its last path component. A Cloud chat names
/// its folder on its machine (`/home/cmux/work/api` reads "api"), never this Mac's.
export function chatFolderFace(cwd: string | undefined, cloud: boolean): { state: FolderChipState; name?: string } {
  const folder = chatOwnFolder(cwd, cloud);
  const state = folderChipState({ folder, cloud });
  return folder ? { state, name: projectLabel(folder) } : { state };
}

/// A started Cloud chat still in its fresh folder: the chip names it as the machine has it
/// (`/home/cmux/chats/s-1` reads "s-1"), never No folder. Undefined for an unsent chat and for
/// other folders.
export function startedCloudFolderName(
  cwd: string | undefined,
  { cloud, started }: { cloud: boolean; started: boolean },
): string | undefined {
  if (!started || !cloud || !isCloudChatFolder(cwd)) return undefined;
  return projectLabel(cwd!.replace(TRAILING_SLASHES_RE, ""));
}

/// What the folder chip opens:
/// - `localFolders`: this Mac's folders and Add folder… for a new chat;
/// - `cloudSources`: a new Cloud chat's repositories and Cloud machine folders, and Folder on this Mac when the
///   page is this Mac's (`cloudListsThisMac`);
/// - `chatFolders`: the chat's machine folders (sessions' folders, host list `machineFolders`), Add
///   folder… only on this Mac;
/// - `label`: no menu: a started chat with nothing to open, or a sent Cloud start (folder fixed).
export type FolderMenuKind = "localFolders" | "cloudSources" | "chatFolders" | "label";

export function folderMenu({
  cloudStartOut,
  readOnly,
  newChats,
  onThisMac,
  localChoices,
  cloudMachine,
  cloudListsThisMac = false,
}: {
  /// A Cloud start this page sent is out (App.tsx `cloudStarting`).
  cloudStartOut: boolean;
  /// The folder is fixed (started chat, or a surface with no folder pick).
  readOnly: boolean;
  /// A started chat whose folder menu starts a new chat (`onNewChat`).
  newChats: boolean;
  /// The picked machine is this Mac (the page's own acpmux).
  onThisMac: boolean;
  /// This Mac's folder list was given (`projectChoices`).
  localChoices: boolean;
  /// The chat runs on Cloud, or Cloud is picked.
  cloudMachine: boolean;
  /// Cloud is picked for a new chat on a page of this Mac, so the menu lists this Mac's folders: a folder of this
  /// Mac goes to Cloud as itself (projected or copied), one chosen in the panel as much as a listed one.
  cloudListsThisMac?: boolean;
}): { kind: FolderMenuKind; addFolder: boolean } {
  if (cloudStartOut) return { kind: "label", addFolder: false };
  if (!readOnly && cloudMachine) return { kind: "cloudSources", addFolder: cloudListsThisMac && localChoices };
  if (!readOnly && onThisMac && localChoices) return { kind: "localFolders", addFolder: true };
  if (readOnly && !newChats) return { kind: "label", addFolder: false };
  return { kind: "chatFolders", addFolder: newChats && onThisMac && !cloudMachine };
}

/// Folders a `chatFolders` menu lists: the host's list for the chat's machine first (`projectChoices`
/// on this Mac, `machineFolders` on its other machine, none otherwise), then its chats' folders.
/// Excludes private folders: this Mac's agent home (a host list drew it as a bare UUID, cmux#53226)
/// and a Cloud `~/chats/<chat>` or `~/chats/folders/<session>/<name>`.
export function chatFolderChoices<F extends { id: string }>({
  known,
  listed,
  cloudMachine,
}: {
  known: readonly F[];
  listed: readonly F[] | undefined;
  cloudMachine: boolean;
}): F[] {
  const out: F[] = [];
  const keep = (folder: F) =>
    !isAgentHome(folder.id) && !(cloudMachine && (isCloudChatFolder(folder.id) || isCloudMirrorFolder(folder.id)));
  if (listed) {
    const seen = new Set<string>();
    for (const folder of listed) {
      seen.add(folder.id);
      if (keep(folder)) out.push(folder);
    }
    for (const folder of known) {
      if (!seen.has(folder.id) && keep(folder)) out.push(folder);
    }
  } else {
    for (const folder of known) {
      if (keep(folder)) out.push(folder);
    }
  }
  return out;
}
