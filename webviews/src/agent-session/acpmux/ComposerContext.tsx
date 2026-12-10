import { acpmuxPerf } from "./perf";
import { useLocationShortcut } from "./composerControls";
import React, { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { Combobox } from "../../ui/Combobox";
import { Menu, MenuButton, MenuPopup, MenuRadioGroup, MenuRadioItem } from "../../ui/Menu";
import { Popover } from "../../ui/Popover";
import { BrowseFailure } from "./BrowseFailure";
import { browseFailureMessage } from "./browseFailureModel";
import type { AcpmuxSnapshot } from "./model";
import { ChevronIcon } from "./ComposerPickers";
import { WaitSpinner } from "./conversation/WaitSpinner";
import {
  DevicesIcon,
  EnvironmentIcon,
  EnvironmentPicker,
  ServerIcon,
  type RunRowDetails,
  type EnvironmentFaceStyle,
  type SavedEnvironmentRows,
  type MoveTarget,
} from "./EnvironmentPicker";
import { SECTION_LABELS, environmentStateLabel, useMachineRefresh } from "./environmentPickerModel";
import { machineColor } from "./machineColor";
import {
  CLOUD_V2_MACHINE_HOME,
  cloudV2MachineFolders,
  cloudV2PickFolder,
  cloudV2MachinePick,
  isCloudV2Machine,
  setCloudV2MachinePick,
  subscribeCloudV2MachinePick,
} from "./cloudV2Machines";
import {
  isCloudMachineRow,
  refreshCloudMachines,
  runCloudMachine,
  useCloudMachines,
  useCloudSignedIn,
  useCloudTeams,
  withCloudMachines,
  withCloudSleep,
  type CloudMachine,
  currentCloudLastSeenAt,
  freshCloudMachine,
  useCloudLastSeenAt,
  cloudMachineRowId,
} from "./cloudMachines";
import {
  environmentReady,
  environmentPickable,
  environmentSections,
  knownMachines,
  orderEnvironments,
  savedEnvironmentIsFolder,
  savedEnvironmentLabel,
  type ConnectKind,
  type EnvironmentKind,
  type OffloadKind,
  type OffloadReasons,
  type PeerGroup,
} from "./environments";
import type { PeerLinkDetail } from "./linkState";
import type { UnavailableGroup } from "./environmentPickerModel";
import { BranchGlyph } from "./BranchGlyph";
import { FolderPopover } from "./FolderPopover";
import { isGitHubLocation } from "./folderRows";
import { cloudRepositoryPick, cloudSourceFolders, type CloudFolder, cloudV2ChipFolder } from "./sourcePickerModel";
import { GitHubMark, GitHubGlyph } from "./GitHubIcons";
import { githubFolderRepo, useGitHubPicker, type GitHubPicker, isGitURLFolder } from "./githubRepos";
import { ExtraFolderList } from "./ExtraFolderList";
import {
  addExtraFolder,
  draftFolders,
  removeExtraFolder,
  type ExtraFolderControl,
  type ExtraFolderRows,
} from "./extraFolders";
import type { BrowseRequest, BrowseResult } from "./browseProject";
import type { Project } from "./ProjectChooser";
import { ProjectBadge } from "./ProjectBadge";
import { MacBookGlyph } from "./MacBookGlyph";
import { DeviceGlyphShapes } from "../../ui/DeviceGlyph";
import { DEVICE_GLYPH_VIEWBOX } from "../../ui/deviceGlyphPaths";
import { useDeviceKind } from "../../ui/deviceKinds";
import { projectSuffixes } from "./projectSuffix";
import { belowCheckout, folderRepo, isMainCheckout, worktreeName, type ProjectRepo } from "./projectRepos";
import { isAgentHome, projectLabel, SessionsBy, startedByPerson } from "./sessionList";
import { translate as t, useT } from "./i18n";
import { useLocationOpener, useLocationPopover } from "./locationPopover";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import { focusAfterEscape } from "../../ui/escapeFocus";
import { CloudOptionsMenu } from "./cloudOptions/CloudOptionsMenu";
import type { CloudOptionsState } from "./cloudOptions/types";
import { AUTO_ENVIRONMENT } from "./cloudEnvironmentChoice";
import type { RunModeRows } from "./sandboxRun";
import { machineLoadWarning, type MachineResources } from "./machineResources";
import { useComposerSettings } from "./composerSettings";
import { useConnectionQuiet } from "../../ui/lasting";
import { CONTEXT_LABELS, splitForMiddleTruncation, locationMenuResize } from "./composerContextModel";
import {
  FOLDER_CHIP_LABELS,
  FOLDERLESS_CLOUD_LABELS,
  chatFolderChoices,
  shownChatFolder,
  folderChipState,
  startedCloudFolderName,
  folderMenu,
  type FolderChipState,
} from "./folderlessCloud";
import { chatComputerId, ownMachineName, type ChatPlace, routeOnOwnCloud } from "./chatMachine";
import { useMachineCard } from "./useMachineCard";
import { AutoIcon } from "./AutoWhere";
import { AUTO_LOOK } from "./autoWhereModel";
import { useSameValue } from "./session-info/sameValue";
import { useReleaseFlag } from "../../experiments/releaseFlags";
/// How a new chat's strip asks where it runs (gallery seam; `where-machine` ships). Leo, 2026-11-03,
/// on Codex desktop's strip: "chatgpt codex has nicer ways to deal with stuff".
/// - `where-machine`: Project | Where (This Mac, Cloud, Other devices). Other devices lists the person's
///   machines (Cloud ones too) in the Where menu, whose face names the pick: no machine chip. Cloud's
///   image is Settings > Cloud's Default image (the user, 2026-11-24); it reuses the person's machine or
///   makes one (design/composer.md rule 18).
/// - `where-machine-always`: kept for saved settings; same as `where-machine`.
/// - `cloud-toggle` (ChatGPT Work): Project | Machine (This Mac first), plus a cloud toggle asking
///   "Where should this chat run?".
/// - `combined`: one control for This Mac, Cloud and Other devices (Austin 2026-11-12), machines behind Machines….
/// A started chat always has the one combined control.
export type StripLayout = "where-machine" | "where-machine-always" | "cloud-toggle" | "combined";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;
type Session = AcpmuxSnapshot["sessions"][number];
const NO_SESSIONS: readonly Session[] = [];
const NO_LOCATIONS: Location[] = [];
/// What the machine and folder lists read of a chat.
export const placeFields = (session: Session): readonly unknown[] => [
  session.cwd,
  session.peer,
  session.hostKind,
  session.host,
  // Folders list only chats the person started: a child's tags arrive after it is made.
  startedByPerson(session),
];
/// `section`: machine list section; `disabled`: listed but not a pick (connecting or down).
type Location = {
  id: string;
  label: string;
  detail?: string;
  repo?: ProjectRepo;
  section?: string;
  disabled?: boolean;
  warning?: boolean;
};
type Computer = Location & {
  kind: EnvironmentKind;
  connected?: boolean;
  state?: string;
  downSince?: number;
  cloudMachine?: CloudMachine;
  resources?: MachineResources;
};
const NO_PEER_KINDS: Record<string, "ssh" | "cloud"> = {};
const NO_PEER_CONNECTED: Record<string, boolean> = {};
const NO_PEER_STATES: Record<string, string> = {};
const NO_PEER_RESOURCES: Record<string, MachineResources> = {};
const NO_PEER_GROUPS: Record<string, PeerGroup> = {};
const NO_PEER_LINKS: Record<string, PeerLinkDetail> = {};
const NO_OFFLOADS: readonly OffloadKind[] = [];

/// The location strip on the composer card's top edge (hq#1957): folder · computer, then branch. New
/// chats pick a local or Cloud computer and a known folder. After the first turn both are fixed (Leo
/// 2026-10-13): the folder menu starts a new chat (`onNewChat`). The strip always draws at one height,
/// so late project or host names move nothing.
export function ComposerContext({
  summary,
  sessions: listedSessions = NO_SESSIONS,
  peers = [],
  peerKinds = NO_PEER_KINDS,
  peerConnected = NO_PEER_CONNECTED,
  peerStates = NO_PEER_STATES,
  peerResources = NO_PEER_RESOURCES,
  peerGroups = NO_PEER_GROUPS,
  peerLinks = NO_PEER_LINKS,
  environments = false,
  started = false,
  onProject,
  onFolderPicked,
  projectChoices,
  pickedBefore,
  cloudV2 = false,
  machineFolders,
  onBrowseProject,
  onNewWorktree,
  onGitHubHere,
  onCloneRepository,
  onCloudFolderWaiting,
  sourceRepository,
  cloningRepository,
  pendingRepository,
  onNewProject,
  newProject = false,
  newProjectName,
  onNoProject,
  noProject = false,
  localName,
  route,
  onNewChat,
  onBrowseFolder,
  onConnect,
  connectOnlyWhenEmpty = false,
  onOffload,
  placeControl,
  offloads = NO_OFFLOADS,
  offloadReasons,
  moveTargets,
  onMoveTo,
  saved,
  onRefreshMachines: onRefreshPeers,
  onComputer,
  cloudMachines,
  onCloudMachine = (machine) => void runCloudMachine(machine),
  onCloudMachinePicked,
  runMode,
  closeOnTrustAsk = false,
  showMachineLoadWarnings,
  environmentFace,
  stripLayout = "where-machine",
  branchBelow = false,
  runDetails,
  cloudWorksOn,
  cloudSignedIn: cloudSignedInSeam,
  extraFolders,
  unavailableGroup,
  unavailableExpanded,
  cloudStartOut = false,
  github: githubSeam,
}: {
  summary?: Summary;
  sessions?: readonly Session[];
  peers?: string[];
  /// Each peer's transport (`AcpmuxSnapshot.peerKinds`): its picker section.
  peerKinds?: Record<string, "ssh" | "cloud">;
  /// Whether each peer is connected (`AcpmuxSnapshot.peerConnected`): the status mark.
  peerConnected?: Record<string, boolean>;
  /// Each peer's link state (`AcpmuxSnapshot.peerStates`): connecting or down machines list greyed, not pickable.
  peerStates?: Record<string, string>;
  /// Each peer's cached one-minute host health, from the sidebar's acpmux reading.
  peerResources?: Record<string, MachineResources>;
  /// Each peer's group (`AcpmuxSnapshot.peerGroups`): agent machines sit behind the Agent machines list, own ones inline.
  peerGroups?: Record<string, PeerGroup>;
  /// Each peer's link (`AcpmuxSnapshot.peerLinks`): how long it has been down, so long-down machines go under
  /// Unavailable (environments.ts environmentUnavailable).
  peerLinks?: Record<string, PeerLinkDetail>;
  /// The computer control is the environment picker (EnvironmentPicker.tsx): Local, SSH, Cloud sections, ⌥⌘1–9.
  /// The agent page always passes it (Leo 2026-10-30); off, the plain Computer menu.
  environments?: boolean;
  started?: boolean;
  onProject?(cwd: string, peer?: string): void;
  /// The person picked `cwd`, a folder of this Mac, from the folder menu (not a machine switch's first folder,
  /// another machine's folder or a GitHub repo): New Tab keeps it as the next default.
  onFolderPicked?(cwd: string): void;
  projectChoices?: Project[];
  /// A folder picked before (New Tab's Cloud default): with Cloud picked it shows on the chip, as a pick here does (cmux#53226).
  pickedBefore?: string | undefined;
  /// Cloud v2 is the Cloud here: with Cloud picked the chip names the chat's folder of this Mac as itself, picked
  /// here or not (sourcePickerModel.ts cloudV2ChipFolder).
  cloudV2?: boolean;
  /// A chat on another machine: that machine's own folders (`project.list`), listed while it is picked; a pick is this chat's folder.
  machineFolders?: Project[];
  onBrowseProject?(request?: BrowseRequest): Promise<BrowseResult> | BrowseResult | void;
  /// New Worktree (cx-lyqio.2): a new chat on this Mac starts in a worktree of its folder.
  onNewWorktree?(cwd: string): void;
  /// A GitHub repo (`owner/name`) picked for a new chat on this Mac: the host finds the checkout (one of
  /// `candidates`, folders whose remote names it) or clones it, and starts in a new worktree. Without it a pick moves the chat to Cloud.
  onGitHubHere?(repo: string, candidates: string[]): void;
  onCloneRepository?(url: string): Promise<string>;
  onCloudFolderWaiting?(waiting: boolean): void;
  sourceRepository?: { cwd: string; name: string };
  cloningRepository?: string;
  pendingRepository?: string;
  /// A new chat's New Project (FolderPopover, newtab/newProject.ts); `newProject` while chosen: the strip reads New Project until send makes the folder.
  onNewProject?(): void;
  newProject?: boolean;
  /// The new project's name field, after the folder control while `newProject` (newtab/NewProjectName.tsx).
  newProjectName?: React.ReactNode;
  /// A new chat's No folder (FolderPopover); `noProject` while chosen.
  onNoProject?(): void;
  noProject?: boolean;
  /// This Mac's name (the handshake's `machineName`).
  localName?: string;
  /// The page's route to its acpmux (chatMachine.ts `chatPlace`): over a remote route `local` names the machine reached, not this Mac.
  route?: ChatPlace;
  /// A started chat's New Chat Here, or a folder picked from its menu: a new chat there, in its own tab.
  onNewChat?(cwd: string): void;
  /// A started chat's Add folder…: the host's folder panel, then a new chat there.
  onBrowseFolder?(): Promise<string | undefined>;
  /// A new chat's Computer menu ends with SSH… and New Cloud Machine, opening the host's connect flows
  /// (Lawrence 2026-10-06: "I cannot click on cmux Cloud SSH").
  onConnect?(kind: ConnectKind): void;
  /// New Tab without Labs shows setup only until another computer is listed.
  connectOnlyWhenEmpty?: boolean;
  /// A started chat's one move in the environment picker: Move to Cloud (chat on this Mac) or Bring Back Local
  /// (chat a move put on Cloud), as `offloads` lists. None when the host passes none (floating chat).
  onOffload?(kind: OffloadKind): void;
  /// A started chat's place control (place/PlaceControl.tsx: Local, Cloud, Auto), beside the Move rows, which stay. None while the app reports no place.
  placeControl?: React.ReactNode;
  /// The moves the app offers this chat now (`pane.tabState` `moves`): the picker offers only these, whatever the machine's kind.
  offloads?: readonly OffloadKind[];
  /// Why each offered move would refuse now (`pane.tabState` `moveReasons`, e.g. no first message): the row is disabled and says so.
  offloadReasons?: OffloadReasons;
  /// A started chat's Move to… (EnvironmentPicker `moveTargets`): this Mac and reachable Cloud machines,
  /// from `pane.tabState`; a pick runs `onMoveTo` with the target's id.
  moveTargets?: readonly MoveTarget[];
  onMoveTo?(id: string): void;
  /// New Tab's saved environments in the picker. A picked one alone names where the chat starts: the folder
  /// control steps aside. One that is just a folder on this computer is a folder instead, listed and named
  /// by the folder menu, with This Mac the machine.
  saved?: SavedEnvironmentRows;
  /// Called when the machine list opens, and every few seconds while open: re-read machines and status.
  onRefreshMachines?(): void;
  /// A new chat's machine was picked (`local` for this Mac) with no known folder; with one, the pick is `onProject(folder, peer)`.
  onComputer?(computer: string): void;
  /// The account's Cloud machines (cloudMachines.ts); default the app's list, re-read as the list opens. New chats only.
  cloudMachines?: readonly CloudMachine[];
  /// A pick of one acpmux does not list: it resumes (paused) or opens; by default through the app.
  onCloudMachine?(machine: CloudMachine): void;
  /// Reports the selected account machine to the pane before its resume/open hint; `undefined` clears the draft target on a non-Cloud pick.
  onCloudMachinePicked?(machine: CloudMachine | undefined): void;
  /// A new chat's Run as in the picker (Persistent or Sandboxed, hq#3367).
  runMode?: RunModeRows;
  /// A trust question beats an open destination picker.
  closeOnTrustAsk?: boolean;
  /// Gallery seam; defaults to the persisted composer setting.
  showMachineLoadWarnings?: boolean;
  /// Gallery seam: the environment control's look (EnvironmentPicker `faceStyle`).
  environmentFace?: EnvironmentFaceStyle;
  /// Gallery seam: a new chat's strip layout (StripLayout); `where-machine` ships.
  stripLayout?: StripLayout;
  /// The host draws the branch (ComposerBranch) in the bottom row so it holds still as the draft grows (ask-f87d5d43b4,
  /// Leo 2026-11-22: "this still being at the top of the composer as it grows is the same issue").
  branchBelow?: boolean;
  /// Gallery seam: `cloud-toggle` rows' second lines, as in ChatGPT Work (the shipped picker has none, design/environment-picker.md rule 0).
  runDetails?: RunRowDetails;
  /// Gallery seam, ChatGPT Work's model (not built in cmux): with Cloud picked, the machine chip says which
  /// machine the Cloud agent works on ("works on studio-mac").
  cloudWorksOn?: string;
  /// Gallery seam; defaults to the app's Cloud account state (cloudMachines.ts).
  cloudSignedIn?: boolean;
  /// A new chat's extra folders (extraFolders.ts, acpmux `additionalDirectories`): Add another folder… adds one
  /// of the picked machine's folders, removable. Another machine picked starts over. `onBrowse` is this Mac's
  /// chooser; other machines use their listed folders or a typed path.
  extraFolders?: ExtraFolderControl;
  /// Gallery seam: how machine lists show machines acpmux cannot reach (`collapsed` ships), and whether the group starts open.
  unavailableGroup?: UnavailableGroup;
  unavailableExpanded?: boolean;
  /// A Cloud start this page sent is out (App.tsx `cloudStarting`): the folder went with it, so the folder chip
  /// is a plain label until it ends (folderlessCloud.ts `folderMenu`).
  cloudStartOut?: boolean;
  /// Gallery and test seam: the folder menu's GitHub part (githubRepos.ts); defaults to the page's store.
  /// Shown only for a new chat with Cloud picked.
  github?: GitHubPicker;
}) {
  acpmuxPerf.render("composer:context");
  // Machines and folders read only where each chat runs (`placeFields`): other changes (status, unread,
  // title, cost) don't rebuild them (sessionList.ts `SessionsBy`).
  const placeLists = useRef<SessionsBy | null>(null);
  placeLists.current ??= new SessionsBy(placeFields);
  const sessions = placeLists.current.of(listedSessions);
  // The chat's own place (`placeFields` of its summary): same object while where it runs is unchanged, so the
  // lists don't rebuild when other summary fields change. A New Tab's summary is remade per snapshot.
  const placedSummary = useRef<Summary | undefined>(undefined);
  if (!samePlace(placedSummary.current, summary)) placedSummary.current = summary;
  const summaryPlace = placedSummary.current;
  const t = useT();
  const composerSettings = useComposerSettings();
  const newChat = !started && onProject !== undefined;
  const accountMachines = useCloudMachines();
  const teams = useCloudTeams();
  const options = runMode?.cloudOptions;
  const activeTeam = teams.find((team) => team.active);
  const environmentTeam = teams.find((team) => team.id === options?.value.team) ?? activeTeam;
  const differentTeam = !started && environmentTeam !== undefined && environmentTeam.id !== activeTeam?.id;
  const accountSignedIn = useCloudSignedIn();
  const cloudSignedIn = cloudSignedInSeam ?? accountSignedIn;
  const pageGitHub = useGitHubPicker();
  const github = githubSeam ?? pageGitHub;
  const shownMachines = cloudMachines ?? accountMachines;
  // The kept list's age (cloudMachines.ts lastSeenAt): only the app's list has one, not a seam's.
  const cloudOn = useReleaseFlag("cloudRelease");
  const accountLastSeenAt = useCloudLastSeenAt();
  const cloudLastSeenAt = cloudMachines ? undefined : accountLastSeenAt;
  // The page's own acpmux by name: this Mac, or the machine a remote route reaches (chatMachine.ts).
  const ownName = ownMachineName(summary, localName, peerKinds, route);
  // Every machine acpmux lists (`_acpmux/status` peers) and every host its chats ran on, with transport and
  // state, for both pickers; a new chat adds account Cloud machines acpmux doesn't list (e.g. paused).
  const computers = useMemo(() => {
    // A Cloud machine with no acpmux link that the account says is paused or resuming reads so, not as lost; in a new chat a paused one is a pick that resumes it.
    const listed = withCloudSleep(
      availableComputers(
        summaryPlace,
        sessions,
        peers,
        peerKinds,
        ownName,
        peerConnected,
        peerStates,
        peerResources,
        peerLinks,
        peerGroups,
      ),
      shownMachines,
      newChat,
    );
    // cmux Cloud off by release flag: no Cloud machine is a choice; the one a started chat runs on still names it.
    if (!cloudOn || differentTeam)
      return listed.filter((row) => row.kind !== "cloud" || (!newChat && row.id === computerId(summaryPlace)));
    if (!newChat) return listed;
    const detail = t(CONTEXT_LABELS.cloud);
    return withCloudMachines(listed, shownMachines, peers, computerId(summaryPlace)).map((row) =>
      isCloudMachineRow(row) ? { ...row, detail } : row,
    );
  }, [
    summaryPlace,
    sessions,
    peers,
    peerKinds,
    peerConnected,
    peerStates,
    peerResources,
    peerLinks,
    peerGroups,
    ownName,
    newChat,
    shownMachines,
    t,
    cloudOn,
    differentTeam,
  ]);
  // On open, and every few seconds while open: re-read acpmux's peers and, for a new chat, the app's Cloud
  // machines. A menu with connect rows also reads the Cloud account, so Sign in goes away once signed in
  // (an older chat's menu otherwise keeps offering it).
  const readsCloudAccount = !cloudMachines && (newChat || onConnect !== undefined);
  // The app is asked once at mount, not on menu open, so the first frame already has this page's answer
  // (cloudMachines.ts starts unknown; account state and machines come from this page's own reply).
  const accountAsked = useRef(false);
  useEffect(() => {
    if (!readsCloudAccount || accountAsked.current) return;
    accountAsked.current = true;
    void refreshCloudMachines();
  }, [readsCloudAccount]);
  const onRefreshMachines = readsCloudAccount
    ? () => {
        onRefreshPeers?.();
        void refreshCloudMachines();
      }
    : onRefreshPeers;
  // The plain Computer menu uses the picker's sections and order (environments.ts), one line each; a machine
  // a chat can't start on yet shows its state on a second line.
  const loadWarnings = showMachineLoadWarnings ?? composerSettings.showMachineLoadWarnings;
  const warningText = useCallback(
    (resources: MachineResources | undefined) => {
      const warning = machineLoadWarning(resources, loadWarnings);
      if (!warning) return undefined;
      return warning.kind === "load"
        ? t("composer.machineHighLoad", { busy: warning.busy, cores: warning.cores })
        : t("composer.machineLowMemory", { free: formatFreeMemory(warning.freeGB) });
    },
    [loadWarnings, t],
  );
  // The picker shows the same warning on a ready machine's row as the plain menu.
  const pickerComputers = useMemo(
    () =>
      computers.map((computer) => {
        const warning = environmentReady(computer) ? warningText(computer.resources) : undefined;
        const autoCloud = computer.kind === "ssh" ? computer.resources?.autoCloud : undefined;
        return warning || autoCloud
          ? {
              ...computer,
              ...(warning ? { loadWarning: warning } : {}),
              ...(autoCloud ? { autoCloud } : {}),
            }
          : computer;
      }),
    [computers, warningText],
  );
  const menuComputers = useMemo(() => {
    const sections = environmentSections(computers);
    return orderEnvironments(computers).map(({ detail: _kind, ...computer }) => {
      // A machine still dialing is a pick with no state word (environmentPickable, Leo 2026-11-24).
      const ready = environmentPickable(computer);
      const warning = warningText(computer.resources);
      return {
        ...computer,
        section: t(SECTION_LABELS[sections.get(computer.id) ?? "fleet"]),
        // An unlisted account Cloud machine says what a pick does, and is a pick.
        ...(ready
          ? {}
          : {
              ...(isCloudMachineRow(computer) ? {} : { disabled: true }),
              detail: environmentStateLabel(computer),
            }),
        ...(ready && warning ? { warning: true, detail: warning } : {}),
      };
    });
  }, [computers, t, warningText]);
  const initialComputer = computerId(summary);
  // A Computer-menu pick holds until the chat or its computer changes, so the new chat's computer shows in the
  // same render (an effect lagged a frame: wrong computer and no folder on a local/peer switch). Each change
  // clears the pick, so it never carries to the next new chat.
  const pickKey = `${summary?.sessionId ?? ""}\u0000${initialComputer}`;
  // Cloud v2: the machine of the person's a new chat was picked onto (cloudV2Machines.ts). It is this draft's
  // alone: another chat, or this one once started, has none.
  const v2Pick = useSyncExternalStore(subscribeCloudV2MachinePick, cloudV2MachinePick, cloudV2MachinePick);
  useEffect(() => () => setCloudV2MachinePick(undefined), [pickKey]);
  const [picked, setPicked] = useState<{ key: string; computer?: string }>({ key: pickKey });
  const [browseError, setBrowseError] = useState<string>();
  // The failed browse, so Retry reruns it. retry-prompt-ok: it reopens the folder chooser.
  const browseRetry = useRef<() => void>(undefined);
  // Counts folder picks: a late folder-panel answer or failure after one is dropped.
  const folderPicks = useRef(0);
  // The folder picked in this menu: with Cloud picked, a folder of this Mac is named only then, never an inherited one (cmux#53226).
  const [pickedHere, setPickedHere] = useState<string>();
  const browseRequest = useRef(0);
  useEffect(
    () => () => {
      browseRequest.current += 1;
      // A folder panel's late answer after the menu is gone picks nothing.
      folderPicks.current += 1;
    },
    [],
  );
  if (picked.key !== pickKey) setPicked({ key: pickKey });
  // Saved environments that are only a folder on this computer: folders, not machines.
  const savedFolders = useMemo(
    () => (newChat ? (saved?.environments ?? []).filter(savedEnvironmentIsFolder) : []),
    [newChat, saved?.environments],
  );
  const savedFolderPick = savedFolders.find((environment) => environment.id === saved?.current);
  // One picked starts the chat on this Mac (NewTabScreen askInEnvironment), so this Mac is the machine shown.
  const selectedComputer = savedFolderPick
    ? "local"
    : picked.key === pickKey && picked.computer
      ? picked.computer
      : initialComputer;
  const setSelectedComputer = (computer: string) => setPicked({ key: pickKey, computer });
  // The chat's own machine is picked and its folders were listed for it.
  const ownMachine = selectedComputer !== "local" && selectedComputer === initialComputer && Boolean(machineFolders);
  // A Cloud machine picked while paused or not yet linked (pickCloudMachine), until acpmux lists it ready,
  // another machine is picked, or the chat changes (a change drops it for good, so an empty New Tab id never inherits it).
  // A machine the account stops listing ends it; one that failed to start stops it moving.
  // `phase`: `checking` while a kept row (list from last launch) waits on a fresh read; `unreachable` if cmux Cloud still did not answer.
  const [waitingPick, setWaiting] = useState<{
    key: string;
    id: string;
    name: string;
    folder?: string;
    phase?: "checking" | "unreachable";
  }>();
  // Each kept-row pick's turn: a fresh read landing after another pick changes nothing.
  const keptPicks = useRef(0);
  const clearWaiting = () => {
    setWaiting(undefined);
    if (waitingPick?.folder) onCloudFolderWaiting?.(false);
  };
  const waitMachine = waitingPick?.key === pickKey ? shownMachines.find((m) => m.id === waitingPick.id) : undefined;
  if (waitingPick && !waitMachine) setWaiting(undefined);
  // A kept-row pick that found cmux Cloud unreachable ends once a fresh list lands: its machine reads as listed again.
  else if (waitingPick?.phase === "unreachable" && cloudLastSeenAt === undefined) setWaiting(undefined);
  const waiting = waitMachine ? waitingPick : undefined;
  const waitFailed = waitMachine?.stage === "failed";
  const pendingFolder = Boolean(waiting?.folder);
  useEffect(() => {
    onCloudFolderWaiting?.(pendingFolder);
  }, [onCloudFolderWaiting, pendingFolder]);
  // Picked machine is Cloud: its menu never lists another chat's private `~/chats/<chat>`.
  // Over a remote route `local` is the machine the route reaches: its folders are `machineFolders`, never this Mac's `projectChoices`.
  const routeElsewhere = route?.origin === "remote" || route?.origin === "peer";
  const machineOnCloud =
    selectedComputer === "local"
      ? routeOnOwnCloud(route)
      : peerKinds[selectedComputer] === "cloud" ||
        (selectedComputer === initialComputer && summary?.hostKind === "cloud");
  // Same list while it holds the same folders: the summary is remade on every chat change, and the folder menu groups
  // thousands of folders by repository (FolderPopover `groupByRepo`; bench/session-scale-typing.bench.ts).
  const madeFolders = useMemo(
    () =>
      folderChoicesFor({
        computer: selectedComputer,
        summaryPlace,
        sessions,
        savedFolders,
        choices:
          selectedComputer === "local"
            ? routeElsewhere
              ? machineFolders
              : projectChoices
            : ownMachine
              ? machineFolders
              : undefined,
        cloudMachine: machineOnCloud,
      }),
    [
      summaryPlace,
      sessions,
      selectedComputer,
      projectChoices,
      machineFolders,
      ownMachine,
      savedFolders,
      machineOnCloud,
      routeElsewhere,
    ],
  );
  const folders = useSameValue(madeFolders);
  const summaryFolder = summary?.cwd && computerId(summary) === selectedComputer ? summary.cwd : undefined;
  // A chat in its private agent-home folder has no project yet, so the row offers a folder; so does a folderless
  // Cloud chat in its machine's fresh folder (folderlessCloud.ts). Cloud only: an SSH machine's `~/chats/api` is a project.
  const summaryOnCloud =
    summary?.hostKind === "cloud" ||
    (summary?.peer !== undefined && peerKinds[summary.peer] === "cloud") ||
    (selectedComputer === "local" && machineOnCloud);
  const pickedFolder = savedFolderPick
    ? normalizeCwd(savedFolderPick.folder)
    : summaryFolder
      ? normalizeCwd(shownChatFolder(summary, selectedComputer, summaryOnCloud))
      : projectChoices
        ? undefined
        : folders[0]?.id;
  const currentComputer = computers.find((computer) => computer.id === selectedComputer) ?? computers[0];
  const readOnly = started || onProject === undefined;
  const sandboxPicked = runMode?.mode === "sandboxed" && !readOnly;
  const cloudPicked = runMode?.mode === "cloud" && !readOnly;
  const cloudSide =
    cloudPicked ||
    (!sandboxPicked &&
      (machineOnCloud || waiting !== undefined || (selectedComputer !== "local" && currentComputer?.kind === "cloud")));
  // Cloud picked for a chat from this Mac: its folders are still its projects (a Cloud start copies the picked one,
  // cloudRun.ts cloudStartFolder), listed with GitHub repositories (cmux#53226).
  const localOnCloud = cloudPicked && selectedComputer === "local" && !machineOnCloud && !routeElsewhere;
  // Cloud picked on a page of this Mac: the menu lists this Mac's folders whatever machine the chip holds, never empty (cmux#53226).
  const cloudListsThisMac = cloudPicked && !routeElsewhere;
  const madeThisMacFolders = useMemo(
    () =>
      cloudListsThisMac && selectedComputer !== "local"
        ? folderChoicesFor({
            computer: "local",
            summaryPlace,
            sessions,
            savedFolders,
            choices: projectChoices,
            cloudMachine: false,
          })
        : undefined,
    [cloudListsThisMac, selectedComputer, summaryPlace, sessions, savedFolders, projectChoices],
  );
  const thisMacFolders = useSameValue(madeThisMacFolders);
  // Cloud picked on a page routed to another machine that is not the person's own Cloud machine: its folders are
  // the route's machine's (`machineFolders`), which no Cloud row lists, so the menu keeps them; dropping them left
  // "No recent folders" with every folder gone.
  const routeListsFolders = routeElsewhere && !machineOnCloud;
  const menuFolders = cloudListsThisMac
    ? (thisMacFolders ?? folders)
    : cloudSide && !routeListsFolders
      ? NO_LOCATIONS
      : folders;
  const pickedRepo = sourceRepository?.cwd === pickedFolder ? sourceRepository?.name : undefined;
  const currentFolder =
    noProject && !readOnly && !cloudStartOut
      ? undefined
      : cloudSide && !readOnly && !machineOnCloud && !cloudStartOut
        ? // The person's pick (here, or New Tab's last pick, `pickedBefore`) is itself: a folder of this Mac goes
          // to Cloud as that folder (projected or copied), a GitHub checkout too (cmux#55104), never as its GitHub
          // origin's repository (cmux#53226); a GitHub repository picked as one (`pickedRepo`) stays the repository.
          localOnCloud &&
          pickedFolder !== undefined &&
          pickedRepo === undefined &&
          (pickedFolder === pickedHere ||
            pickedFolder === pickedBefore ||
            cloudV2ChipFolder(cloudV2, pickedFolder) !== undefined)
          ? pickedFolder
          : cloudRepositoryPick(
              pickedFolder,
              pickedRepo ?? folders.find((folder) => folder.id === pickedFolder)?.repo?.github,
            )
        : pickedFolder;
  // Cloud v2's machines and their folders come with the machine list, which is read at mount (before Cloud is
  // picked, often before the catalog says Cloud v2 is on) and when the machine menu opens. A draft that turned to
  // Cloud reads it again, so Add project's "Folder on a Cloud machine" lists the machines without that menu.
  const readsV2Folders = cloudV2 && cloudSide && !readOnly && !differentTeam;
  useEffect(() => {
    if (readsV2Folders) void refreshCloudMachines();
  }, [readsV2Folders]);
  const cloudFolders = useMemo(() => {
    if (!cloudSide || readOnly || differentTeam) return [];
    if (!machineOnCloud)
      return [
        ...cloudSourceFolders(sessions, menuComputers, peerKinds),
        // Cloud v2: the folders chats ran in on the person's machines, as the bridge lists them.
        ...(cloudV2
          ? cloudV2MachineFolders(
              cloudMachineRowId,
              projectLabel,
              undefined,
              // The machine's state as the machine list words it (none for one that is up).
              (peer) => menuComputers.find((computer) => computer.id === peer)?.detail,
            )
          : []),
      ];
    // The active Cloud machine also supplies folders directly, before any chat used them.
    const listed = folders.map(({ id }) => ({ cwd: id, peer: selectedComputer }));
    return cloudSourceFolders([...sessions, ...listed], menuComputers, {
      ...peerKinds,
      [selectedComputer]: "cloud",
    });
    // `shownMachines`: the bridge's folders arrive with the machine list.
    // eslint-disable-next-line react-hooks/exhaustive-deps -- the list read is what changes them
  }, [
    cloudSide,
    cloudV2,
    differentTeam,
    folders,
    machineOnCloud,
    menuComputers,
    peerKinds,
    readOnly,
    selectedComputer,
    sessions,
    shownMachines,
  ]);
  // A started chat's picker lists only where it runs, with that machine's warning.
  const currentPickerComputer =
    pickerComputers.find((computer) => computer.id === selectedComputer) ?? pickerComputers[0];
  // The machine the pick waits for, once acpmux lists it ready: its own row, not the account's.
  const arrived =
    waiting && !waitFailed
      ? computers.find(
          (computer) =>
            !computer.cloudMachine &&
            computer.label.toLowerCase() === waiting.name.toLowerCase() &&
            environmentReady(computer),
        )
      : undefined;
  const arrive = useRef<(id: string) => void>(() => undefined);
  const arrivedId = arrived?.id;
  useEffect(() => {
    if (arrivedId) arrive.current(arrivedId);
  }, [arrivedId]);
  // Auto picked (autoWhereModel.ts): the Where chip looks Auto until the daemon says where.
  const autoPicked = runMode?.auto?.picked === true && !readOnly;
  const autoLook = runMode?.auto?.look ?? AUTO_LOOK;
  // The Cloud options chip: a new chat bound for Cloud, picked or by Auto with its Cloud leg (cloudOptions/).
  const cloudOptionsShown = !started && (cloudPicked || (autoPicked && runMode?.auto?.cloud === true));
  const pickCloudOptions = (patch: Partial<CloudOptionsState>) => {
    const switchingTeam = "team" in patch && (patch.team ?? activeTeam?.id) !== environmentTeam?.id;
    if (switchingTeam) {
      setCloudV2MachinePick(undefined);
      onCloudMachinePicked?.(undefined);
      clearWaiting();
      options?.onChange({ ...patch, environment: undefined, snapshot: undefined });
    } else {
      options?.onChange(patch);
    }
  };
  const newChats = started && onNewChat !== undefined;
  // What the folder chip opens (folderlessCloud.ts `folderMenu`): a Cloud chat running on its machine never lists this Mac's folders or Add folder…; a label while its start is out.
  const folderOpens = folderMenu({
    cloudStartOut,
    readOnly,
    newChats,
    onThisMac: selectedComputer === "local" && !routeElsewhere,
    localChoices: projectChoices !== undefined,
    cloudMachine: cloudSide || machineOnCloud || summaryOnCloud,
    cloudListsThisMac,
  });
  const branch = summary?.branch;
  // The folder control names the repository (projectRepos.ts) and, with no branch control, a worktree's branch: "cmux · issue-22273".
  // A folder inside a checkout always adds its path ("cmux · webviews").
  const currentLocation = currentFolder
    ? (folders.find((folder) => folder.id === currentFolder) ?? {
        id: currentFolder,
        label: projectLabel(currentFolder),
      })
    : undefined;
  const currentRepo = currentLocation ? folderRepo(currentLocation) : undefined;
  // A GitHub repository picked for a new Cloud chat (`github:owner/name`) reads `owner/name`.
  const currentGitHub = githubFolderRepo(currentFolder) ?? (currentFolder === pickedFolder ? pickedRepo : undefined);
  // The chip names a GitHub repository standing for a folder of this Mac picked here (its checkout, sent to Cloud).
  const isGitHubCheckoutPick = pickedFolder?.startsWith("/") === true && isGitHubLocation(currentFolder);
  const place = !currentLocation
    ? undefined
    : branch
      ? belowCheckout(currentLocation)
      : isMainCheckout(currentLocation)
        ? undefined
        : worktreeName(currentLocation);
  const currentName = currentGitHub
    ? currentGitHub
    : currentLocation
      ? currentRepo
        ? place && place !== currentRepo.name
          ? `${currentRepo.name} · ${place}`
          : currentRepo.name
        : projectLabel(currentLocation.id)
      : undefined;
  // A started chat's Add folder…: the host's folder panel, then a new chat there.
  const browseNewChat =
    onBrowseFolder && onNewChat
      ? () => {
          const request = ++browseRequest.current;
          setBrowseError(undefined);
          void Promise.resolve()
            .then(() => onBrowseFolder())
            .then((cwd) => {
              if (request === browseRequest.current && cwd) onNewChat(cwd);
            })
            .catch((error: unknown) => {
              if (request !== browseRequest.current) return;
              browseRetry.current = browseNewChat;
              setBrowseError(browseFailureMessage(error));
            });
        }
      : undefined;
  // A new chat's Add folder…: the host's folder panel, then the chat's folder. The panel only answers (deferPick) and the pick
  // commits here, so a folder picked meanwhile wins over its late answer; a refusal or failure shows why beside Retry
  // (retry-prompt-ok: it reopens the chooser, which only the person's click may).
  const browseProject = onBrowseProject
    ? (): Promise<BrowseResult> => {
        const picks = folderPicks.current;
        setBrowseError(undefined);
        return Promise.resolve()
          .then(() => onBrowseProject({ deferPick: true }) ?? undefined)
          .then((cwd) => {
            if (picks === folderPicks.current && typeof cwd === "string" && cwd) pickFolder(cwd);
            return cwd;
          })
          .catch((error: unknown) => {
            if (picks === folderPicks.current) {
              browseRetry.current = () => void browseProject?.();
              setBrowseError(browseFailureMessage(error));
            }
            return undefined;
          });
      }
    : undefined;
  // An account Cloud machine acpmux does not list runs its machine action (resume or open); the chat cannot start until acpmux links it.
  // The pick waits (`waiting`): the control shows the machine as starting and the chat moves once its row is ready: one pick, not three.
  const pickCloudMachine = (id: string, folder?: string, home = false) => {
    const machine = computers.find((computer) => computer.id === id)?.cloudMachine;
    // A Cloud v2 machine is no acpmux peer to wait for: the pick is the next Cloud start's machine (the bridge
    // starts the chat there and wakes it if it sleeps), and Cloud is what is picked. A paused one starts waking now.
    if (machine && !readOnly && cloudV2 && isCloudV2Machine(machine.id)) {
      keptPicks.current += 1;
      if (waitingPick) clearWaiting();
      onCloudMachinePicked?.(undefined);
      const onMachine = cloudV2PickFolder(folder);
      setCloudV2MachinePick({
        id: machine.id,
        name: machine.name,
        ...(onMachine ? { folder: onMachine } : {}),
        // The machine's home: the chip names it, and this Mac's folder stays here.
        ...(home ? { home: true as const } : {}),
      });
      if (machine.stage === "paused") onCloudMachine(machine);
      // Always asked: the machine list's pick has just asked for Persistent (EnvironmentPicker `persistent`).
      runMode?.onMode("cloud");
      return true;
    }
    const run = (picked: CloudMachine) => {
      onCloudMachinePicked?.(picked);
      // Folders are the machine's: drop this machine's at once, not when (or if) it arrives (cmux#34527).
      if (extraFolders?.draft) extraFolders.onChange(undefined);
      onCloudMachine(picked);
      setWaiting({ key: pickKey, id: picked.id, name: picked.name, folder });
      if (folder) onCloudFolderWaiting?.(true);
    };
    keptPicks.current += 1;
    // A row kept from the last launch (cloudMachines.ts lastSeenAt) never acts: the control reads Checking cmux Cloud… during one fresh read,
    // then the machine starts as listed; still unreachable says so (picking again retries); gone ends the wait.
    if (machine && !readOnly) {
      if (!cloudMachines && currentCloudLastSeenAt() !== undefined) {
        const turn = keptPicks.current;
        setWaiting({ key: pickKey, id: machine.id, name: machine.name, folder, phase: "checking" });
        void freshCloudMachine(machine).then((fresh) => {
          if (turn !== keptPicks.current) return;
          if (fresh.state === "fresh") run(fresh.machine);
          else if (fresh.state === "unreachable")
            setWaiting({
              key: pickKey,
              id: machine.id,
              name: machine.name,
              folder,
              phase: "unreachable",
            });
          else setWaiting(undefined);
        });
      } else run(machine);
    }
    return machine !== undefined;
  };
  // A Cloud machine is Cloud's own pick: choosing one keeps Cloud; Cloud picked beside it is no conflict.
  const isCloudComputer = (id: string) =>
    peerKinds[id] === "cloud" || menuComputers.some((computer) => computer.id === id && computer.kind === "cloud");
  const pickComputer = (id: string) => {
    if (!readOnly && id !== selectedComputer) {
      // Another machine (Cloud too): a folder panel's answer or failure for the last one no longer applies.
      folderPicks.current += 1;
      setBrowseError(undefined);
    }
    if (pickCloudMachine(id)) return;
    setCloudV2MachinePick(undefined);
    onCloudMachinePicked?.(undefined);
    if (waiting) clearWaiting();
    if (!readOnly && id !== selectedComputer) {
      // Folders are the machine's: another machine starts with none.
      if (extraFolders?.draft && extraFolders.draft.machine !== id) extraFolders.onChange(undefined);
      setSelectedComputer(id);
      const folder = availableFolders(summary, sessions, id)[0]?.id;
      if (folder) onProject?.(folder, id === "local" ? undefined : id);
      else onComputer?.(id);
    }
  };
  const pickCloudFolder = ({ id, peer, home }: CloudFolder) => {
    folderPicks.current += 1;
    setBrowseError(undefined);
    if (pickCloudMachine(peer, id, home === true)) return;
    clearWaiting();
    onCloudMachinePicked?.(undefined);
    if (extraFolders?.draft) extraFolders.onChange(undefined);
    setSelectedComputer(peer);
    onProject?.(id, peer === "local" ? undefined : peer);
  };
  arrive.current = (id) => {
    if (waiting?.folder) {
      pickCloudFolder({
        id: waiting.folder,
        peer: id,
        machine: waiting.name,
        label: waiting.folder,
      });
    } else {
      clearWaiting();
      pickComputer(id);
    }
  };
  // The machine control's name: the machine a Cloud pick waits for, as starting, else the current one.
  const waitingName = waiting
    ? `${waiting.name} · ${t(
        waiting.phase === "checking"
          ? "composer.envCloudChecking"
          : waiting.phase === "unreachable"
            ? "composer.envCloudUnreachableShort"
            : waitFailed
              ? "switch.failedShort"
              : "composer.envStarting",
      )}`
    : undefined;
  // A started chat's picker lists only where it runs and its move (EnvironmentPicker `offload`).
  const offload: OffloadKind | undefined = started && environments && onOffload ? offloads[0] : undefined;
  // Its Move to… targets, beside or instead of that one move.
  const moving = started && environments && onMoveTo && moveTargets && moveTargets.length > 0 ? moveTargets : undefined;
  const moves = offload !== undefined || moving !== undefined;
  // A first computer stays discoverable, even from a started local chat (#27083): with only this Mac listed, the picker keeps its connect actions.
  const onboardingConnect = !computers.some((computer) => computer.id !== "local") ? onConnect : undefined;
  const computerDisabled = readOnly && !moves && (started || !onConnect) && !onboardingConnect;
  // The computer control is the environment picker where the surface asks.
  const environmentsShown = environments && !computerDisabled;
  const savedRows = environmentsShown && !readOnly ? saved : undefined;
  // A picked saved environment that is only a folder shows as that folder on This Mac.
  const savedPick = savedRows?.environments.find(
    (environment) => environment.id === savedRows.current && !savedEnvironmentIsFolder(environment),
  );
  // A folder pick is always the folder (the page's project, which Cloud sends and recent projects record), then any saved environment that is only that folder.
  // A new chat on this Mac (not Cloud, Sandboxed, another machine or a saved environment).
  const gitHubHere = () =>
    !started &&
    !readOnly &&
    runMode?.mode !== "cloud" &&
    runMode?.mode !== "sandboxed" &&
    currentComputer?.kind === "local" &&
    !savedPick &&
    waitingName === undefined;
  const chooseNoFolder =
    onNoProject &&
    (() => {
      folderPicks.current += 1;
      setPickedHere(undefined);
      setBrowseError(undefined);
      if (waiting) clearWaiting();
      onNoProject();
    });
  const pickFolder = (cwd: string) => {
    folderPicks.current += 1;
    // A folder of this Mac (or a repository) replaces a folder picked on a Cloud v2 machine; the machine stays.
    if (v2Pick?.folder || v2Pick?.home) setCloudV2MachinePick({ id: v2Pick.id, name: v2Pick.name });
    setPickedHere(normalizeCwd(cwd));
    setBrowseError(undefined);
    if (waiting) clearWaiting();
    onCloudMachinePicked?.(undefined);
    const repo = githubFolderRepo(cwd);
    // A GitHub repository picked with This Mac runs here: this Mac's checkout (cloned first if none) in a new worktree.
    if (repo && onGitHubHere && gitHubHere()) {
      const name = repo.toLowerCase();
      // The repository's main checkout first (the host makes worktrees of the main one).
      const candidates = [
        ...new Set(
          folders
            .filter((folder) => folder.repo?.github?.toLowerCase() === name)
            .flatMap((folder) => [folder.repo!.root, folder.id])
            .filter((path) => path.startsWith("/")),
        ),
      ];
      onGitHubHere(repo, candidates);
      return;
    }
    // Elsewhere (another machine) a GitHub repository or Git URL runs on Cloud: the pick moves the new chat there.
    const cloned = Boolean(repo) || isGitURLFolder(cwd);
    if (cloned && runMode && runMode.mode !== "cloud" && !started && !readOnly) runMode.onMode("cloud");
    // One of this Mac's folders listed with Cloud picked while the chip held a machine: the chat is this Mac's.
    if (cloudListsThisMac && selectedComputer !== "local" && !cloned) setSelectedComputer("local");
    onProject?.(cwd);
    if (!repo && !routeElsewhere && (selectedComputer === "local" || cloudListsThisMac)) onFolderPicked?.(cwd);
    const environment = savedRows && savedFolders.find((candidate) => normalizeCwd(candidate.folder) === cwd);
    if (environment) savedRows.onPick(environment.id);
  };
  // What the environment control names: the row the list checks, so this Mac reads "This Mac" (own name in the tooltip row), others their name.
  const placeName =
    waitingName ??
    (savedPick ? savedEnvironmentLabel(savedPick) : undefined) ??
    (currentComputer?.kind === "local" ? t("composer.thisMac") : currentComputer?.label) ??
    t(CONTEXT_LABELS.chooseComputer);
  const pickEnvironment = (id: string) => {
    if (pickCloudMachine(id)) return;
    if (savedRows?.current !== undefined) savedRows.onClear();
    pickComputer(id);
  };
  const folderShown = !savedPick && !(readOnly && !newChats && !currentFolder);
  // The new chat's extra folders on the picked machine (never the chat's own folder).
  // Cloud or Sandboxed starts carry none (cmux#34403), so those modes offer no Add another folder… or +N.
  const extraShown =
    extraFolders && !readOnly && !cloudSide && !sandboxPicked
      ? draftFolders(extraFolders.draft, selectedComputer)
      : undefined;
  const extra: ExtraFolderRows | undefined =
    extraFolders && extraShown
      ? {
          folders: extraShown,
          onAdd: (path) => {
            const next = addExtraFolder(extraShown, path, currentFolder);
            if (next !== extraShown) extraFolders.onChange({ machine: selectedComputer, folders: next });
          },
          onRemove: (path) => {
            const next = removeExtraFolder(extraShown, path);
            if (next !== extraShown)
              extraFolders.onChange(next.length > 0 ? { machine: selectedComputer, folders: next } : undefined);
          },
        }
      : undefined;
  // The folder control says how many more folders the chat sees: "cmux +2".
  const extraCount = extraShown && extraShown.length > 0 ? ` +${extraShown.length}` : "";
  // A started chat (or one that cannot change) keeps the one combined control.
  const layout: StripLayout = readOnly || moves ? "combined" : stripLayout;
  // A started chat on a Cloud machine: the chip's popover opens on its machine card and carries the machine's dot (MachineCard.tsx).
  const machineCardShown = started && environmentsShown && layout === "combined" && !waiting && !savedPick;
  const { card: machineCardRows, dot: machineDot } = useMachineCard(currentPickerComputer, Boolean(machineCardShown));
  // The machine chip's live dot stays filled while the link comes up or back on its own, for the shared bound
  // (ui/lasting.ts CONNECTION_QUIET_MS, schemas/notice-timing): a blip draws no ring or "Not connected"
  // (Leo, 2026-11-14: "i also want all our connectivity stuff
  // to shut up and load faster"; 2026-11-16: "obviously if it isn't interactive im not connected").
  // A refused sign-in, a needed update, or a sleeping Cloud machine show at once. The `peerLinks` link word comes first:
  // a daemon folds authFailed, updateRequired and paused into the older `state` "offline" (acpmux protocol/peer_state.rs MachineLink::folded).
  const computerState = (currentComputer ? peerLinks[currentComputer.id]?.link : undefined) ?? currentComputer?.state;
  const computerDipping =
    currentComputer !== undefined &&
    !environmentReady(currentComputer) &&
    computerState !== "authFailed" &&
    computerState !== "updateRequired" &&
    computerState !== "paused" &&
    computerState !== "resuming";
  const computerDipSaid = useConnectionQuiet(computerDipping);
  // After the last hook: nothing to show yet draws the bare strip.
  if (!currentComputer && !currentFolder && !projectChoices) return <div className="acpmux-composer-strip" />;
  // Shared by every environment control: the list, the pick, setup and Cloud's run mode.
  const pickerProps = {
    ...(unavailableGroup ? { unavailableGroup } : {}),
    ...(unavailableExpanded ? { unavailableExpanded } : {}),
    environments: pickerComputers,
    current: selectedComputer,
    onPick: pickEnvironment,
    ...((!started || onboardingConnect) && onConnect ? { onConnect } : {}),
    // A fresh home may lack a Cloud list reply: EnvironmentPicker offers Sign in only once the app said signed out.
    cloudSignedIn,
    ...(cloudLastSeenAt !== undefined ? { cloudLastSeenAt } : {}),
    ...(savedRows ? { saved: savedRows } : {}),
    ...(onRefreshMachines ? { onOpen: onRefreshMachines } : {}),
    ...(runMode && !readOnly
      ? {
          runMode: {
            ...runMode,
            onMode: (mode: Parameters<typeof runMode.onMode>[0]) => {
              if (mode !== runMode.mode) {
                folderPicks.current += 1;
                if (waiting) clearWaiting();
              }
              // Cloud or Sandboxed picked while another of the person's machines is the pick: that route would take the Send (App `onOtherMachinePage`), so go back to this Mac first.
              if (
                (mode === "cloud" || mode === "sandboxed") &&
                selectedComputer !== "local" &&
                selectedComputer !== initialComputer &&
                !isCloudComputer(selectedComputer)
              ) {
                pickComputer("local");
              }
              runMode.onMode(mode);
            },
          },
        }
      : {}),
    closeOnTrustAsk,
    ...(environmentFace ? { faceStyle: environmentFace } : {}),
  };
  // Where it runs: Cloud (person's machine, a new one, or one from Machines…), Sandboxed, another machine (own, SSH), or this Mac.
  // Each machine sits under where it runs, so the Where chip never contradicts its neighbor.
  const pickedOff = selectedComputer !== "local" && !savedPick;
  // A page whose own route reaches its Cloud machine (Cmd+D beside a Cloud chat, a new tab in its workspace) starts there: Cloud, never This Mac (cmux#47677).
  const pageOnCloud = selectedComputer === "local" && !savedPick && machineOnCloud;
  // What the folder chip says (folderlessCloud.ts): Cloud with no folder is No folder, a valid start in a fresh machine folder, never Choose folder.
  const folderState = folderChipState({
    folder: currentFolder,
    newProject,
    noProject,
    cloud: !sandboxPicked && (cloudSide || summary?.hostKind === "cloud"),
  });
  // A started Cloud chat in its machine's fresh folder names it, never No folder.
  const startedCloudFolder = startedCloudFolderName(summaryFolder, {
    cloud: summaryOnCloud,
    started,
  });
  const folderValue =
    (cloudPicked && v2Pick?.home
      ? CLOUD_V2_MACHINE_HOME
      : cloudPicked && v2Pick?.folder
        ? projectLabel(v2Pick.folder)
        : startedCloudFolder !== undefined && folderState === "cloudFresh"
          ? startedCloudFolder
          : folderState === "folder" && currentName
            ? currentName
            : folderState === "folder" && currentFolder
              ? projectLabel(currentFolder)
              : t(FOLDER_CHIP_LABELS[folderState])) + extraCount;
  const folderDetail =
    folderState === "cloudFresh" && startedCloudFolder === undefined ? t(FOLDERLESS_CLOUD_LABELS.detail) : undefined;
  // A saved environment on this Mac is This Mac's; on an SSH machine, Other devices'.
  const offMac = !cloudSide && !sandboxPicked && (pickedOff || (savedPick !== undefined && savedPick.kind !== "local"));
  const whereName = autoPicked
    ? t("composer.auto")
    : sandboxPicked
      ? t("composer.sandboxed")
      : cloudSide
        ? t("composer.cloud")
        : offMac
          ? t("composer.otherDevices")
          : t("composer.thisMac");
  // The Where control's accessible name and tooltip also name the machine, which a narrow strip shows only as an icon.
  const wherePlace =
    (offMac || savedPick !== undefined || (cloudSide && !cloudPicked && !pageOnCloud)) && placeName
      ? `${whereName} · ${placeName}`
      : whereName;
  const whereIcon = autoPicked ? (
    <AutoIcon look={autoLook} />
  ) : sandboxPicked || cloudSide ? (
    <EnvironmentIcon kind="cloud" />
  ) : offMac ? (
    <DevicesIcon />
  ) : (
    <EnvironmentIcon kind="local" />
  );
  // Cloud is one pick; Send reuses the person's machine or makes one (cmux-tui cloud.startChat), progress in the chat (CloudStartView).
  // Leo, 2026-11-04: "after you pick Cloud, like,
  // you shouldn't be seeing the new machine situation. Like, we can just get rid of that".
  // A Cloud machine picked by name (Other devices, Machines…) is named on Where's face.
  const cloudMachinePicked = cloudSide && !cloudPicked && !sandboxPicked;
  // The user, 2026-11-24: the strip is three pickers, "folder, (local, cloud or autocloud or machine),
  // environment". A specific machine is Where's pick (Other devices holds Cloud machines too), named on its face: no third machine chip in `where-machine` layouts.
  const machinePicked = offMac || savedPick !== undefined || (cloudMachinePicked && !pageOnCloud);
  const runToggle = environmentsShown && layout === "cloud-toggle";
  // The machine and Cloud chips' face: a server, the machine's name and live dot (Codex desktop's machine chip).
  // This Mac shows its own name; Cloud with no machine says Cloud (Send reuses or makes one; Leo, 2026-11-04).
  const localMachine = currentComputer?.kind === "local" && !savedPick && !waiting;
  const machineValue =
    cloudPicked && v2Pick
      ? v2Pick.name
      : cloudPicked && cloudWorksOn
        ? cloudWorksOn
        : cloudPicked || sandboxPicked
          ? t(cloudPicked ? "composer.cloud" : "composer.newMachine")
          : layout === "where-machine" && localMachine
            ? t(CONTEXT_LABELS.chooseMachine)
            : localMachine
              ? (ownName ?? t("composer.thisMac"))
              : placeName;
  const machineLive =
    cloudPicked || sandboxPicked || savedPick || waiting || (layout === "where-machine" && localMachine)
      ? undefined
      : currentComputer
        ? environmentPickable(currentComputer) || (computerDipping && !computerDipSaid)
        : undefined;
  // A sleeping Cloud machine (withCloudSleep): paused is the quiet ring, resuming a spinner.
  const machineSleep =
    machineLive === false && (currentComputer?.state === "paused" || currentComputer?.state === "resuming")
      ? currentComputer.state
      : undefined;
  const machineFace =
    waiting && waitingName && !cloudPicked ? (
      <LocationFace icon={<ServerIcon />} value={waitingName} chevron />
    ) : (
      <LocationFace
        icon={
          cloudPicked && cloudWorksOn ? (
            <EnvironmentIcon kind="local" />
          ) : layout === "cloud-toggle" ? (
            <EnvironmentIcon
              kind={cloudPicked ? "cloud" : (currentComputer?.kind ?? "local")}
              name={currentComputer?.label}
            />
          ) : (
            <ServerIcon />
          )
        }
        value={machineValue}
        chevron
        {...(machineLive !== undefined ? { live: machineLive } : {})}
        {...(machineSleep ? { sleep: machineSleep } : {})}
        {...(machineLive === false && !machineSleep ? { liveWords: t("composer.envNotConnected") } : {})}
      />
    );
  // The one combined control's face (a started chat, and the `combined` arm).
  const combinedFace =
    waiting && waitingName ? (
      <LocationFace icon={<EnvironmentIcon kind="cloud" name={waiting.name} />} value={waitingName} chevron />
    ) : (
      <LocationFace
        icon={
          <EnvironmentIcon
            kind={savedPick?.kind ?? currentComputer?.kind ?? "local"}
            name={savedPick ? undefined : currentComputer?.label}
          />
        }
        value={placeName}
        chevron
        {...(machineDot ? { live: machineDot.live, liveWords: machineDot.words } : {})}
        {...(machineDot?.sleep ? { sleep: machineDot.sleep } : {})}
      />
    );
  return (
    <div className="acpmux-composer-strip">
      <div className="acpmux-composer-context" data-readonly={readOnly ? "true" : undefined}>
        <div className="acpmux-location-leading">
          {!folderShown ? null : folderOpens.kind === "localFolders" || folderOpens.kind === "cloudSources" ? (
            <FolderPopover
              key={folderOpens.kind}
              label={t(CONTEXT_LABELS.folder)}
              menu="Location"
              face={
                <LocationFace
                  icon={
                    // GitHub's mark only for a repository picked as one (FolderPopover isGitHubLocation); a folder of this Mac that Cloud starts as its repository stays a folder (cmux#53226).
                    isGitHubLocation(currentFolder) && !isGitHubCheckoutPick ? (
                      <GitHubMark chip />
                    ) : isGitHubCheckoutPick ? (
                      <FolderIcon />
                    ) : currentLocation ? (
                      <ProjectBadge
                        project={{
                          cwd: currentLocation.id,
                          label: currentName ?? currentLocation.label,
                          ...(currentLocation.repo ? { repo: currentLocation.repo } : {}),
                        }}
                      />
                    ) : (
                      <FolderIcon />
                    )
                  }
                  // No folder is a settled choice, drawn like a picked folder: the chat starts in its own private folder
                  // (Leo, 2026-11-09: "this no folder selected should be, like,
                  // good as well"). Never a dimmed "Choose folder" (folderlessCloud.ts FOLDER_CHIP_LABELS, emptyFolderLabel).
                  value={folderValue}
                  chevron
                  middle={currentFolder !== undefined && !newProject}
                  state={folderState}
                  {...(folderDetail ? { detail: folderDetail } : {})}
                />
              }
              folders={menuFolders}
              // Another machine's folders (its own menu or a route to it) need no icon from this Mac.
              remote={!cloudListsThisMac && (selectedComputer !== "local" || routeElsewhere)}
              current={currentFolder}
              currentPeer={cloudSide ? selectedComputer : undefined}
              onPick={pickFolder}
              onBrowse={folderOpens.addFolder ? browseProject : undefined}
              onNoProject={chooseNoFolder}
              newProject={newProject}
              cloningRepository={cloningRepository}
              {...(pendingRepository ? { pendingRepository } : {})}
              macPaths={cloudSide && cloudListsThisMac}
              onNewWorktree={
                !cloudSide && currentFolder && onNewWorktree ? () => onNewWorktree(currentFolder) : undefined
              }
              {...(extra ? { extra } : {})}
              sources={
                cloudSide
                  ? {
                      github,
                      cloudFolders,
                      environments:
                        cloudOptionsShown && composerSettings.cloudEnvironments && options && environmentTeam
                          ? {
                              team: environmentTeam.id,
                              teams,
                              current:
                                !options.value.team || options.value.team === environmentTeam.id
                                  ? (options.value.environment ?? AUTO_ENVIRONMENT)
                                  : AUTO_ENVIRONMENT,
                              onPick: (environment) => options.onChange({ team: environmentTeam.id, environment }),
                              onPickTeam: (id) => pickCloudOptions({ team: id }),
                            }
                          : undefined,
                      onCloudFolder: pickCloudFolder,
                      onEmpty: chooseNoFolder,
                    }
                  : {
                      github: sandboxPicked ? undefined : github,
                      onClone: sandboxPicked ? undefined : onCloneRepository,
                      onEmpty: onNewProject,
                    }
              }
            />
          ) : (
            <LocationPicker
              label={t(CONTEXT_LABELS.folder)}
              menu="Location"
              value={folderValue}
              options={folders}
              selected={currentFolder}
              disabled={folderOpens.kind === "label"}
              // A GitHub repository keeps its logo while its Cloud start is out (cmux#53226).
              icon={currentGitHub ? <GitHubGlyph /> : <FolderIcon />}
              middle={currentFolder !== undefined}
              allowPath
              {...(extra ? { extra } : {})}
              onBrowse={folderOpens.addFolder ? browseNewChat : undefined}
              extras={
                newChats && currentFolder
                  ? [
                      {
                        id: "newChatHere",
                        label: t(CONTEXT_LABELS.newChatHere),
                        onSelect: () => {
                          browseRequest.current += 1;
                          onNewChat?.(currentFolder);
                        },
                      },
                    ]
                  : // A new chat on its own Cloud or SSH machine: New Worktree as on this Mac, made there beside its repository (cmuxterm-hq#7856).
                    !readOnly && currentFolder && onNewWorktree && selectedComputer === initialComputer
                    ? [
                        {
                          id: "newWorktree",
                          label: t("worktree.new"),
                          onSelect: () => {
                            browseRequest.current += 1;
                            onNewWorktree(currentFolder);
                          },
                        },
                      ]
                    : undefined
              }
              onPick={(cwd) => {
                if (newChats) {
                  browseRequest.current += 1;
                  onNewChat?.(cwd);
                } else if (!readOnly)
                  onProject?.(cwd, selectedComputer === "local" || ownMachine ? undefined : selectedComputer);
              }}
            />
          )}
          {newProject && newProjectName}
          {environmentsShown ? (
            layout === "combined" ? (
              <EnvironmentPicker
                {...pickerProps}
                label={t("composer.computer")}
                menu="Computer"
                value={
                  autoPicked
                    ? t("composer.auto")
                    : sandboxPicked || cloudPicked
                      ? t(sandboxPicked ? "composer.sandboxed" : "composer.cloud")
                      : placeName
                }
                face={
                  // Sandboxed (hq#3367) or Cloud picked: the control names it where the machine was.
                  autoPicked ? (
                    <LocationFace icon={<AutoIcon look={autoLook} />} value={t("composer.auto")} chevron />
                  ) : sandboxPicked || cloudPicked ? (
                    <LocationFace
                      icon={<EnvironmentIcon kind="cloud" />}
                      value={t(sandboxPicked ? "composer.sandboxed" : "composer.cloud")}
                      chevron
                    />
                  ) : (
                    combinedFace
                  )
                }
                environments={moves && currentPickerComputer ? [currentPickerComputer] : pickerComputers}
                // A new chat that can still choose its machine: Other devices after Cloud (Austin, 2026-11-12).
                otherDevices={!readOnly && !moves}
                {...(offload && onOffload ? { offload, onOffload } : {})}
                {...(offload && offloadReasons?.[offload] ? { offloadReason: offloadReasons[offload] } : {})}
                {...(moving && onMoveTo ? { moveTargets: moving, onMoveTo } : {})}
                {...(machineCardRows ? { card: machineCardRows } : {})}
              />
            ) : layout === "cloud-toggle" ? (
              <EnvironmentPicker
                {...pickerProps}
                label={t("composer.computer")}
                menu="Computer"
                value={machineValue}
                face={machineFace}
                rows="machines"
                includeLocal
              />
            ) : (
              <>
                <EnvironmentPicker
                  {...pickerProps}
                  label={t("composer.computer")}
                  menu="Computer"
                  value={wherePlace}
                  face={
                    machinePicked && placeName ? (
                      machineFace
                    ) : (
                      <LocationFace icon={whereIcon} value={whereName} chevron />
                    )
                  }
                  rows="where"
                  // Other devices lists the person's own machines, Cloud included: a pick there is where the chat runs.
                  otherDevices
                  cloudDevices
                />
              </>
            )
          ) : (
            <LocationPicker
              label={t(CONTEXT_LABELS.computer)}
              menu="Computer"
              kind="computer"
              icon={
                <ComputerIcon
                  name={waiting?.name ?? (currentComputer?.kind === "local" ? undefined : currentComputer?.label)}
                  peer={!waiting && currentComputer?.kind === "ssh" ? currentComputer.id : undefined}
                />
              }
              value={waitingName ?? currentComputer?.label ?? t(CONTEXT_LABELS.chooseComputer)}
              options={menuComputers}
              selected={selectedComputer}
              disabled={computerDisabled}
              {...(onRefreshMachines ? { onOpen: onRefreshMachines } : {})}
              extras={withoutCloudExtras(
                cloudOn,
                onboardingConnect
                  ? [
                      {
                        id: "addMachine",
                        label: t(CONTEXT_LABELS.addComputer),
                        onSelect: () => onboardingConnect?.("addMachine"),
                      },
                      ...(cloudSignedIn === false
                        ? [
                            {
                              id: "cloudSignIn",
                              label: t("composer.cloudSignIn"),
                              onSelect: () => onboardingConnect?.("cloudSignIn"),
                            },
                          ]
                        : []),
                      {
                        id: "cloud",
                        label: t(CONTEXT_LABELS.newCloudMachine),
                        // What one gives, as the environment picker's row says it.
                        detail: t("composer.newCloudMachineDetail"),
                        onSelect: () => onboardingConnect?.(cloudSignedIn === true ? "cloud" : "cloudSignIn"),
                      },
                    ]
                  : !started && onConnect && !connectOnlyWhenEmpty
                    ? [
                        ...(cloudSignedIn === false
                          ? [
                              {
                                id: "cloudSignIn",
                                label: t("composer.cloudSignIn"),
                                onSelect: () => onConnect("cloudSignIn"),
                              },
                            ]
                          : []),
                        {
                          id: "ssh",
                          label: t(CONTEXT_LABELS.connectSSH),
                          onSelect: () => onConnect("ssh"),
                        },
                        {
                          id: "cloud",
                          label: t(CONTEXT_LABELS.newCloudMachine),
                          detail: t("composer.newCloudMachineDetail"),
                          // Signed out (or not yet known), New Cloud Machine signs in first (cloudGate.ts).
                          onSelect: () => onConnect(cloudSignedIn === true ? "cloud" : "cloudSignIn"),
                        },
                      ]
                    : undefined,
              )}
              closeOnTrustAsk={closeOnTrustAsk}
              onPick={pickComputer}
            />
          )}
          {started && placeControl}
          {/* Whenever Cloud is picked: never waiting on the account read (cloudSignedIn is unknown until the app's list
              answers, and again after a team change or a refused read, which hid this button at random:
              https://github.com/manaflow-ai/cmux/issues/76080). A send signs in first when it must. */}
          {cloudOptionsShown && runMode?.cloudOptions && (
            // This Mac's folder or GitHub repo going to Cloud: the Environment variables popover shows and matches it.
            <CloudOptionsMenu
              {...runMode.cloudOptions}
              onChange={pickCloudOptions}
              cwd={localOnCloud ? pickedFolder : undefined}
              repo={currentGitHub}
            />
          )}
        </div>
        {/* retry-prompt-ok: BrowseFailure's Retry opens the folder chooser again (BrowseFailure.tsx). */}
        {browseError && browseRetry.current && (
          <BrowseFailure
            error={browseError}
            onRetry={browseRetry.current}
            onDismiss={() => setBrowseError(undefined)}
          />
        )}
        {runToggle && (
          <EnvironmentPicker
            {...pickerProps}
            label={t("composer.whereRun")}
            menu="Run"
            value={whereName}
            face={<LocationFace icon={whereIcon} value={whereName} chevron={false} />}
            faceStyle="icon"
            rows="run"
            {...(runDetails ? { runDetails } : {})}
            digits={false}
            setupMenu={false}
          />
        )}
        {branch && !branchBelow && <BranchPicker branch={branch} />}
      </div>
    </div>
  );
}

/// The branch picker a host draws in the composer's bottom row (`branchBelow`), which stays put as the draft grows.
export function ComposerBranch({ branch }: { branch: string }) {
  return (
    <span className="acpmux-composer-branch">
      <BranchPicker branch={branch} />
    </span>
  );
}

function BranchPicker({ branch }: { branch: string }) {
  const { control, anchor, open, setOpen, side, flip } = useLocationPopover();
  return (
    <span ref={control} className="acpmux-location-picker" data-kind="branch">
      <Menu open={open} onOpenChange={setOpen}>
        <MenuButton className="acpmux-location-button ui-ghost ui-ghost-sm" label={t("changes.scope.branch")}>
          <LocationFace icon={<BranchIcon />} value={branch} chevron />
        </MenuButton>
        <MenuPopup side={side} flip={flip} anchor={anchor} className="acpmux-menu acpmux-location-menu" align="end">
          <MenuRadioGroup value={branch} onValueChange={() => undefined}>
            <MenuRadioItem value={branch} disabled className="acpmux-menu-item">
              <span className="acpmux-menu-text">
                <span className="acpmux-menu-label">{branch}</span>
              </span>
            </MenuRadioItem>
          </MenuRadioGroup>
        </MenuPopup>
      </Menu>
    </span>
  );
}

/// The shared ChatGPT/Claude branch glyph (BranchGlyph.tsx).
function BranchIcon() {
  return <BranchGlyph className="acpmux-icon acpmux-location-icon ui-ghost-icon" size={14} />;
}

/// The machine a chat runs on: its peer (SSH or Cloud machine), else its Cloud host, else the page's own acpmux (chatMachine.ts, as in Session Info).
const computerId = (summary?: Summary): string => chatComputerId(summary);

function availableComputers(
  summary: Summary | undefined,
  sessions: readonly Session[],
  peers: string[],
  peerKinds: Record<string, "ssh" | "cloud">,
  localName: string | undefined,
  peerConnected: Record<string, boolean>,
  peerStates: Record<string, string>,
  peerResources: Record<string, MachineResources>,
  peerLinks: Record<string, PeerLinkDetail>,
  peerGroups: Record<string, PeerGroup>,
): Computer[] {
  const localLabel =
    localName || (summary?.hostKind === "local" && summary.host ? summary.host : t(CONTEXT_LABELS.local));
  const computers: Computer[] = [{ id: "local", label: localLabel, kind: "local" }];
  const current = summary ? [summary] : [];
  for (const machine of knownMachines(peers, sessions, peerKinds, current, peerConnected, peerStates)) {
    const detail = t(machine.kind === "ssh" ? "composer.envSSH" : CONTEXT_LABELS.cloud);
    const link = peerLinks[machine.id];
    const downSince = link && link.link !== "connected" ? link.since : undefined;
    computers.push({
      ...machine,
      detail,
      ...(peerResources[machine.id] ? { resources: peerResources[machine.id] } : {}),
      ...(downSince !== undefined ? { downSince } : {}),
      ...(peerGroups[machine.id] ? { group: peerGroups[machine.id] } : {}),
    });
  }
  return computers;
}

function formatFreeMemory(gb: number): string {
  return Number.isInteger(gb) ? String(gb) : gb.toFixed(1);
}

/// The folders the chip's menu lists for `computer`, merged by `chatFolderChoices` from its sessions' folders (plus this Mac's saved folder environments) and the host's `choices`.
function folderChoicesFor({
  computer,
  summaryPlace,
  sessions,
  savedFolders,
  choices,
  cloudMachine,
}: {
  computer: string;
  summaryPlace: Summary | undefined;
  sessions: readonly Session[];
  savedFolders: readonly { folder?: string | undefined }[];
  choices: readonly Project[] | undefined;
  cloudMachine: boolean;
}): Location[] {
  const known = availableFolders(summaryPlace, sessions, computer);
  if (computer === "local") {
    const seen = new Set(known.map((folder) => folder.id));
    for (const environment of savedFolders) {
      const id = normalizeCwd(environment.folder);
      if (!id || seen.has(id)) continue;
      seen.add(id);
      known.push({ id, label: projectLabel(id), detail: id });
    }
  }
  const listed = choices?.map((project): Location => ({
    id: normalizeCwd(project.cwd)!,
    label: project.label,
    detail: project.cwd,
    ...(project.repo ? { repo: project.repo } : {}),
  }));
  return chatFolderChoices({ known, listed, cloudMachine });
}

function availableFolders(summary: Summary | undefined, sessions: readonly Session[], computer: string): Location[] {
  const seen = new Set<string>();
  const folders: Location[] = [];
  const add = (cwd?: string) => {
    const id = normalizeCwd(cwd);
    // A private agent-home folder is never offered by its id.
    if (!id || seen.has(id) || isAgentHome(id)) return;
    seen.add(id);
    folders.push({ id, label: projectLabel(id), detail: id });
  };
  if (summary && computerId(summary) === computer) add(summary.cwd);
  for (const session of sessions) {
    const sessionComputer = session.peer ?? (session.hostKind === "cloud" ? session.host : "local");
    // Only person-picked folders: agent and Chief chats name their own (cmux#53226).
    if (sessionComputer === computer && startedByPerson(session)) add(session.cwd);
  }
  return folders;
}

/// Whether two summaries place their chat the same (`placeFields`).
function samePlace(left: Summary | undefined, right: Summary | undefined): boolean {
  if (left === right) return true;
  if (!left || !right) return false;
  return placeFields(left).every((field, index) => field === placeFields(right)[index]);
}

function normalizeCwd(cwd?: string): string | undefined {
  if (!cwd) return undefined;
  const normalized = cwd.replace(/\/+$/, "");
  return normalized || (cwd.startsWith("/") ? "/" : cwd);
}

/// What every location control shows: optional icon, name (ellipsized, never wrapped), and a chevron on menu controls. A folder name (`middle`) is cut in the middle so its end survives: "atl…web" (design panel).
export function LocationFace({
  icon,
  value,
  chevron,
  middle = false,
  live,
  sleep,
  liveWords,
  state,
  detail,
}: {
  icon?: React.ReactNode;
  value: string;
  chevron: boolean;
  middle?: boolean;
  /// A machine's live dot: filled when a chat can start there, a ring when not.
  live?: boolean;
  /// Marks a non-live machine whose Cloud machine sleeps: paused keeps the ring and says Paused; resuming shows a spinner and says Resuming (never a pulsing dot).
  sleep?: "paused" | "resuming";
  /// Screen-reader words for the live dot instead of Connected / Paused (Awake / Asleep on the machine card). A ring neither live nor asleep says only what the caller passes: the machine chip passes Not connected after its hold (computerDipSaid).
  liveWords?: string;
  /// The folder chip's state (folderlessCloud.ts), for tests.
  state?: FolderChipState;
  /// One line on what the state means (e.g. a folderless Cloud chat's fresh folder): accessible description and tooltip, never strip narration.
  detail?: string;
}) {
  const [head, tail] = middle ? splitForMiddleTruncation(value) : [value, ""];
  return (
    <>
      {icon}
      {tail ? (
        <span className="acpmux-location-label" data-middle="">
          <span className="acpmux-location-head">{head}</span>
          <span className="acpmux-location-tail">{tail}</span>
        </span>
      ) : (
        <span
          className="acpmux-location-label"
          data-folder-state={state}
          // tooltip-allow: the folderless Cloud chip's line on where the chat starts.
          title={detail}
          aria-description={detail}
        >
          {value}
        </span>
      )}
      {live !== undefined && sleep === "resuming" && (
        <span className="acpmux-env-live" data-sleep="resuming">
          <WaitSpinner size={12} loading className="acpmux-env-live-spinner" />
          <span className="acpmux-env-status-text">{liveWords ?? t("composer.envResuming")}</span>
        </span>
      )}
      {live !== undefined && sleep !== "resuming" && (
        <span className="acpmux-env-live" data-connected={String(live)} data-sleep={sleep}>
          <span className="acpmux-env-status-text">
            {liveWords ?? (live ? t("composer.envConnected") : sleep === "paused" ? t("composer.envPaused") : null)}
          </span>
        </span>
      )}
      {chevron && (
        <span className="ui-ghost-icon" aria-hidden="true">
          <ChevronIcon />
        </span>
      )}
    </>
  );
}

function FolderIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon ui-ghost-icon"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M1.9 4.6c0-.8.6-1.4 1.4-1.4h2.6l1.5 1.6h5.3c.8 0 1.4.6 1.4 1.4v5.6c0 .8-.6 1.4-1.4 1.4H3.3c-.8 0-1.4-.6-1.4-1.4Z" />
    </svg>
  );
}

