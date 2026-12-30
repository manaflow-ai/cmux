// Session Info's Environment, drawn by the App (EnvironmentSection.tsx): where the chat runs,
// its project, repository, branch, Remote Control, and active access grants.
// It heads the panel bare: rows only, always open.
import { machinePlaceGate, machinePlaceModes, machinePlaceOpen } from "../../hybrid/machinePlace";
import { gateAction } from "../../hybrid/blockedAction";
import type { SessionInfoCloudControl } from "../../hybrid/SessionInfoCloud";
import type { MachineCardModel } from "../../machineCardModel";
import { formatNumber, machineSpecsText, machineStatusWord } from "../../machineCardText";
import { moveActions, runsAtName, stepKey } from "../../place/placeModel";
import type { MachineMenuEntry } from "../../machine/sessionMachineMoves";
import type { Translate } from "../../i18n";
import type { AcpmuxSnapshot } from "../../model";
import { homePath } from "../../sessionList";
import { chatProject } from "../chatFolders";
import { machineHue } from "../../machineColor";
import type { ProjectRowLook } from "../EnvironmentSection";
import {
  SESSION_INFO_MACHINE_MOVES,
  SESSION_INFO_MACHINE_WORDS,
  sessionInfoMachineSource,
  MACHINE_KIND_LABELS,
} from "../environmentSectionModel";
import { chatMachine, type ChatPlace } from "../../chatMachine";
import type { AttachedCloudRepo, PendingCloudRepo } from "../cloudRepositoryPickerModel";
import type { NativeInfoActions, NativeInfoButton, NativeInfoRect, NativeInfoRow, NativeInfoSection } from "./model";
import { nativeExternalUrl } from "./links";
import { SCREEN_SHARING_LABELS, type ScreenSharingKind } from "../screenSharing";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

const MACHINE_SYMBOLS = {
  local: "desktopcomputer",
  ssh: "server.rack",
  cloud: "cloud",
} as const;

const EMPTY_GRANTS: readonly { id: string; label: string; onRemove: () => void }[] = [];

function encodeBranchPath(branch: string): string {
  const firstSlash = branch.indexOf("/");
  if (firstSlash === -1) return encodeURIComponent(branch);
  let out = encodeURIComponent(branch.slice(0, firstSlash));
  let start = firstSlash + 1;
  while (true) {
    const nextSlash = branch.indexOf("/", start);
    if (nextSlash === -1) {
      out += `/${encodeURIComponent(branch.slice(start))}`;
      return out;
    }
    out += `/${encodeURIComponent(branch.slice(start, nextSlash))}`;
    start = nextSlash + 1;
  }
}

export type EnvironmentInput = {
  summary?: Summary;
  machineName?: string;
  peerKinds?: Readonly<Record<string, "ssh" | "cloud">>;
  /// The page's route to the chat (chatMachine.ts `chatPlace`).
  place?: ChatPlace;
  /// The chat folder's GitHub repository, `owner/name`.
  repository?: string;
  remoteControl?: { on: boolean; set: (on: boolean) => void };
  /// The chat's cloud controls (RFD 0075); where present they stand in Remote Control's row.
  cloud?: SessionInfoCloudControl;
  grants?: readonly { id: string; label: string; onRemove: () => void }[];
  cloudRepositoryAvailable?: boolean;
  attachedCloudRepos?: readonly AttachedCloudRepo[];
  pendingCloudRepos?: readonly PendingCloudRepo[];
  onOpenCloudEnvironment?: () => void;
  onAddCloudRepository?: (rect?: NativeInfoRect) => void;
  onOpenFolder?: (path: string) => void;
  projectLook?: ProjectRowLook;
  /// Opens the repository's and the branch's GitHub links (the web rows' `href`).
  onOpenUrl?: (url: string) => void;
  onShareScreen?: () => void;
  /// Share (this Mac) or View screen (a Cloud machine): the row is drawn only with one.
  screenShareKind?: ScreenSharingKind;
  screenShareNote?: string;
  /// Whether the machine row offers moving the chat (its menu and the place choices); off by default
  /// (environmentSectionModel.ts `SESSION_INFO_MACHINE_MOVES`).
  machineMoves?: boolean;
  /// The machine row's menu: the composer machine chip's menu as a flat list (sessionMachineMoves.ts `machineMenuEntries`).
  machineMenu?: readonly MachineMenuEntry[];
  /// The machine's name on screen (useMachineName: never a raw id); the raw id goes to the row's tooltip.
  machineTitle?: string;
  /// The machine row's tooltip when it is not the machine's raw name: a Cloud v2 machine's id.
  machineHelp?: string;
  /// True while a move is in flight for this chat: draws the row's working indicator.
  machineWorking?: boolean;
  /// Active move/machine state word (e.g. "Moving", "Copying files") replacing the static kind word.
  machineStateWord?: string;
  /// A Cloud chat's machine card (useMachineCard's `model` and `wake`), the composer chip's own data.
  machineCard?: { model: MachineCardModel; wake?: () => void };
};

