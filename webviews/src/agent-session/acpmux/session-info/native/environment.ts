import { localShareShown, type LocalShareControl } from "../../hybrid/LocalShareSlider";
// Session Info's Environment, drawn by the App (EnvironmentSection.tsx): where the chat runs,
// its project, repository, branch, Remote Control, and active access grants.
// It heads the panel bare: rows only, always open.
import type { SessionInfoCloudControl } from "../../hybrid/SessionInfoCloud";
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
  /// AutoCloud's share of this Mac (hybrid/LocalShareSlider.tsx): stands in Remote Control's row.
  localShare?: LocalShareControl;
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
};

export function environmentSection(
  input: EnvironmentInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const {
    summary,
    repository,
    remoteControl,
    localShare,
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
  rows.push({
    id: "machine",
    symbol: MACHINE_SYMBOLS[machine.kind],
    title: machine.name ?? "—",
    trailing: t(
      machine.kind === "local" ? "composer.envLocal" : machine.kind === "ssh" ? "composer.envSSH" : "composer.cloud",
    ),
    ...(machine.kind !== "local" && machine.name ? { symbolColor: machineHue(machine.name) } : {}),
    // What a Cloud machine is and how long its files last, as the web panel's note says it
    // (EnvironmentSection.tsx, data-note="cloud-lifetime").
    ...(machine.kind === "cloud" ? { subtitle: t("cloudRepository.lifetime") } : {}),
  });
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
  if (localShare) {
    // The native list has no slider row yet: the web slider's value as a menu of steps, the same key.
    const shown = localShareShown(localShare.value);
    const steps = [...new Set([10, 25, 50, 75, 90, shown])].sort((a, b) => a - b);
    rows.push({
      id: "localShare",
      symbol: "gauge.with.dots.needle.50percent",
      title: t("hybrid.localShare"),
      help: t("hybrid.localShare.help"),
      trailing: t("hybrid.localShare.percent", { percent: shown }),
      menu: steps.map((percent) => ({
        label: t("hybrid.localShare.percent", { percent }),
        symbol: percent === shown ? "checkmark" : undefined,
        action: actions.add(`environment.localShare:${percent}`, () =>
          localShare.locked ? localShare.locked.onClick() : localShare.onCommit(percent),
        ),
      })),
      menuLabel: t("hybrid.localShare"),
    });
  } else if (cloud) {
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
