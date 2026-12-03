// Session Info's Environment, drawn by the App (EnvironmentSection.tsx): where the chat runs,
// its project, repository, branch, Remote Control, and active access grants.
// It heads the panel bare: rows only, always open.
import { MACHINE_PLACE_KEYS, machinePlaceGate, machinePlaceModes, machinePlaceOpen } from "../../hybrid/machinePlace";
import { gateAction } from "../../hybrid/blockedAction";
import type { SessionInfoCloudControl } from "../../hybrid/SessionInfoCloud";
import type { MachineCardModel } from "../../machineCardModel";
import { machineSpecsText, machineStatusDot, machineStatusWord, machineUsageRows } from "../../machineCardText";
import type { MachineChipStatus } from "../../machine/machineChipModel";
import { moveActions, runsAtName, stepKey } from "../../place/placeModel";
import type { MachineMenuEntry } from "../../machine/sessionMachineMoves";
import type { Translate } from "../../i18n";
import type { AcpmuxSnapshot } from "../../model";
import { homePath } from "../../sessionList";
import { chatProject } from "../chatFolders";
import { machineHue } from "../../machineColor";
import type { ProjectRowLook } from "../EnvironmentSection";
import { chatMachine, type ChatPlace } from "../../chatMachine";
import type { AttachedCloudRepo, PendingCloudRepo } from "../cloudRepositoryPickerModel";
import type { NativeInfoRect } from "./model";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection } from "./model";
import { nativeExternalUrl } from "./links";
import { SCREEN_SHARING_LABELS, type ScreenSharingKind } from "../screenSharing";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

const MACHINE_SYMBOLS = {
  local: "desktopcomputer",
  ssh: "server.rack",
  cloud: "cloud",
} as const;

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
  /// The machine row's menu: the composer machine chip's menu as a flat list (sessionMachineMoves.ts `machineMenuEntries`).
  machineMenu?: readonly MachineMenuEntry[];
  /// The machine's name on screen (useMachineName: never a raw id); the raw id goes to the row's tooltip.
  machineTitle?: string;
  /// A Cloud chat's machine card (useMachineCard's `model` and `wake`), the composer chip's own data.
  machineCard?: { model: MachineCardModel; wake?: () => void };
  /// The composer machine chip's status for this chat (machineChipModel.ts `machineChipStatus`, Rust's `machine_chip`):
  /// the machine row draws its word and dot, so Session Info and the chip never say two things.
  machineChip?: Pick<MachineChipStatus, "dot"> & { word?: string };
  /// The machine row's menu opened: read the machine's status again (the chip's menu does the same).
  onMachineMenuOpen?: () => void;
};

/// A native row's dot from the chip's: nothing at rest.
function dotOf(dot: MachineChipStatus["dot"]): Pick<NativeInfoRow, "dot"> {
  return dot === "none" ? {} : { dot };
}