/// The machine area under the machine row, as the web's (SessionInfoCloud.tsx `MachinePlaceStatus` and the machine
/// card): the gate's line, the chat's move (`place.move`, the composer's state) and the Cloud machine's card.
function appendMachineAreaRows(
  rows: NativeInfoRow[],
  cloud: SessionInfoCloudControl | undefined,
  card: EnvironmentInput["machineCard"],
  actions: NativeInfoActions,
  t: Translate,
  moves: boolean,
): void {
  // The gate's line says what a move to Cloud needs: none while the row offers no move.
  const gate = moves ? machinePlaceGate(cloud?.blocked) : undefined;
  if (gate) {
    rows.push({
      id: "place-gate",
      symbol: "lock",
      title: t(gate.note),
      indent: 1,
      buttons: [
        {
          label: t(gate.action),
          action: actions.add(`environment.placeGate:${gate.why}`, () => gateAction(gate.why, cloud?.say)),
        },
      ],
    });
  }
  const move = cloud?.move;
  if (move && move.state !== "cancelled") {
    const can = moveActions(move);
    const buttons: NativeInfoButton[] = [];
    if (can.cancel) {
      buttons.push({
        label: t("place.move.cancel"),
        action: actions.add("environment.moveCancel", () => cloud?.cancel?.()),
      });
    }
    if (can.retry) {
      buttons.push({
        label: t("place.move.retry"),
        action: actions.add("environment.moveRetry", () => cloud?.retry?.()),
      });
    }
    let subtitle: string | undefined;
    if (move.state === "failed") {
      const stillRunning = t("place.move.stillRunning", { place: runsAtName(move) });
      subtitle = move.reason ? (stillRunning ? `${move.reason} · ${stillRunning}` : move.reason) : stillRunning;
    } else if (move.state === "moving") {
      subtitle = t(stepKey(move.step, move.direction));
    }
    const moveRow: NativeInfoRow = {
      id: "place-move",
      symbol: move.direction === "toCloud" ? "icloud.and.arrow.up" : "icloud.and.arrow.down",
      title:
        move.state === "failed"
          ? t("place.move.failed")
          : move.state === "live"
            ? t("place.move.live", { to: move.to })
            : t("place.move.title", { to: move.to }),
      indent: 1,
      subtitle,
      tone: move.state === "failed" ? "failed" : move.state === "live" ? "done" : "running",
    };
    if (move.state === "moving") {
      moveRow.working = true;
      moveRow.progress = t("place.move.stepOf", { i: move.stepIndex + 1, n: move.stepCount });
    }
    if (buttons.length > 0) moveRow.buttons = buttons;
    rows.push(moveRow);
  }
  if (card) {
    const { model } = card;
    const specs = machineSpecsText(model.specs, t);
    const cardRow: NativeInfoRow = {
      id: "machine-card",
      symbol: "cpu",
      title: specs ?? model.name,
      indent: 1,
    };
    if (model.status) cardRow.trailing = machineStatusWord(model.status, t);
    if (model.status === "awake") cardRow.tone = "done";
    else if (model.status === "failed") cardRow.tone = "failed";
    rows.push(cardRow);
    const usage = model.usage;
    if (usage.kind === "readings") {
      if (usage.load) {
        const loadRow: NativeInfoRow = {
          id: "machine-card-load",
          title: t("machineCard.load"),
          indent: 2,
          trailing: t("machineCard.loadValue", {
            load: formatNumber(usage.load.load),
            cores: formatNumber(usage.load.cores),
          }),
        };
        if (usage.load.fraction !== undefined) loadRow.meter = usage.load.fraction;
        rows.push(loadRow);
      }
      if (usage.memory) {
        const memoryRow: NativeInfoRow = {
          id: "machine-card-memory",
          title: t("machineCard.memory"),
          indent: 2,
          trailing:
            usage.memory.totalGB !== undefined
              ? t("machineCard.memoryFreeOf", {
                  free: formatNumber(usage.memory.freeGB),
                  total: formatNumber(usage.memory.totalGB),
                })
              : t("machineCard.memoryFree", { free: formatNumber(usage.memory.freeGB) }),
        };
        if (usage.memory.fraction !== undefined) memoryRow.meter = usage.memory.fraction;
        rows.push(memoryRow);
      }
    } else if (usage.kind === "unread") {
      rows.push({ id: "machine-card-unread", title: t("machineCard.usageUnread"), indent: 2, tone: "muted" });
    }
    if (card.wake) {
      rows.push({
        id: "machine-card-wake",
        symbol: "play.fill",
        title: t("machineCard.wake"),
        indent: 1,
        action: actions.add("environment.machineWake", card.wake),
      });
    }
  }
}

