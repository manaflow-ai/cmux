// Session Info's Environment (Claude Code desktop's): where a running chat runs, the one place
// that says so. The machine by its own name, with its kind in words at the row's end (Local, SSH or
// Cloud), never "This computer", with Save; then the chat's project (chatFolders.ts), named by its
// repository, whose full path only a hover shows, under a folder icon whether or not it is a
// repository (the repository is the folder, so it has no row of its own); the branch; the chat's
// changes, which open the folder's diff beside the chat. Then Remote Control, when the App offers it.
// No grant rows: the chat menu's Revoke Granted Access (header/grantsMenu.ts) lists what the chat was
// granted (Lucas, 2026-11-05: ChatGPT's panel has none). A chat in a temporary or internal folder (a
// harness's scratchpad) has no project row and no Save: only its machine. Every row does something:
// the project opens in the Files tree beside the chat, the branch is a link to GitHub when the folder's
// repository is there, which the pane opens in the browser as it opens a reply's link, and Changes
// opens the diff.
import { useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { claudeTranscriptId } from "../harnessStatusCardModel";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import { machineColor } from "../machineColor";
import { copyTextResult } from "../conversation/clipboard";
import { COPIED_MS } from "../conversation/copyButtonModel";

import { chatMachine, type ChatPlace } from "../chatMachine";
import { cloudV2Machine, isCloudV2Chat } from "../cloudV2";
import { homePath } from "../sessionList";
import { chatProject } from "./chatFolders";
import { Counts } from "../changes/Counts";
import { openCloudEnvironment } from "../cloudEnvironment";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { Switch } from "../../../ui/Switch";
import "../../../ui/controls.css";
import { CloudRepositoryPicker } from "./CloudRepositoryPicker";
import { loadAttachedCloudRepos, type AttachedCloudRepo, type PendingCloudRepo } from "./cloudRepositoryPickerModel";
import {
  type Summary,
  sessionInfoMachineSource,
  REMOTE_CONTROL_ICON,
  SESSION_INFO_MACHINE_MOVES,
  SESSION_INFO_MACHINE_WORDS,
} from "./environmentSectionModel";
import { SCREEN_SHARING_LABELS, screenSharingKind, useScreenSharing } from "./screenSharing";
import { WithFacts } from "../chips/FactsHoverCard";
import { useMachineCard, useMachineName } from "../useMachineCard";
import { refreshCloudMachines, useCloudMachines } from "../cloudMachines";
import { useMachineRefresh } from "../environmentPickerModel";
import { callNative } from "../callNative";
import { setHeaderState, useHeaderState } from "../header/headerState";
import { hasMachineRowMenu } from "../machine/machineChipModel";
import { MachineRowMenu } from "../machine/MachineRowMenu";
import { offloadsOf } from "../machine/sessionMachineMoves";
import type { MachineChooserLook } from "../machine/MachineChip";
import {
  MachinePlace,
  MachinePlaceStatus,
  SessionInfoCloudRows,
  type SessionInfoCloudControl,
  type SessionInfoCloudLook,
} from "../hybrid/SessionInfoCloud";
import type { MachinePlaceLook } from "../hybrid/machinePlace";
import type { HybridLook } from "../hybrid/hybridModel";
import { useReleaseFlag } from "../../../experiments/releaseFlags";
/// Something the chat was granted (App.tsx `accessGrants`): its label, and how Revoke takes it back.
export type AccessGrant = {
  id: string;
  label: string;
  onRemove(): void;
};

const ROW_ICON = rowIconSize(12);

/// How the project row reads. `name` (shipped): the repository's name alone, the branch its own row.
/// Gallery alternatives: `branch`, the branch as a chip in the project's row, with no branch row;
/// `parent`, the name with its parent folder after it (the path text Leo asked not to see).
export type ProjectRowLook = "name" | "branch" | "parent";

/// A row that does something when it is clicked (`onClick`, or `href`: a web address the pane opens
/// in the browser as it opens a reply's link), else plain text.
function Row({
  icon,
  title,
  onClick,
  href,
  children,
}: {
  icon: string;
  title?: string;
  onClick?: () => void;
  href?: string;
  children: ReactNode;
}) {
  const content = (
    <>
      <Icon name={icon} size={ROW_ICON} row fit />
      {children}
    </>
  );
  if (href)
    return (
      <li>
        {/* tooltip-allow: a long branch name ends in an ellipsis; the whole name appears nowhere else. */}
        <a className="acpmux-session-info-row acpmux-session-info-row--button" href={href} title={title}>
          {content}
        </a>
      </li>
    );
  if (!onClick)
    return (
      // tooltip-allow: a folder row shows the folder's name; its full path appears nowhere else.
      <li className="acpmux-session-info-row" title={title}>
        {content}
      </li>
    );
  return (
    <li>
      <button
        type="button"
        className="acpmux-session-info-row acpmux-session-info-row--button"
        // tooltip-allow: a folder row shows the folder's name; its full path appears nowhere else.
        title={title}
        onClick={onClick}
      >
        {content}
      </button>
    </li>
  );
}

function ClaudeSessionIdRow({ id, label, copiedLabel }: { id: string; label: string; copiedLabel: string }) {
  const [copied, setCopied] = useState(false);
  const timer = useRef<number | undefined>(undefined);
  const alive = useRef(true);
  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
      if (timer.current !== undefined) window.clearTimeout(timer.current);
    };
  }, []);
  const copy = async () => {
    const done = await copyTextResult(id);
    if (!alive.current || !done) return;
    window.clearTimeout(timer.current);
    setCopied(true);
    timer.current = window.setTimeout(() => setCopied(false), COPIED_MS);
  };
  return (
    <li>
      <Tooltip /* tooltip-allow: the panel truncates the ID, show the entire value on hover. */ label={id}>
        <Button
          bare
          className="acpmux-session-info-row acpmux-session-info-row--button"
          data-action="copy-claude-session-id"
          data-copied={copied || undefined}
          aria-label={`${label}: ${id}`}
          onClick={() => void copy()}
        >
          <Icon name="terminal" size={ROW_ICON} row fit />
          <span className="acpmux-session-info-row__name">{label}</span>
          <span className="acpmux-session-info-row__detail">{id}</span>
          <span className="acpmux-session-info-row__end" aria-hidden="true">
            <Icon name={copied ? "action.confirm" : "action.copy"} size={ROW_ICON} />
          </span>
          <output className="acpmux-hidden-label" aria-live="polite">
            {copied ? copiedLabel : ""}
          </output>
        </Button>
      </Tooltip>
    </li>
  );
}