/// The computer chip's icon, in another machine's own color (machineColor); this Mac's stays quiet.
function ComputerIcon({ name, peer }: { name?: string; peer?: string }) {
  // Another machine draws its own device glyph once its daemon reports a kind (Leo 2026-11-14), else the laptop. This Mac always draws the MacBook (#65784: "bring back the old icon"). Only an SSH machine (`peer`) reads a kind; Cloud keeps the laptop.
  const local = !name;
  const reported = useDeviceKind(local ? "" : (peer ?? ""));
  const device = local ? "macbook" : reported;
  return (
    <svg
      className={`acpmux-icon acpmux-location-icon ui-ghost-icon${local ? " acpmux-macbook-icon" : ""}${device ? " acpmux-device-icon" : ""}`}
      data-device={device}
      style={name ? { color: machineColor(name) } : undefined}
      width={14}
      height={14}
      viewBox={device ? DEVICE_GLYPH_VIEWBOX : "0 0 16 16"}
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      {device === "macbook" ? (
        <MacBookGlyph />
      ) : device ? (
        <DeviceGlyphShapes kind={device} />
      ) : (
        <>
          <rect x="3" y="3.5" width="10" height="7" rx="1.2" />
          <path d="M1.75 12.5h12.5" strokeLinecap="round" />
        </>
      )}
    </svg>
  );
}