/// The machine area under the machine row, as the web's (SessionInfoCloud.tsx `MachinePlaceStatus` and the machine
/// card): the gate's line, the chat's move (`place.move`, the composer's state) and the Cloud machine's card.
function machineAreaRows(
  cloud: SessionInfoCloudControl | undefined,
  card: EnvironmentInput["machineCard"],
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoRow[] {
  const rows: NativeInfoRow[] = [];
  const gate = machinePlaceGate(cloud?.blocked);
  if (gate)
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
  const move = cloud?.move;
  if (move && move.state !== "cancelled") {
    const can = moveActions(move);
    const buttons = [
      ...(can.cancel
        ? [{ label: t("place.move.cancel"), action: actions.add("environment.moveCancel", () => cloud?.cancel?.()) }]
        : []),
      ...(can.retry
        ? [{ label: t("place.move.retry"), action: actions.add("environment.moveRetry", () => cloud?.retry?.()) }]
        : []),
    ];
    rows.push({
      id: "place-move",
      symbol: move.direction === "toCloud" ? "icloud.and.arrow.up" : "icloud.and.arrow.down",
      title:
        move.state === "failed"
          ? t("place.move.failed")
          : move.state === "live"
            ? t("place.move.live", { to: move.to })
            : t("place.move.title", { to: move.to }),
      indent: 1,
      // The chip's steady yellow dot while it moves (no spinner, no pulse), red once it failed.
      ...(move.state === "moving"
        ? { dot: "busy" as const, progress: t("place.move.stepOf", { i: move.stepIndex + 1, n: move.stepCount }) }
        : move.state === "failed"
          ? { dot: "error" as const }
          : {}),
      subtitle:
        move.state === "failed"
          ? [move.reason, t("place.move.stillRunning", { place: runsAtName(move) })].filter(Boolean).join(" · ")
          : move.state === "moving"
            ? t(stepKey(move.step, move.direction))
            : undefined,
      tone: move.state === "failed" ? "failed" : move.state === "live" ? "done" : "running",
      ...(buttons.length ? { buttons } : {}),
    });
  }
  if (card) {
    const { model } = card;
    const specs = machineSpecsText(model.specs, t);
    rows.push({
      id: "machine-card",
      symbol: "cpu",
      title: specs ?? model.name,
      indent: 1,
      // The card's word and the chip's dot (machineStatusDot): none while Awake (no green dot at rest), steady
      // yellow while Waking, grey Asleep, red Failed. Never a green tone.
      ...(model.status ? { trailing: machineStatusWord(model.status, t) } : {}),
      ...(model.status ? dotOf(machineStatusDot(model.status)) : {}),
      ...(model.status === "failed" ? { tone: "failed" as const } : {}),
    });
    const usage = model.usage;
    // The chip card's own meters (machineUsageRows): load, memory and disk as used of total GB.
    for (const meter of machineUsageRows(usage, t))
      rows.push({
        id: `machine-card-${meter.id}`,
        title: meter.name,
        indent: 2,
        trailing: meter.value,
        ...(meter.fraction !== undefined ? { meter: meter.fraction } : {}),
      });
    if (usage.kind === "unread") {
      rows.push({ id: "machine-card-unread", title: t("machineCard.usageUnread"), indent: 2, tone: "muted" });
    }
    if (card.wake)
      rows.push({
        id: "machine-card-wake",
        symbol: "play.fill",
        title: t("machineCard.wake"),
        indent: 1,
        action: actions.add("environment.machineWake", card.wake),
      });
  }
  return rows;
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
    grants = [],
  } = input;
  const openUrl = nativeExternalUrl(onOpenUrl);
  const machine = chatMachine(summary, input.machineName, input.peerKinds, input.place);
  const branch = summary?.branch;
  const project = chatProject(summary, repository);
  const repositoryUrl = repository ? `https://github.com/${repository}` : undefined;
  const branchUrl =
    repositoryUrl && branch
      ? `${repositoryUrl}/tree/${branch.split("/").map(encodeURIComponent).join("/")}`
      : undefined;
  const rows: NativeInfoRow[] = [];
  // With AutoCloud's choices (`cloud.modes`) the machine row picks the chat's place, as the web row's
  // MachinePlace menu: its name stays, its end is the choice, and its menu offers Local, AutoCloud and Cloud.
  const placeModes = cloud?.modes?.length ? machinePlaceModes(cloud.modes) : [];
  const machinePlace =
    cloud && placeModes.length
      ? {
          trailing: t(MACHINE_PLACE_KEYS[cloud.view.pin]),
          menu: placeModes.map((pin) => ({
            label: t(MACHINE_PLACE_KEYS[pin]),
            action: actions.add(`environment.machinePlace:${pin}`, () => cloud.setPin(pin)),
            ...(machinePlaceOpen(pin, cloud.blocked) ? {} : { disabled: true }),
          })),
          menuLabel: t("place.label"),
        }
      : undefined;
  // The composer chip's menu on the row, when the page built it; else the place choices alone.
  const machineMenu = input.machineMenu?.length
    ? {
        menu: input.machineMenu.map((entry) => ({
          label: entry.label,
          action: actions.add(`environment.machine:${entry.id}`, entry.run),
          ...(entry.disabled ? { disabled: true } : {}),
        })),
        menuLabel: t("place.label"),
      }
    : undefined;
  const title = input.machineTitle ?? machine.name;
  rows.push({
    id: "machine",
    symbol: MACHINE_SYMBOLS[machine.kind],
    title: title ?? "—",
    ...(title && machine.name && title !== machine.name ? { help: machine.name } : {}),
    trailing: t(
      machine.kind === "local" ? "composer.envLocal" : machine.kind === "ssh" ? "composer.envSSH" : "composer.cloud",
    ),
    ...machinePlace,
    ...machineMenu,
    // The composer chip's status, as its row trigger (MachineChip.tsx `end`): its word (Copying, Waking, Asleep,
    // Failed...) over the place or kind, and its dot; at rest neither, so no green dot on a ready machine.
    ...(input.machineChip?.word ? { trailing: input.machineChip.word } : {}),
    ...(input.machineChip ? dotOf(input.machineChip.dot) : {}),
    // Opening the menu reads the machine again, as the chip's menu does: no stale status or pre-sleep meters.
    ...(input.onMachineMenuOpen && (machinePlace || machineMenu)
      ? { menuOpen: actions.add("environment.machineMenuOpen", input.onMachineMenuOpen) }
      : {}),
    ...(machine.kind !== "local" && machine.name ? { symbolColor: machineHue(machine.name) } : {}),
    // What a Cloud machine is and how long its files last, as the web panel's note says it
    // (EnvironmentSection.tsx, data-note="cloud-lifetime").
    ...(machine.kind === "cloud" ? { subtitle: t("cloudRepository.lifetime") } : {}),
  });
  rows.push(...machineAreaRows(cloud, machine.kind === "cloud" ? input.machineCard : undefined, actions, t));
  const cloudSession = machine.kind === "cloud" && summary?.sessionId;
  if (input.onShareScreen && input.screenShareKind) {
    rows.push({
      id: "screen-sharing",
      symbol: "display",
      title: t(SCREEN_SHARING_LABELS[input.screenShareKind]),
      action: actions.add("environment.screenSharing", input.onShareScreen),
      ...(input.screenShareNote ? { subtitle: input.screenShareNote } : {}),
    });
  }
  if (cloudSession && input.cloudRepositoryAvailable) {
    rows.push({
      id: "cloud-default",
      symbol: "cloud",
      title: t("cloudRepository.default"),
      ...(input.onOpenCloudEnvironment
        ? {
            action: actions.add("environment.cloudSettings", input.onOpenCloudEnvironment),
          }
        : {}),
    });
    if (input.onAddCloudRepository) {
      rows.push({
        id: "cloud-add-repository",
        symbol: "folder.badge.plus",
        title: t("cloudRepository.add"),
        action: actions.add("environment.cloudAddRepository", input.onAddCloudRepository),
      });
    }
    for (const repo of input.attachedCloudRepos ?? []) {
      if (repo.repo === repository) continue;
      rows.push({
        id: `cloud-repository:${repo.repo}`,
        symbol: "chevron.left.forwardslash.chevron.right",
        title: repo.repo,
        detail: repo.folder,
      });
    }
    for (const repo of input.pendingCloudRepos ?? []) {
      rows.push({
        id: `cloud-pending:${repo.repo}`,
        symbol: "arrow.triangle.branch",
        title: repo.repo,
        trailing: repo.phase ?? repo.state ?? t("cloudRepository.pending"),
        tone: "waiting",
        ...(repo.progress?.total_objects
          ? {
              subtitle: `${repo.progress.objects ?? 0}/${repo.progress.total_objects}`,
            }
          : {}),
      });
    }
  }
  if (project) {
    const parent = homePath(project.path.slice(0, project.path.lastIndexOf("/")) || "/");
    const detail =
      projectLook === "parent" && parent ? parent : projectLook === "branch" && branch ? branch : undefined;
    rows.push({
      id: "project",
      symbol: project.worktree ? "rectangle.stack" : "folder",
      title: project.name,
      ...(detail ? { detail } : {}),
      help: project.path,
      ...(onOpenFolder
        ? {
            action: actions.add("environment.openFolder", () => onOpenFolder(project.path)),
          }
        : {}),
    });
  }
  if (repository)
    rows.push({
      id: "repository",
      symbol: "chevron.left.forwardslash.chevron.right",
      title: repository,
      ...(repositoryUrl
        ? {
            action: actions.add("environment.openRepository", () => openUrl(repositoryUrl)),
          }
        : {}),
    });
  if (branch && !(projectLook === "branch" && project))
    rows.push({
      id: "branch",
      symbol: "arrow.triangle.branch",
      title: branch,
      ...(branchUrl
        ? {
            action: actions.add("environment.openBranch", () => openUrl(branchUrl)),
          }
        : {}),
    });
  if (cloud && !machinePlace) {
    // The web's Runs On menu: the row shows the choice, its menu the three in the web's order.
    const names = { auto: "composer.auto", cloud: "hybrid.pin.cloud", local: "hybrid.pin.local" } as const;
    rows.push({
      id: "runsOn",
      symbol: "cloud",
      title: t("hybrid.pin"),
      trailing: t(names[cloud.view.pin]),
      menu: (["local", "auto", "cloud"] as const).map((pin) => ({
        label: t(names[pin]),
        action: actions.add(`environment.runsOn:${pin}`, () => cloud.setPin(pin)),
      })),
      menuLabel: t("hybrid.pin"),
    });
  } else if (remoteControl) {
    // Without Keep Running or Runs On (none, or the machine row offers the choices), Remote Control keeps its row
    // until AutoCloud's share slider replaces it.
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