export function EnvironmentSection({
  summary,
  machineName,
  peerKinds,
  place,
  repository,
  cloudRepositoryAvailable = false,
  remoteControl,
  cloud,
  cloudLook = "where",
  cloudToggleLook = "rainbow",
  machinePlaceLook = "menu",
  machineMoves = SESSION_INFO_MACHINE_MOVES,
  machineChooserLook,
  onSave,
  onOpenFolder,
  edits,
  onOpenChanges,
  projectLook = "name",
  remoteControlIcon = REMOTE_CONTROL_ICON,
  screenSharingLook = "row",
}: {
  summary?: Summary;
  machineName?: string;
  peerKinds?: Readonly<Record<string, "ssh" | "cloud">>;
  /// The page's route to the chat (chatMachine.ts `chatPlace`).
  place?: ChatPlace;
  /// The chat folder's GitHub repository, `owner/name`.
  repository?: string;
  /// Native says whether this pane has an authenticated Cloud repository route.
  cloudRepositoryAvailable?: boolean;
  /// Remote Control's state and switch, when the App offers it for this chat.
  remoteControl?: { on: boolean; set: (on: boolean) => void };
  /// The chat's cloud controls (RFD 0078): Keep Running and where it may run. Where the App offers
  /// them they stand in Remote Control's place, and that row is not drawn: Remote Control is one
  /// app-wide switch in Settings, not a chat's.
  cloud?: SessionInfoCloudControl;
  cloudLook?: SessionInfoCloudLook;
  cloudToggleLook?: HybridLook;
  /// How the machine row offers the chat's place when AutoCloud's choices come (`cloud.modes`).
  machinePlaceLook?: MachinePlaceLook;
  /// Whether the machine row offers moving the chat (its menu, the place choices, Runs On); off by default
  /// (environmentSectionModel.ts `SESSION_INFO_MACHINE_MOVES`).
  machineMoves?: boolean;
  /** The machine row menu's chooser look (MachineChip.tsx `MachineChooserLook`): gallery-only alternates; `list` ships. */
  machineChooserLook?: MachineChooserLook;
  /// Saves this machine and folder as a reusable environment, when the App offers it.
  onSave?: () => Promise<unknown> | void;
  /// Opens a folder in the Files tree beside the chat (a chat on this Mac).
  onOpenFolder?: (path: string) => void;
  /// The chat's last edits (SessionInfo `edits`): a Changes row under the branch, which opens the
  /// chat folder's diff beside the chat (`onOpenChanges`, the header's Changes). Never a fold.
  edits?: { additions: number; deletions: number };
  onOpenChanges?: () => void;
  projectLook?: ProjectRowLook;
  remoteControlIcon?: string;
  /** Where the Share / View screen action sits. Shipped `row`: its own row right under the machine.
   *  Gallery alternatives: `trailing`, a text link at the machine row's end after its kind word;
   *  `grouped`, its own row beside Remote Control, after the folder, branch and Changes. */
  screenSharingLook?: "row" | "trailing" | "grouped";
}) {
  const t = useT();
  const source = useMemo(() => sessionInfoMachineSource(summary), [summary]);
  const machine = chatMachine(source, machineName, peerKinds, place);
  // A Cloud v2 chat's machine (cloudV2.ts): its size and state are the bridge's word, and the app has no route to
  // its screen, so View screen is not offered.
  // The account's machine list names the chat's v2 machine and says its own state (cloudV2.ts `cloudV2Machine`);
  // read again while the panel shows a v2 chat, so Awake or Asleep is the machine's word now.
  const listed = useCloudMachines();
  useMachineRefresh(isCloudV2Chat(source), refreshCloudMachines);
  const v2Machine = useMemo(
    () => cloudV2Machine(source, t, machine.name ?? "", listed),
    [source, t, machine.name, listed],
  );
  const screenSharing = useScreenSharing(
    summary?.sessionId,
    isCloudV2Chat(summary) ? undefined : screenSharingKind(machine),
  );
  const [saved, setSaved] = useState(false);
  const [saving, setSaving] = useState(false);
  const [failed, setFailed] = useState(false);
  const [repositoryPickerOpen, setRepositoryPickerOpen] = useState(false);
  const [attachedRepos, setAttachedRepos] = useState<AttachedCloudRepo[]>([]);
  const [pendingRepos, setPendingRepos] = useState<PendingCloudRepo[]>([]);
  const addRepositoryButton = useRef<HTMLButtonElement>(null);
  const pending = useRef(false);
  const mounted = useRef(true);
  const saveGeneration = useRef(0);
  const cloudSession = machine.kind === "cloud" ? summary?.sessionId : undefined;
  // The Cloud chat's environment and repositories are cmux Cloud's: none while it is off by release flag.
  const cloudOn = useReleaseFlag("cloudRelease");
  const canUseCloudRepositories = Boolean(cloudSession && cloudRepositoryAvailable && cloudOn);
  // Never a raw id as the name (useMachineName): "chat-9e1847ba…" reads as the machine's name or its size.
  const hookName = useMachineName(machine.kind, machine.name).name;
  const shownName = v2Machine?.name || hookName;
  const rowMachineName = v2Machine?.name || machine.name;
  // The machine row picks the chat's place (Local, AutoCloud, Cloud) when the app offers AutoCloud's
  // choices; its name stays, and the choice stands where the kind word was.
  const machinePlace = machineMoves && cloud?.modes?.length ? cloud : undefined;
  // A started chat's machine row opens the composer machine chip's own menu (MachineRowMenu.tsx) whenever the
  // menu would actually draw at least one item; chats with nothing to move keep the plain row.
  const header = useHeaderState();
  const rowPlace =
    header.place && (!header.place.move?.session || header.place.move.session === summary?.sessionId)
      ? header.place
      : undefined;
  const hasRowMoves = hasMachineRowMenu({
    machine: { kind: machine.kind, ...(rowMachineName ? { name: rowMachineName } : {}) },
    shownName,
    place: rowPlace,
    hasChoices: Boolean(machinePlace),
    offloads: offloadsOf(header.moves),
    targets: header.moveTargets,
  });
  const rowMenuSession = machineMoves && machinePlaceLook === "menu" && hasRowMoves ? summary?.sessionId : undefined;
  const placeInline = machinePlace && machinePlaceLook !== "stacked" && !rowMenuSession;
  // A Cloud chat's machine card under its row: the composer's machine chip's own card and data (useMachineCard: size,
  // Awake or Asleep, its last readings, Wake machine). Leo, 2026-12-01: "i feel like the session info could still use
  // something like that".
  const cloudComputer = useMemo(
    () =>
      machine.kind === "cloud" && machine.name
        ? {
            id: machine.name,
            label: shownName ?? machine.name,
            kind: "cloud",
            ...(v2Machine ? { cloudMachine: v2Machine, noReadings: true } : {}),
          }
        : undefined,
    [machine.kind, machine.name, shownName, v2Machine],
  );
  const { card: machineCardView } = useMachineCard(cloudComputer, cloudComputer !== undefined);
  // The cloud rows that stand in Remote Control's place: Keep Running, or Runs On while the machine row offers no
  // choices. The machine row's choices alone leave Remote Control where it is until its slider replaces it.
  const cloudRows = cloud && (cloud.setLit || (machineMoves && !cloud.modes?.length)) ? cloud : undefined;
  const branch = summary?.branch;
  const project = chatProject(summary, repository);
  const repositoryUrl = repository ? `https://github.com/${repository}` : undefined;
  const branchUrl =
    repositoryUrl && branch
      ? `${repositoryUrl}/tree/${branch.split("/").map(encodeURIComponent).join("/")}`
      : undefined;
  const claudeSessionId = claudeTranscriptId(summary);
  // Save keeps a project: a chat in a scratch folder has nothing worth keeping.
  const canSave = Boolean(onSave && project);
  const projectPath = project?.path;
  const sessionId = summary?.sessionId;
  useEffect(() => {
    if (!machineMoves || !sessionId) return;
    let cancelled = false;
    void callNative("pane.tabState", { refresh: true }).then(
      (state) => {
        if (!cancelled) setHeaderState(state);
      },
      () => undefined,
    );
    return () => {
      cancelled = true;
    };
  }, [machineMoves, sessionId]);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      saveGeneration.current += 1;
      pending.current = false;
    };
  }, []);
  useEffect(() => {
    saveGeneration.current += 1;
    pending.current = false;
    setSaved(false);
    setSaving(false);
    setFailed(false);
  }, [sessionId, projectPath, onSave]);
  const handleSave = () => {
    if (!onSave || pending.current || saved) return;
    pending.current = true;
    const id = ++saveGeneration.current;
    setSaving(true);
    setFailed(false);
    void runSaveEnvironment(onSave).then((ok) => {
      if (saveGeneration.current !== id) return;
      pending.current = false;
      if (!mounted.current) return;
      if (ok) setSaved(true);
      else setFailed(true);
      setSaving(false);
    });
  };
  const parent = project && homePath(project.path.slice(0, project.path.lastIndexOf("/")) || "/");
  useEffect(() => {
    if (!cloudSession || !canUseCloudRepositories) {
      setRepositoryPickerOpen(false);
      setAttachedRepos([]);
      setPendingRepos([]);
      return;
    }
    let live = true;
    void loadAttachedCloudRepos(cloudSession)
      .then(({ repos, pending }) => {
        if (live) {
          setAttachedRepos(repos);
          setPendingRepos(pending);
        }
      })
      .catch(() => {
        if (live) setAttachedRepos([]);
        if (live) setPendingRepos([]);
      });
    return () => {
      live = false;
    };
  }, [canUseCloudRepositories, cloudSession]);
  // The action's own row (`row`, `grouped`) and a refusal under it, on the label column.
  const screenSharingRows = (
    <>
      {screenSharing.run && screenSharing.kind && screenSharingLook !== "trailing" && (
        <Row icon="remote.display" onClick={screenSharing.run}>
          <span className="acpmux-session-info-row__name">{t(SCREEN_SHARING_LABELS[screenSharing.kind])}</span>
        </Row>
      )}
      {screenSharing.note && (
        <li className="acpmux-session-info-note acpmux-session-info-note--label" role="alert">
          {screenSharing.note}
        </li>
      )}
    </>
  );
  return (
    <ul className="acpmux-session-info-list" data-section="environment">
      <li
        className="acpmux-session-info-row"
        data-machine={machine.kind}
        data-machine-place={machinePlace ? machinePlaceLook : undefined}
      >
        {rowMenuSession ? (
          <MachineRowMenu
            session={rowMenuSession}
            // A Cloud v2 machine is named by its size ("Medium"): its summary's name is only the word Cloud.
            machine={{
              kind: machine.kind,
              ...(rowMachineName ? { name: rowMachineName } : {}),
            }}
            localName={machineName}
            control={cloud}
            chooser={machineChooserLook}
          />
        ) : (
          <>
            <Icon
              name={machine.icon}
              size={ROW_ICON}
              row
              fit
              color={machine.kind !== "local" && machine.name ? machineColor(machine.name) : undefined}
            />
            <span className="acpmux-session-info-row__name">{shownName ?? "—"}</span>
            {placeInline ? (
              <MachinePlace control={machinePlace} look={machinePlaceLook} />
            ) : (
              <span className="acpmux-session-info-row__end" data-machine-kind={machine.kind}>
                {t(SESSION_INFO_MACHINE_WORDS[machine.kind])}
              </span>
            )}
          </>
        )}
        {canSave && (
          <button
            type="button"
            className="acpmux-session-info-link acpmux-session-info-row__end"
            disabled={saved || saving}
            aria-busy={saving}
            onClick={handleSave}
          >
            {t(saved ? "artifact.saved" : "sessionInfo.environment.save")}
          </button>
        )}
        {screenSharing.run && screenSharing.kind && screenSharingLook === "trailing" && (
          <button
            type="button"
            className="acpmux-session-info-link acpmux-session-info-row__end"
            onClick={screenSharing.run}
          >
            {t(SCREEN_SHARING_LABELS[screenSharing.kind])}
          </button>
        )}
      </li>
      {machinePlace && machinePlaceLook === "stacked" && (
        <li className="acpmux-session-info-row acpmux-machine-place-line">
          <MachinePlace control={machinePlace} look="stacked" />
        </li>
      )}
      {/* Leo, 2026-12-04: "why do we show all this in progress stuff? we dont need them we just need it to work fast... let's have only the context menu selection thing and put it in session info only". The menu row's end word is
          the move's status (Copying, Failed) and its menu has Cancel and Retry: no step line under it. */}
      {cloud && <MachinePlaceStatus control={cloud} moveLine={!rowMenuSession} gateLine={machineMoves} />}
      {machineCardView && (
        <li className="acpmux-session-info-machine-card" data-testid="session-info-machine-card">
          {machineCardView.header}
          {machineCardView.actions.map((action) => (
            <Button
              key={action.id}
              bare
              className="acpmux-session-info-row acpmux-session-info-row--button"
              data-action={`machine-${action.id}`}
              onClick={action.run}
            >
              {action.icon}
              <span className="acpmux-session-info-row__name">{action.text}</span>
            </Button>
          ))}
        </li>
      )}
      {screenSharingLook !== "grouped" && screenSharingRows}
      {claudeSessionId && (
        <ClaudeSessionIdRow
          key={claudeSessionId}
          id={claudeSessionId}
          label={t("sessionInfo.environment.claudeSessionId")}
          copiedLabel={t("turn.copied")}
        />
      )}
      {canUseCloudRepositories && cloudSession && (
        <>
          <li className="acpmux-session-info-row acpmux-cloud-environment-row">
            <Icon name="cloud" size={ROW_ICON} row />
            <span className="acpmux-session-info-row__name">{t("cloudRepository.default")}</span>
            <button
              type="button"
              className="acpmux-session-info-icon-button acpmux-session-info-row__end"
              aria-label={t("cloudRepository.editEnvironment")}
              title={t("cloudRepository.editEnvironment")}
              onClick={() => openCloudEnvironment({ section: "overview" })}
            >
              <Icon name="settings" size={ROW_ICON} />
            </button>
          </li>
          <li>
            <button
              ref={addRepositoryButton}
              type="button"
              className="acpmux-session-info-row acpmux-session-info-row--button"
              data-action="add-repository"
              aria-haspopup="dialog"
              aria-expanded={repositoryPickerOpen}
              data-open={repositoryPickerOpen ? "" : undefined}
              onClick={() => setRepositoryPickerOpen((open) => !open)}
            >
              <Icon name="folder.add" size={ROW_ICON} row />
              <span className="acpmux-session-info-row__name">{t("cloudRepository.add")}</span>
            </button>
            <CloudRepositoryPicker
              session={cloudSession}
              anchor={addRepositoryButton}
              open={repositoryPickerOpen}
              onOpenChange={setRepositoryPickerOpen}
              onAttached={(repo) => setAttachedRepos((current) => [...current, repo])}
            />
          </li>
          {attachedRepos
            .filter((attached) => attached.repo !== repository)
            .map((attached) => (
              <Row key={`${attached.repo}:${attached.folder ?? ""}`} icon="brand.github">
                <span className="acpmux-session-info-row__name">{attached.repo}</span>
              </Row>
            ))}
          {pendingRepos.map((pending) => (
            <li key={`pending:${pending.repo}`} className="acpmux-session-info-row acpmux-cloud-repository-pending">
              <Icon name="git.branch" size={ROW_ICON} row />
              <span className="acpmux-session-info-row__name">{pending.repo}</span>
              <span className="acpmux-session-info-row__detail acpmux-session-info-row__end">
                {pending.phase ?? t("cloudRepository.pending")}
                {pending.progress?.total_objects
                  ? ` · ${pending.progress.objects ?? 0}/${pending.progress.total_objects}`
                  : ""}
              </span>
            </li>
          ))}
        </>
      )}
      {failed && (
        <li className="acpmux-session-info-note" role="alert">
          {t("environment.saveFailed", { reason: t("error.requestFailed") })}
        </li>
      )}
      {project && (
        <Row icon="folder" title={project.path} onClick={onOpenFolder && (() => onOpenFolder(project.path))}>
          <span className="acpmux-session-info-row__name">{project.name}</span>
          {projectLook === "parent" && parent && <span className="acpmux-session-info-row__detail">{parent}</span>}
          {projectLook === "branch" && branch && (
            <span className="acpmux-session-info-row__detail acpmux-session-info-row__end">{branch}</span>
          )}
        </Row>
      )}
      {branch && !(projectLook === "branch" && project) && (
        <Row icon="git.branch" href={branchUrl} title={branch}>
          <span className="acpmux-session-info-row__name">{branch}</span>
        </Row>
      )}
      {branch && edits && edits.additions + edits.deletions > 0 && (
        <Row icon="diff.file" onClick={onOpenChanges} title={t("header.changes")}>
          <span className="acpmux-session-info-row__name">{t("header.changes")}</span>
          <span className="acpmux-session-info-row__end">
            <Counts additions={edits.additions} deletions={edits.deletions} />
          </span>
        </Row>
      )}
      {screenSharingLook === "grouped" && screenSharingRows}
      {cloud && (
        <SessionInfoCloudRows control={cloud} look={cloudLook} toggleLook={cloudToggleLook} runsOn={machineMoves} />
      )}
      {!cloudRows && remoteControl && (
        <li className="acpmux-session-info-row">
          <Icon name={remoteControlIcon} size={ROW_ICON} row fit />
          <WithFacts facts={[{ value: t("sessionInfo.environment.remoteControl.help") }]}>
            {(facts) => (
              <label {...facts} className="acpmux-session-info-switch">
                <span className="acpmux-session-info-row__name">{t("sessionInfo.environment.remoteControl")}</span>
                <Switch
                  className="acpmux-session-info-switch__input"
                  size="md"
                  aria-label={t("sessionInfo.environment.remoteControl")}
                  checked={remoteControl.on}
                  onCheckedChange={remoteControl.set}
                />
              </label>
            )}
          </WithFacts>
        </li>
      )}
    </ul>
  );
}

async function runSaveEnvironment(onSave: () => Promise<unknown> | unknown): Promise<boolean> {
  try {
    await onSave();
    return true;
  } catch {
    // The host can return internal transport details; keep the visible failure display-safe.
    return false;
  }
}