/// Machines and folders use the shared searchable Combobox. Only the folder picker accepts a typed absolute or ~/ path.
function LocationPicker({
  label,
  menu,
  value,
  options,
  selected,
  disabled,
  icon,
  middle = false,
  kind,
  allowPath = false,
  onBrowse,
  extras,
  onPick,
  onOpen,
  closeOnTrustAsk = false,
  extra,
}: {
  label: string;
  /// The name automation opens it by (`openPicker`).
  menu: string;
  value: string;
  /// In order; a row with a `section` heads it when the row above (as shown) is in another.
  options: Location[];
  selected?: string;
  disabled: boolean;
  icon?: React.ReactNode;
  /// The name is cut in the middle (a folder's).
  middle?: boolean;
  /// "computer": the name gives way to its icon in a narrow strip.
  kind?: "computer";
  allowPath?: boolean;
  /// The folder popover's last row, Add folder…: the host's folder panel.
  onBrowse?(): void;
  /// Rows after the choices that run something instead of picking (connect flows).
  extras?: { id: string; label: string; detail?: string; onSelect(): void }[];
  onPick(id: string): void;
  /// Called on open, then every few seconds while open (useMachineRefresh).
  onOpen?(): void;
  /// A trust question takes precedence over an open destination picker.
  closeOnTrustAsk?: boolean;
  /// Extra folders for a new chat on this machine (extraFolders.ts): Add another folder… turns the list into a pick of one more, and added ones are listed under it.
  extra?: ExtraFolderRows;
}) {
  const [query, setQuery] = useState("");
  const [addingExtra, setAddingExtra] = useState(false);
  const { control, anchor, open, setOpen: setPopoverOpen, side, flip } = useLocationPopover();
  const resize = locationMenuResize(kind);
  const setOpen = (next: boolean) => {
    if (next && closeOnTrustAsk) return;
    setPopoverOpen(next);
    if (!next) setAddingExtra(false);
  };
  const changeOpen = (next: boolean) => {
    setOpen(next);
    if (!next) setQuery("");
  };
  const press = usePopoverTrigger(open, changeOpen);
  const trigger = useRef<HTMLButtonElement>(null);
  useLocationOpener(disabled ? undefined : menu, () => setOpen(true));
  const shortcut = useLocationShortcut(disabled ? undefined : menu);
  useEffect(() => {
    if (!closeOnTrustAsk || !open) return;
    setPopoverOpen(false);
    setQuery("");
  }, [closeOnTrustAsk, open, setPopoverOpen]);
  useMachineRefresh(open && !disabled, onOpen);
  // Duplicate folder names get a short suffix, the path only on hover (projectSuffix.ts).
  const suffixes = useMemo(
    () => (allowPath ? projectSuffixes(options.map((option) => ({ cwd: option.id, label: option.label }))) : undefined),
    [allowPath, options],
  );
  const extraFolders = extra?.folders;
  const shown = useMemo(() => {
    const words = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    return options.filter(
      (option) =>
        // While adding, the chat's folder and already-added ones are not offered.
        !(addingExtra && (option.id === selected || extraFolders?.includes(option.id))) &&
        words.every((word) =>
          [option.label, option.detail ?? "", suffixes?.get(option.id) ?? ""].join(" ").toLowerCase().includes(word),
        ),
    );
  }, [options, query, suffixes, addingExtra, selected, extraFolders]);
  // Add another folder… gives the menu a fresh field (Combobox key); keep the keyboard in it.
  useEffect(() => {
    if (!addingExtra) return;
    control.current?.ownerDocument
      .querySelector<HTMLInputElement>(".acpmux-location-menu .acpmux-location-search")
      ?.focus();
  }, [addingExtra, control]);
  if (disabled)
    return (
      <span className="acpmux-location-picker" data-kind={kind}>
        <span
          className="acpmux-location-readonly"
          aria-label={label + ": " + value}
          title={label + ": " + (allowPath && selected ? selected : value)}
        >
          <LocationFace icon={icon} value={value} chevron={false} middle={middle} />
        </span>
      </span>
    );
  const pick = (id: string) => {
    if (addingExtra) extra?.onAdd(id);
    else onPick(id);
    setOpen(false);
    setQuery("");
  };
  const button = <LocationFace icon={icon} value={value} chevron middle={middle} />;
  // The folder field suggests paths; a typed path matching none is offered as typed.
  const typedPath = allowPath && /^(?:\/|~\/)/.test(query.trim()) ? query.trim() : undefined;
  const suggestions = shown.map((option) => option.id);
  if (typedPath && !suggestions.includes(typedPath)) suggestions.push(typedPath);
  return (
    // tooltip-allow: the computer chip shows only its icon in narrow panes.
    <span
      ref={control}
      className="acpmux-location-picker"
      data-kind={kind}
      // The folder chip's tooltip only names its key, if any.
      title={kind === "computer" ? label + ": " + value : shortcut ? label : undefined}
      data-tooltip-shortcut={shortcut}
    >
      <button
        ref={trigger}
        type="button"
        className="acpmux-location-button ui-ghost ui-ghost-sm"
        aria-label={kind === "computer" ? label + ": " + value : label}
        {...press}
      >
        {button}
      </button>
      <Popover
        id={press["aria-controls"]}
        open={open}
        onOpenChange={changeOpen}
        anchor={open ? anchor : null}
        label={label}
        className="acpmux-menu acpmux-location-menu"
        side={side}
        flip={flip}
        {...(resize ? { resize } : {})}
      >
        <Combobox
          key={addingExtra ? "extra" : "pick"}
          suggestions={suggestions}
          onQuery={setQuery}
          onSubmit={(id) => {
            const option = options.find((candidate) => candidate.id === id);
            if (option?.disabled) return;
            if (option || (allowPath && /^(?:\/|~\/)/.test(id))) pick(id);
          }}
          onCancel={() => changeOpen(false)}
          cancelOnBlur={false}
          autoHighlight={kind === "computer" ? "always" : false}
          // Escape closes back onto the folder chip (escapeFocus.ts).
          onCommand={(event) => {
            if (event.key === "Escape") focusAfterEscape(trigger.current);
          }}
          label={addingExtra ? t("composer.addFolderSearch") : label}
          placeholder={
            addingExtra
              ? t("composer.addFolderSearch")
              : t(allowPath ? CONTEXT_LABELS.folderSearch : "composer.environmentSearch")
          }
          inputClassName="acpmux-location-search block h-8 w-full min-w-60 appearance-none border-0 bg-transparent px-2 font-[inherit] text-fg outline-none placeholder:text-muted"
          listClassName="acpmux-location-folders m-0 list-none border-t-[0.5px] border-edge p-0 pt-1 [&:not([hidden])]:mt-1"
          itemClassName="acpmux-menu-item rounded-lg data-[highlighted]:bg-hover"
          itemLabel={(id) => {
            const option = options.find((candidate) => candidate.id === id);
            return allowPath ? [option?.label, id].filter(Boolean).join(" ") : (option?.label ?? id);
          }}
          completionText={(id) => (allowPath ? id : (options.find((option) => option.id === id)?.label ?? id))}
          isItemCurrent={(id) => !addingExtra && id === selected}
          renderItem={(path) => {
            const folder = options.find((option) => option.id === path);
            const suffix = suffixes?.get(path);
            const index = shown.indexOf(folder!);
            const section =
              folder?.section && (index <= 0 || shown[index - 1]!.section !== folder.section)
                ? folder.section
                : undefined;
            return (
              // tooltip-allow: the row shows the folder name; the tooltip is its full path
              <span
                className="acpmux-menu-text acpmux-location-name"
                data-section={section}
                data-first-section={section && index === 0 ? "" : undefined}
                data-ready={folder?.disabled ? "false" : undefined}
                data-warning={folder?.warning ? "true" : undefined}
                aria-disabled={folder?.disabled ? true : undefined}
              >
                <span className="acpmux-menu-label">{folder?.label ?? path}</span>
                {!allowPath && folder?.detail && <span className="acpmux-menu-description">{folder.detail}</span>}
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
            );
          }}
          inline
          keepHeight
        />
        {extra && !addingExtra && (
          <>
            <ExtraFolderList folders={extra.folders} onRemove={extra.onRemove} />
            <hr className="ui-separator" />
            <button
              type="button"
              className="acpmux-menu-item acpmux-location-choose"
              data-add-folder=""
              onMouseDown={(event) => event.preventDefault()}
              onClick={() => {
                setQuery("");
                setAddingExtra(true);
              }}
            >
              {t("composer.addAnotherFolder")}
            </button>
          </>
        )}
        {extras && extras.length > 0 && <hr className="ui-separator" />}
        {extras?.map((extra) => (
          <button
            key={extra.id}
            type="button"
            className="acpmux-menu-item acpmux-location-choose"
            onMouseDown={(event) => event.preventDefault()}
            onClick={() => {
              setOpen(false);
              setQuery("");
              extra.onSelect();
            }}
          >
            {extra.detail ? (
              <span className="acpmux-menu-text">
                <span className="acpmux-menu-label">{extra.label}</span>
                <span className="acpmux-menu-description">{extra.detail}</span>
              </span>
            ) : (
              extra.label
            )}
          </button>
        ))}
        {onBrowse && (
          <>
            <hr className="ui-separator" />
            <button
              type="button"
              className="acpmux-menu-item acpmux-location-choose"
              // Keep the field focused: its blur would close the picker before the click.
              onMouseDown={(event) => event.preventDefault()}
              onClick={() => {
                setOpen(false);
                setQuery("");
                onBrowse();
              }}
            >
              {t(CONTEXT_LABELS.chooseFolderMenu)}
            </button>
          </>
        )}
      </Popover>
    </span>
  );
}

/// The Computer menu's setup rows without New Cloud Machine and Sign in for Cloud while cmux Cloud is off by release flag.
function withoutCloudExtras<E extends { id: string }>(cloudOn: boolean, extras: E[] | undefined): E[] | undefined {
  return cloudOn || !extras ? extras : extras.filter((extra) => extra.id !== "cloud" && extra.id !== "cloudSignIn");
}