export function environmentSection(
  input: EnvironmentInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const {
    summary,
    repository,
    remoteControl,
    cloud,
    onOpenFolder,
    onOpenUrl,
    projectLook = "name",
    grants = EMPTY_GRANTS,
  } = input;
  const openUrl = nativeExternalUrl(onOpenUrl);
  const machine = chatMachine(sessionInfoMachineSource(summary), input.machineName, input.peerKinds, input.place);
  const branch = summary?.branch;
  const project = chatProject(summary, repository);
  const repositoryUrl = repository ? `https://github.com/${repository}` : undefined;
  const branchUrl = repositoryUrl && branch ? `${repositoryUrl}/tree/${encodeBranchPath(branch)}` : undefined;
  const rows: NativeInfoRow[] = [];
  const moves = input.machineMoves ?? SESSION_INFO_MACHINE_MOVES;
  // The composer chip's menu on the row, when the page built it; else the symmetric move menu below.
  let menu: NativeInfoButton[] | undefined;
  if (moves && input.machineMenu && input.machineMenu.length > 0) {
    menu = [];
    for (const entry of input.machineMenu) {
      const btn: NativeInfoButton = {
        label: entry.label,
        action: actions.add(`environment.machine:${entry.id}`, entry.run),
      };
      if (entry.subtitle) btn.subtitle = entry.subtitle;
      if (entry.symbol) btn.symbol = entry.symbol;
      if (entry.disabled) btn.disabled = true;
      menu.push(btn);
    }
  } else if (moves && cloud?.modes && cloud.modes.length > 0) {
    // Symmetric, OS-neutral machine dropdown: never leak AutoCloud ("auto") into Session Info's machine menu.
    const wantPin = machine.kind === "local" ? "cloud" : "local";
    for (const mode of machinePlaceModes(cloud.modes)) {
      if (mode !== wantPin) continue;
      if (!menu) menu = [];
      const btn: NativeInfoButton = {
        label: t(mode === "cloud" ? "composer.moveToCloud" : "machineChip.moveToLocal"),
        action: actions.add(`environment.machinePlace:${mode}`, () => cloud.setPin(mode)),
      };
      if (!machinePlaceOpen(mode, cloud.blocked)) btn.disabled = true;
      menu.push(btn);
    }
  }
  const title = input.machineTitle ?? machine.name;
  const machineRow: NativeInfoRow = {
    id: "machine",
    symbol: MACHINE_SYMBOLS[machine.kind],
    title: title ?? "—",
    trailing:
      input.machineStateWord ?? t(moves ? MACHINE_KIND_LABELS[machine.kind] : SESSION_INFO_MACHINE_WORDS[machine.kind]),
  };
  if (input.machineHelp) machineRow.help = input.machineHelp;
  else if (title && machine.name && title !== machine.name) machineRow.help = machine.name;
  if (input.machineWorking) machineRow.working = true;
  if (menu && menu.length > 0) {
    machineRow.menu = menu;
    machineRow.menuLabel = t("place.label");
  }
  if (machine.kind !== "local" && machine.name) machineRow.symbolColor = machineHue(machine.name);
  // What a Cloud machine is and how long its files last, as the web panel's note says it
  // (EnvironmentSection.tsx, data-note="cloud-lifetime").
  if (machine.kind === "cloud") machineRow.subtitle = t("cloudRepository.lifetime");
  rows.push(machineRow);
  appendMachineAreaRows(rows, cloud, machine.kind === "cloud" ? input.machineCard : undefined, actions, t, moves);
  const cloudSession = machine.kind === "cloud" && summary?.sessionId;
  if (input.onShareScreen && input.screenShareKind) {
    const shareRow: NativeInfoRow = {
      id: "screen-sharing",
      symbol: "display",
      title: t(SCREEN_SHARING_LABELS[input.screenShareKind]),
      action: actions.add("environment.screenSharing", input.onShareScreen),
    };
    if (input.screenShareNote) shareRow.subtitle = input.screenShareNote;
    rows.push(shareRow);
  }
  if (cloudSession && input.cloudRepositoryAvailable) {
    const defaultRow: NativeInfoRow = {
      id: "cloud-default",
      symbol: "cloud",
      title: t("cloudRepository.default"),
    };
    if (input.onOpenCloudEnvironment) {
      defaultRow.action = actions.add("environment.cloudSettings", input.onOpenCloudEnvironment);
    }
    rows.push(defaultRow);
    if (input.onAddCloudRepository) {
      rows.push({
        id: "cloud-add-repository",
        symbol: "folder.badge.plus",
        title: t("cloudRepository.add"),
        action: actions.add("environment.cloudAddRepository", input.onAddCloudRepository),
      });
    }
    if (input.attachedCloudRepos) {
      for (const repo of input.attachedCloudRepos) {
        if (repo.repo === repository) continue;
        rows.push({
          id: `cloud-repository:${repo.repo}`,
          symbol: "chevron.left.forwardslash.chevron.right",
          title: repo.repo,
          detail: repo.folder,
        });
      }
    }
    if (input.pendingCloudRepos) {
      for (const repo of input.pendingCloudRepos) {
        const pendingRow: NativeInfoRow = {
          id: `cloud-pending:${repo.repo}`,
          symbol: "arrow.triangle.branch",
          title: repo.repo,
          trailing: repo.phase ?? repo.state ?? t("cloudRepository.pending"),
          tone: "waiting",
        };
        if (repo.progress?.total_objects) {
          pendingRow.subtitle = `${repo.progress.objects ?? 0}/${repo.progress.total_objects}`;
        }
        rows.push(pendingRow);
      }
    }
  }
  if (project) {
    const parent = homePath(project.path.slice(0, project.path.lastIndexOf("/")) || "/");
    const detail =
      projectLook === "parent" && parent ? parent : projectLook === "branch" && branch ? branch : undefined;
    const projectRow: NativeInfoRow = {
      id: "project",
      symbol: project.worktree ? "rectangle.stack" : "folder",
      title: project.name,
      help: project.path,
    };
    if (detail) projectRow.detail = detail;
    if (onOpenFolder) {
      projectRow.action = actions.add("environment.openFolder", () => onOpenFolder(project.path));
    }
    rows.push(projectRow);
  }
  if (repository) {
    const repoRow: NativeInfoRow = {
      id: "repository",
      symbol: "chevron.left.forwardslash.chevron.right",
      title: repository,
    };
    if (repositoryUrl) {
      repoRow.action = actions.add("environment.openRepository", () => openUrl(repositoryUrl));
    }
    rows.push(repoRow);
  }
  if (branch && !(projectLook === "branch" && project)) {
    const branchRow: NativeInfoRow = {
      id: "branch",
      symbol: "arrow.triangle.branch",
      title: branch,
    };
    if (branchUrl) {
      branchRow.action = actions.add("environment.openBranch", () => openUrl(branchUrl));
    }
    rows.push(branchRow);
  }
  if (remoteControl) {
    // The machine row owns Cloud/Local moves; Remote Control keeps its switch row.
    const label = t("sessionInfo.environment.remoteControl");
    // The web's switch: a checkbox button that flips it.
    const toggle = actions.add("environment.remoteControl", () => remoteControl.set(!remoteControl.on));
    rows.push({
      id: "remoteControl",
      symbol: "cursorarrow.click",
      title: label,
      help: t("sessionInfo.environment.remoteControl.help"),
      tone: remoteControl.on ? "accent" : undefined,
      action: toggle,
      toggle: remoteControl.on,
    });
  }
  for (const grant of grants) {
    const revoke = actions.add(`environment.revoke:${grant.id}`, grant.onRemove);
    rows.push({
      id: `grant:${grant.id}`,
      symbol: "lock",
      title: grant.label,
      buttons: [{ label: t("permission.revoke"), action: revoke }],
    });
  }
  return {
    id: "environment",
    group: "about",
    title: t("rail.environment"),
    bare: true,
    open: true,
    foldable: false,
    reorderable: true,
    rows,
  };
}
