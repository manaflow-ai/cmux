import React, { useEffect, useMemo, useRef, useState } from "react";
import { useLocationShortcut } from "./composerControls";
import { MacBookGlyph } from "./MacBookGlyph";
import "./environmentIcon.css";
import { DeviceGlyphShapes } from "../../ui/DeviceGlyph";
import { DEVICE_GLYPH_VIEWBOX } from "../../ui/deviceGlyphPaths";
import { type DeviceKind, useDeviceKind } from "../../ui/deviceKinds";
import { Button } from "../../ui/Button";
import { COMBOBOX_VIRTUAL_AFTER, Combobox } from "../../ui/Combobox";
import { ContextMenu } from "../../ui/ContextMenu";
import { KeyHint } from "../../ui/KeyHint";
import { Popover } from "../../ui/Popover";
import { Tooltip } from "../../ui/Tooltip";
import { focusRoute } from "../../ui/focusRoute";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import { translate as t, type StringKey, usePaneLanguage } from "./i18n";
import { experimentArm } from "../../experiments/experiment";
import { cloudLastSeenLook } from "./cloudLastSeen.experiment";
import { goalUpdatedText } from "./taskGoalStripModel";
import {
  type ConnectKind,
  type Environment,
  type EnvironmentKind,
  type OffloadKind,
  type SavedEnvironment,
  environmentDigit,
  environmentForDigit,
  environmentReady,
  environmentSections,
  environmentUnavailable,
  numberedEnvironments,
  orderEnvironments,
  savedEnvironmentIsFolder,
  savedEnvironmentLabel,
  environmentPickable,
} from "./environments";
import { isCloudMachineRow, retryCloudMachines, useCloudPlan } from "./cloudMachines";
import { setCloudV2MachinePick } from "./cloudV2Machines";
import { CLOUD_PLAN_IDS, CLOUD_PLANS } from "./cloudPlans";
import { cloudGate } from "./cloudGate";
import { openAppLink, settingsLink } from "./links";
import { LockIcon } from "./GitHubIcons";
import { useLocationOpener, useLocationPopover } from "./locationPopover";
import { machineColor } from "./machineColor";
import type { PickerCard } from "./machineCardModel";
import { useRowPresence } from "./rowPresence";
import { usePointerTrail, useStableOrder, useSubmenu } from "./cascadeSubmenu";
import type { RunModeRows } from "./sandboxRun";
import {
  SECTION_LABELS,
  environmentStateLabel,
  ENVIRONMENT_SEARCH_MIN,
  groupUnavailableRows,
  type UnavailableGroup,
  useMachineRefresh,
  autoCloudCapLabels,
} from "./environmentPickerModel";
import { WithFacts, type FactsTrigger } from "./chips/FactsHoverCard";
import { AutoIcon } from "./AutoWhere";
import { useReleaseFlag } from "../../experiments/releaseFlags";

/// The Cloud row's value (cloudRun.ts): not a machine id or a list action.
const CLOUD_RUN = "\u0000cloud-run";
/// Auto's row (autoWhereModel.ts): the daemon picks where the chat runs on Send.
const AUTO_RUN = "\u0000auto-run";

/// A machine's kind, also matched by search ("ssh", "cloud").
const KIND_LABELS: Record<EnvironmentKind, StringKey> = {
  local: "composer.envLocal",
  ssh: "composer.envSSH",
  cloud: "composer.cloud",
};
/// The control's look: icon and short name, icon alone, or bordered chip (gallery variants).
export type EnvironmentFaceStyle = "label" | "icon" | "chip";

/// Which rows the list holds (ComposerContext `stripLayout`). `combined`: This Mac and Cloud, a
/// machine only once it is the pick, a new chat's Other devices (`otherDevices`), every machine
/// behind Machines… (one control for both).
/// `where`: where the chat runs, three one-line rows, This Mac, Cloud and Other devices, which opens
/// the person's own machines in place (`otherDevices`; it was Remote, which handed off to the machine
/// control, until Austin, 2026-11-12). `machines`: which machine, the person's machines
/// with no Cloud row, ready ones first, SSH and Cloud peers alike (their icon is the only mark of
/// how each connects), then Add Machine…; This Mac heads it with `includeLocal`. `run`: ChatGPT's
/// cloud toggle, "Where should this chat run?" over This Mac and Cloud. Cloud picked has no list of
/// its own: Send reuses the person's machine or makes one (Leo, 2026-11-04).
export type EnvironmentRows = "combined" | "where" | "machines" | "run";
/// How Cloud machine rows read while they are the list kept from the last launch (`cloudLastSeenAt`; cloudLastSeen.experiment.ts): dimmed under "Last seen", a per-row note, or a "Can't reach cmux Cloud" banner with Retry.
export type LastSeenLook = "dimmed-header" | "row-note" | "banner";
/// The cloud toggle's second lines (gallery arm copying ChatGPT Work; none ship, design/environment-picker.md rule 0).
export type RunRowDetails = { local: string; cloud: string };

/// The New Tab page's saved environments: in Machines… after This Mac, with Create/Edit environment on the right-click menu. A folder-only one (`savedEnvironmentIsFolder`) belongs to the composer's folder menu; picked, This Mac stays checked.
export type SavedEnvironmentRows = {
  environments: readonly SavedEnvironment[];
  /// The picked one's id: it, not a machine, is the current row.
  current?: string;
  onPick(id: string): void;
  /// A machine was picked instead: no saved environment is.
  onClear(): void;
  onCreate(): void;
  onEdit(id: string): void;
};

/// The environment picker (no longer Labs since Leo's 2026-10-30 order): where a chat runs, like Codex's "Where should this chat run?" (Leo, 2026-10-31).
/// This Mac and Cloud, one line each (Leo: "it's just a cloud button"), plus Other devices for a new chat (Austin, 2026-11-12): a count of usable own machines and a chevron opening them in place (`devices`).
/// Cloud gives a new workspace its own machine (cmux-tui cloud.startChat, #30020), so the picker never chooses one. A machine picked elsewhere is the only other row, checked.
/// Machines… on the right-click menu (`list` "machines") lists every acpmux machine and saved environment: startable first, the rest greyed with state, search from ENVIRONMENT_SEARCH_MIN. ⌥⌘1–9 pick the first nine startable ones, even with the composer focused.
/// Setup actions (New Cloud Machine…, Open Cloud…, SSH…, Add Machine…, Connect Phone…, Create/Edit environment) are also on the right-click menu.
/// A started chat lists only where it runs and its move (`offload`).
/// A new chat with `runMode` (hq#3367) also offers Sandboxed as Cloud's other face, with no row: shown while ⌥ is held or it is picked.
/// With cmux Cloud off by release flag (`cloudRelease`) the picker is This Mac and the person's own machines: no Cloud
/// or Sandboxed run, no Cloud machines, sign-in, Move to Cloud or saved Environments. The machine a started chat
/// already runs on stays listed, so that chat still reads where it runs.
export function EnvironmentPicker(props: Parameters<typeof EnvironmentPickerRows>[0]) {
  const cloudOn = useReleaseFlag("cloudRelease");
  if (cloudOn) return <EnvironmentPickerRows {...props} />;
  const { onConnect } = props;
  return (
    <EnvironmentPickerRows
      {...props}
      environments={props.environments.filter(
        (environment) => environment.kind !== "cloud" || environment.id === props.current,
      )}
      onConnect={onConnect ? (kind) => (CLOUD_CONNECT_KINDS.has(kind) ? undefined : onConnect(kind)) : undefined}
      cloudSignedIn={undefined}
      saved={undefined}
      runMode={undefined}
      offload={props.offload === "move" ? undefined : props.offload}
      moveTargets={props.moveTargets?.filter((target) => target.kind !== "cloud")}
      cloudDevices={false}
      cloudLastSeenAt={undefined}
      cloudOff
    />
  );
}

/// The connect choices that reach cmux Cloud: none run while it is off by release flag.
const CLOUD_CONNECT_KINDS: ReadonlySet<ConnectKind> = new Set(["cloud", "cloudSignIn", "cloudPage", "move"]);

function EnvironmentPickerRows({
  label,
  menu,
  value,
  face,
  environments,
  current,
  onPick,
  onConnect,
  cloudSignedIn,
  saved,
  onOpen,
  offload,
  onOffload,
  offloadReason,
  moveTargets,
  onMoveTo,
  runMode,
  closeOnTrustAsk = false,
  faceStyle = "label",
  rows: listRows = "combined",
  includeLocal = true,
  digits = true,
  setupMenu = true,
  ownOnly = false,
  runDetails,
  unavailableGroup = "collapsed",
  unavailableExpanded = false,
  card,
  otherDevices = false,
  cloudDevices = false,
  cloudLastSeenAt,
  lastSeenLook,
  cloudOff = false,
}: {
  label: string;
  /// The name automation opens it by (`openPicker`).
  menu: string;
  /// The current environment's name, used as accessible name and tooltip since a narrow strip shows only the icon.
  value: string;
  face: React.ReactNode;
  environments: Environment[];
  current: string;
  onPick(id: string): void;
  onConnect?(kind: ConnectKind): void;
  /// The app's Cloud account state (`cloudMachine.list` signedIn). Only an explicit false shows Sign in for Cloud (also on the right-click menu); undefined keeps the row as Cloud, never claiming signed-out.
  cloudSignedIn?: boolean;
  saved?: SavedEnvironmentRows;
  /// Fired on open and every few seconds while open: the host rereads machines so statuses are current.
  onOpen?(): void;
  /// A started chat's move, run by `onOffload`.
  offload?: OffloadKind;
  onOffload?(kind: OffloadKind): void;
  /// Why the move would refuse now (no first message yet): the row is greyed, says why, and a pick does nothing.
  offloadReason?: string;
  /// A started chat's Move to… (Leo, 2026-11-10: "the whole \"move to cloud\" deserves a proper \"move to other cloud\" ... and \"move to local\""): this Mac and every Cloud machine but its own. With two or more, or one `offload` does not cover, the row is Move to…, opening its own list; a pick runs `onMoveTo` with its id.
  moveTargets?: readonly MoveTarget[];
  onMoveTo?(id: string): void;
  /// A started Cloud chat's machine card (MachineCard.tsx): the popover opens on it, then its rows (Wake machine), then Continue on targets, replacing the machine's own row and Move to….
  card?: PickerCard;
  /// A new chat's Run as (hq#3367): Persistent or Sandboxed (first message runs once on a throwaway Cloud VM).
  runMode?: RunModeRows;
  /// A trust question blocks, so close an open destination menu to keep its actions clickable.
  closeOnTrustAsk?: boolean;
  /// How the control draws (EnvironmentFaceStyle): icon and short name (default), icon alone, or bordered chip.
  faceStyle?: EnvironmentFaceStyle;
  /// Which rows the list holds (EnvironmentRows); default `combined`.
  rows?: EnvironmentRows;
  /// `machines`: This Mac heads the list.
  includeLocal?: boolean;
  /// Whether this control owns ⌥⌘1–9 (one per strip; digits count the full list so a digit names the same machine everywhere).
  digits?: boolean;
  /// Whether this control has the right-click setup menu (one per strip).
  setupMenu?: boolean;
  /// `machines`: only the person's own (SSH) machines; Cloud machines are behind Machines….
  ownOnly?: boolean;
  /// `run`: a second line under This Mac and Cloud (gallery only).
  runDetails?: RunRowDetails;
  /// How a machine list shows machines acpmux cannot reach (`collapsed` ships; gallery seam).
  unavailableGroup?: UnavailableGroup;
  /// Gallery seam: the Unavailable group starts open.
  unavailableExpanded?: boolean;
  /// `combined`, new chat that can still choose where it runs: Other devices after Cloud, opening the person's own non-Cloud machines in place, then Add Machine… (Austin, 2026-11-12). Needs `onConnect`; a started chat gets its move instead.
  otherDevices?: boolean;
  /// Other devices also lists Cloud machines, so the Where control alone picks a machine (the user, 2026-11-24: three pickers, "folder, (local, cloud or autocloud or machine), environment"); no machine chip.
  cloudDevices?: boolean;
  /// When the server last answered for the shown Cloud machines, while they are the list kept from the last launch (cloudMachines.ts `lastSeenAt`); absent once a fresh list lands.
  cloudLastSeenAt?: number;
  /// How those rows read meanwhile (LastSeenLook); default `dimmed-header`.
  lastSeenLook?: LastSeenLook;
  /// cmux Cloud is off by release flag (`EnvironmentPicker`): the right-click menu has no Cloud setup rows.
  cloudOff?: boolean;
}) {
  const lang = usePaneLanguage();
  const cloudPlan = useCloudPlan();
  // Cloud only for a person the app has signed in, on a plan (cloudGate.ts): a pick otherwise signs in, or opens
  // Settings > Cloud's plans, and never chooses Cloud. Sandboxed runs on Cloud too, so it takes the same gate.
  const gate = cloudGate(cloudSignedIn, cloudPlan);
  // Pricing off by release flag: a person on no plan finds Cloud held, with no Upgrade pill or plans to open.
  const pricingOn = useReleaseFlag("pricingRelease");
  const cloudHeld = () => {
    if (gate === "signIn") {
      onConnect?.("cloudSignIn");
      return true;
    }
    if (gate === "plan") {
      if (pricingOn) openAppLink(settingsLink("cloud"));
      return true;
    }
    return false;
  };
  const lastSeenStyle = lastSeenLook ?? experimentArm(cloudLastSeenLook);
  // Retry's fresh read is in flight (banner reads Checking cmux Cloud…).
  const [retrying, setRetrying] = useState(false);
  // A picked saved environment is the current row, so every machine row is a change; a folder-only one leaves This Mac current.
  const listedSaved = useMemo(
    () => (saved?.environments ?? []).filter((environment) => !savedEnvironmentIsFolder(environment)),
    [saved?.environments],
  );
  const currentRow =
    saved?.current !== undefined && listedSaved.some((environment) => environment.id === saved.current)
      ? SAVED + saved.current
      : current;
  const [query, setQuery] = useState("");
  // Whether the Unavailable group is open; closes with the list.
  const [showUnavailable, setShowUnavailable] = useState(unavailableExpanded);
  // When the list last opened: unavailability is read then, so no row moves in or out of the group while open.
  const [openedAt, setOpenedAt] = useState(() => Date.now());
  const [listOpen, setListOpen] = useState(false);
  // Which list is open: main, machines, a started chat's Move to… targets, or Other devices.
  const [list, setListOnly] = useState<PickerList>("main");
  // Lists opened on the way here, so an in-place list can go back (Leo 2026-11-24: "i cant click back"): its heading row, or ← with no search, returns.
  const [trail, setTrail] = useState<readonly PickerList[]>([]);
  const setList = (next: PickerList) => {
    setTrail(next === "main" ? [] : (before) => [...before, list]);
    setListOnly(next);
  };
  const back = () => {
    closeDevices(false);
    setQuery("");
    setListOnly(trail.at(-1) ?? "main");
    setTrail((before) => before.slice(0, -1));
  };
  // Other devices opens beside the main list, and Agent machines beside Other devices, like macOS submenus
  // (cascadeSubmenu.ts; Leo 2026-12-10: "i think it should just open up to the side of this? and it shuoldn't
  // stretch the base menu after opening"; Leo 2026-11-24: "The list opens to the side like a normal macOS menu, with
  // search at the top, and the main menu stays open and clickable. Back is just moving the mouse back, and ← works
  // too."). The list each opens from keeps its rows, size and place. `focus`: opened by keys or press, so the side
  // list's search takes the keys; pointer rest leaves focus alone, like a Mac submenu.
  const devicesSide = useSubmenu("the person opened Other devices");
  const agentsSide = useSubmenu("the person opened the agent machines list");
  const mainInput = useRef<HTMLInputElement>(null);
  const mainHighlighted = useRef<string | undefined>(undefined);
  const devicesHighlighted = useRef<string | undefined>(undefined);
  // Where the current press landed, read before any of the picker's popups takes it as a press outside (all listen
  // on the document): a press in one of its lists closes none of the others.
  const pressTarget = useRef<Element | null>(null);
  const pressInLists = () => pressTarget.current?.closest(".acpmux-env-popover") != null;
  // ← (or the pointer moving back) closes a side list; the keys go back to the list it opened from.
  const closeAgents = (refocus: boolean) => {
    agentsSide.close();
    if (refocus)
      focusRoute(
        devicesSide.input.current ?? mainInput.current,
        "person",
        "the person went back from the agent machines list",
      );
  };
  const closeDevices = (refocus: boolean) => {
    agentsSide.close();
    devicesSide.close();
    if (refocus) focusRoute(mainInput.current, "person", "the person went back from Other devices");
  };
  const trigger = useRef<HTMLButtonElement>(null);
  const escaped = useRef(false);
  const { control, anchor, open, setOpen: setPopoverOpen, side, flip } = useLocationPopover();
  // Read the time in the render that opens the list and group rows by it there, so a machine that crossed UNAVAILABLE_AFTER_MS while closed is never drawn then shrunk (rowPresence.ts animates rows leaving an open list).
  const openingAt = open && !listOpen ? Date.now() : undefined;
  if (open !== listOpen) {
    setListOpen(open);
    if (openingAt !== undefined) setOpenedAt(openingAt);
  }
  const groupedAt = openingAt ?? openedAt;
  const setOpen = (next: boolean) => {
    if (next && closeOnTrustAsk) return;
    setPopoverOpen(next);
  };
  // Whether Base UI's highlighted row is its own pick (on open): with no search, that row draws no highlight, so the check alone shows the current machine and highlight means hover or arrows (Austin 2026-11-02: "This highlighting needs some fix").
  const [highlightAuto, setHighlightAuto] = useState(true);
  const reset = () => {
    setQuery("");
    setList("main");
    agentsSide.close();
    devicesSide.close();
    setHighlightAuto(true);
    setShowUnavailable(unavailableExpanded);
  };
  const press = usePopoverTrigger(open, (next) => {
    setOpen(next);
    if (!next) reset();
  });
  useLocationOpener(menu, () => setOpen(true));
  const shortcut = useLocationShortcut(menu);
  useEffect(() => {
    if (!closeOnTrustAsk || !open) return;
    setPopoverOpen(false);
    setQuery("");
    setList("main");
  }, [closeOnTrustAsk, open, setPopoverOpen]);
  // Sandboxed or Cloud picked: no machine row is checked; a machine pick returns to Persistent.
  const sandboxed = runMode?.mode === "sandboxed";
  const clouded = runMode?.mode === "cloud";
  // Auto picked: no other row is checked until the daemon says where (autoWhereModel.ts).
  const auto = runMode?.auto;
  const autoPicked = auto?.picked === true;
  const checkedRow = sandboxed || clouded || autoPicked ? undefined : currentRow;
  const persistent = () => {
    if (autoPicked) auto?.onPick(false);
    if (runMode && runMode.mode !== "persistent") runMode.onMode("persistent");
  };
  // ⌥ held while open shows Cloud's other face, like a Mac menu alternate; ⌥ already held at trigger press counts too.
  const [alternate, setAlternate] = useState(false);
  const altAtPress = useRef(false);
  const offersSandbox = runMode !== undefined && runMode.sandbox !== false;
  useEffect(() => {
    if (!open || !offersSandbox) return;
    setAlternate(altAtPress.current);
    const onKey = (event: KeyboardEvent | PointerEvent) => setAlternate(event.altKey);
    const onBlur = () => setAlternate(false);
    // ui-allow: ⌥ shows a menu row's alternate while open, like a Mac menu.
    window.addEventListener("keydown", onKey, true);
    window.addEventListener("keyup", onKey, true);
    window.addEventListener("pointermove", onKey, true);
    window.addEventListener("blur", onBlur);
    return () => {
      window.removeEventListener("keydown", onKey, true);
      window.removeEventListener("keyup", onKey, true);
      window.removeEventListener("pointermove", onKey, true);
      window.removeEventListener("blur", onBlur);
      altAtPress.current = false;
      setAlternate(false);
    };
  }, [open, offersSandbox]);
  const ordered = useMemo(() => orderEnvironments(environments), [environments]);
  const sections = useMemo(() => environmentSections(environments), [environments]);
  const isLocalId = (id: string) => sections.get(id) === "local";
  const isLocal = (environment: Environment) => isLocalId(environment.id);
  const numbers = useMemo(
    () => new Map(numberedEnvironments(environments).map((environment, index) => [environment.id, index + 1])),
    [environments],
  );
  // Only the machine list searches, and only when long (Leo, 2026-10-31): a few machines read at a glance.
  const machineList = list === "machines" || listRows === "machines";
  // Other devices: the person's own machines (neither This Mac nor Cloud; the machine control's `ownOnly`), in list order. Third row in Where; in combined only where a machine can be added.
  const offersDevices = otherDevices && (listRows === "where" || (listRows === "combined" && onConnect !== undefined));
  const devices = useMemo(
    () =>
      offersDevices
        ? orderEnvironments(environments).filter(
            (environment) =>
              sections.get(environment.id) !== "local" &&
              (cloudDevices || (environment.kind !== "cloud" && !isCloudMachineRow(environment))),
          )
        : [],
    [offersDevices, cloudDevices, environments, sections],
  );
  // Its row's count: machines a chat can start on now, including ones still dialing.
  const ownReady = devices.filter(
    (environment) => !isCloudDevice(environment) && environmentPickable(environment),
  ).length;
  const devicesReady = ownReady || devices.filter((environment) => environmentPickable(environment)).length;
  // Other devices keeps own machines in its list; only agent machines (acpmux `group: agent`, or a numbered pool by name: environmentSections) sit behind one row opening to the side. Main list stays This Mac, AutoCloud, Cloud, Other devices (Leo 2026-11-27: "just bring it back to this mac / autocloud / cloud / remote or whatever it was before").
  // The person's own Cloud machines (live or kept, last seen) are theirs, not agent machines: environmentSections files
  // them as "fleet" for its section order, but Other devices lists them inline (`cloudDevices`, the user 2026-11-24;
  // Leo 2026-11-26: "Only the 47 agent machines cascade").
  const isAgentMachine = (environment: Environment) =>
    sections.get(environment.id) === "fleet" && environment.kind !== "cloud" && !isCloudMachineRow(environment);
  const ownDevices = useMemo(
    () => devices.filter((environment) => !isAgentMachine(environment)),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- isAgentMachine reads only sections
    [devices, sections],
  );
  const agentMachines = useMemo(
    () => devices.filter((environment) => isAgentMachine(environment)),
    [devices, sections],
  );
  const agentsReady = agentMachines.filter((environment) => environmentPickable(environment)).length;
  const agentWords = useMemo(
    () => agentsSide.query.trim().toLowerCase().split(/\s+/).filter(Boolean),
    [agentsSide.query],
  );
  const devicesWords = useMemo(
    () => devicesSide.query.trim().toLowerCase().split(/\s+/).filter(Boolean),
    [devicesSide.query],
  );
  // Other devices' search shows once its list is long, as the machine list's does.
  const devicesSearchable = devices.length >= ENVIRONMENT_SEARCH_MIN;
  const searchable = machineList && environments.length + listedSaved.length >= ENVIRONMENT_SEARCH_MIN;
  const words = useMemo(() => query.trim().toLowerCase().split(/\s+/).filter(Boolean), [query]);
  // The field names what the list holds: devices, machines, or (with saved environments listed) environments.
  const searchKey: StringKey =
    list === "machines" && listedSaved.length > 0 ? "composer.environmentSearch" : "composer.machineSearch";
  // What search matches on a machine row: its name, section and how it connects.
  const searchText = (environment: Environment) =>
    `${environment.label} ${t(SECTION_LABELS[sections.get(environment.id) ?? "fleet"])} ${t(KIND_LABELS[environment.kind])}`;
  const shown = useMemo(
    () => ordered.filter((environment) => matches(words, searchText(environment))),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- searchText reads only sections
    [ordered, sections, words],
  );
  // Each saved environment's name (savedEnvironmentLabel); one that would read like a machine's row ("cmux16", no folder) says it is saved.
  const savedLabels = useMemo(() => {
    const machineNames = new Set(environments.map((environment) => environment.label.toLowerCase()));
    return new Map(
      listedSaved.map((environment) => {
        const label = savedEnvironmentLabel(environment);
        return [
          environment.id,
          machineNames.has(label.toLowerCase()) ? `${label} · ${t("composer.envSaved")}` : label,
        ] as const;
      }),
    );
  }, [environments, listedSaved]);
  // Saved environments first, ordered by name, machine and Saved section name.
  const savedShown = useMemo(
    () =>
      listedSaved.filter((environment) =>
        matches(words, `${savedLabels.get(environment.id) ?? environment.name} ${t("composer.envSaved")}`),
      ),
    [listedSaved, savedLabels, words],
  );
  // Each shown row's environment and place in the list.
  const positions = useMemo(
    () => new Map(shown.map((environment, index) => [environment.id, { environment, index }])),
    [shown],
  );
  // Every machine by id, as a row draws it whichever list (and search) shows it.
  const byId = useMemo(() => new Map(ordered.map((environment) => [environment.id, { environment }])), [ordered]);
  // The list is two rows, as Codex's "Where should this chat run?" (Leo, 2026-10-31: "Just a little
  // cloud icon or the selection", then "we ideally also can just hide the machines too and
  // it's just a cloud button"): This Mac and Cloud. No machine list, no section headers and no
  // second lines. A new chat also has Other devices after Cloud (Austin, 2026-11-12, changing that
  // ruling: "Other devices" with a count and a chevron, as another product's "Run on" menu has it),
  // whose own list gives each machine a second line saying how it connects. The other machines are
  // Machines… on the control's right-click menu
  // (`moreActions`), with the setup actions (New Cloud Machine…, Open Cloud…, SSH…, Add Machine…,
  // Connect Phone…, Create and Edit environment), which also stay in the command palette, the File
  // menu, Settings > Devices and the Cloud page. A started chat's list is where it runs and its one
  // move.
  const editing = saved?.current;
  type Action = {
    value: string;
    text: string;
    kind: "local" | "cloud";
    run(): void;
    signsIn?: true;
    /// Why the row runs nothing now: greyed, with this under its name.
    reason?: string;
    /// A machine card row's own icon.
    icon?: React.ReactNode;
  };
  // Move to…: targets as their own list. A target the single move row already covers (Bring Back Local's This Mac, Move to Cloud's only machine) stays that row.
  const targets = onMoveTo ? (moveTargets ?? []) : [];
  const covered =
    targets.length === 1 &&
    offload !== undefined &&
    (offload === "bringBack" ? targets[0]?.kind === "local" : targets[0]?.kind === "cloud");
  const opensMoves = targets.length > 0 && !covered;
  const targetActions: Action[] = opensMoves
    ? targets.map((target) => ({
        value: MOVE_TO + target.id,
        text: target.kind === "local" ? t("composer.thisMac") : target.label,
        kind: target.kind,
        run: () => onMoveTo?.(target.id),
        ...(target.reason ? { reason: target.reason } : {}),
      }))
    : [];
  const move: Action | undefined = opensMoves
    ? { value: MOVE_MENU, text: t("composer.moveToMenu"), kind: "cloud", run: () => undefined }
    : offload && onOffload
      ? {
          value: ACTION + offload,
          text: t(offload === "move" ? "composer.moveToCloud" : "composer.bringBackLocal"),
          kind: offload === "move" ? "cloud" : "local",
          run: () => onOffload(offload),
          ...(offloadReason ? { reason: offloadReason } : {}),
        }
      : undefined;
  // Move to…'s list opens with where the chat runs now, checked (picking it only closes); a machine card already names it, so Continue on rows are targets alone.
  const here: Action | undefined = opensMoves
    ? {
        value: MOVE_HERE,
        text: value,
        kind: sections.get(current) === "local" ? "local" : "cloud",
        run: () => undefined,
      }
    : undefined;
  // Move to…'s list: where the chat is now, each target, nothing else (Escape closes it).
  const moveRows = [...(here ? [here.value] : []), ...targetActions.map((action) => action.value)];
  // Cloud: where a chat runs off this Mac. A new chat with `runMode` picks it as where it runs
  // (cloudRun.ts: the app picks and sizes the machine, CLOUD_RUN); elsewhere it only shows where the
  // chat runs, and a pick makes nothing (cmux#47677: it once ran New Cloud Machine).
  // New Cloud Machine… stays in the right-click menu.
  // Cloud and Sign in for Cloud are one row, never two (Leo, 2026-11-07: "The thing becomes just one state instead of rapidly
  // switching to another"). Only once the app says signed out does it read Sign in for Cloud, which
  // signs in only (#27973). Signed in, or before any answer (cloudMachines.ts), it is Cloud (Leo:
  // "that shouldn't be showing by default"). Its value never changes, so a late answer swaps the
  // words in place (RowSwap), not the rows. A new chat's list has no sign-in row: Send signs in first
  // (cloudRun.ts `signedIn`); Sign in for Cloud stays on the right-click menu.
  const onCloudNow = environments.find((environment) => environment.id === current)?.kind === "cloud";
  const cloud: Action | undefined =
    onConnect && runMode === undefined
      ? cloudSignedIn !== false
        ? onCloudNow
          ? { value: ACTION + "cloud", text: t("composer.cloud"), kind: "cloud", run: () => undefined }
          : undefined
        : {
            value: ACTION + "cloud",
            text: t("composer.cloudSignIn"),
            kind: "cloud",
            run: () => onConnect("cloudSignIn"),
            signsIn: true,
          }
      : undefined;
  const cloudRow = runMode !== undefined ? CLOUD_RUN : cloud?.value;
  // Auto sits between This Mac and Cloud in a new chat's rows when the page offers it (cmux#51731).
  const autoRows = auto ? [AUTO_RUN] : [];
  // Which machine's and Other devices' lists end with Add Machine….
  const addMachine: Action | undefined =
    (listRows === "machines" || offersDevices) && onConnect
      ? {
          value: ACTION + "addMachine",
          text: t("composer.addMachine"),
          kind: "local",
          run: () => onConnect("addMachine"),
        }
      : undefined;
  // The machine card's rows (Wake machine), then Continue on: the move targets.
  const cardActions: Action[] = (card?.actions ?? []).map((action) => ({
    value: CARD + action.id,
    text: action.text,
    kind: "cloud",
    run: action.run,
    icon: action.icon,
  }));
  const continueOn: Action[] = card ? (opensMoves ? targetActions : move ? [move] : []) : [];
  // Other devices: shown whenever a new chat can add a machine, even with none listed, so people
  // find where machines go; it opens their list in place.
  const devicesMenu: Action | undefined = offersDevices
    ? { value: DEVICES_MENU, text: t("composer.otherDevices"), kind: "local", run: () => undefined }
    : undefined;
  const actions: Action[] = [
    ...cardActions,
    ...(move ? [move] : []),
    ...(here ? [here] : []),
    ...targetActions,
    ...(cloud ? [cloud] : []),
    ...(devicesMenu ? [devicesMenu] : []),
    ...(addMachine ? [addMachine] : []),
  ];
  // The right-click menu; rebuilt each render since it is small and reads the open state.
  const moreActions = (() => {
    const items: { id: string; label: string; onSelect(): void }[] = [];
    if (!setupMenu) return items;
    // Every machine and saved environment, as a list of its own.
    if (environments.some((environment) => !isLocalId(environment.id)) || listedSaved.length > 0)
      items.push({
        id: "machines",
        label: t("composer.machinesList"),
        onSelect: () => {
          setQuery("");
          setList("machines");
          setOpen(true);
        },
      });
    if (onConnect) {
      if (cloudSignedIn === false)
        items.push({ id: "cloudSignIn", label: t("composer.cloudSignIn"), onSelect: () => onConnect("cloudSignIn") });
      for (const [kind, key] of [
        ["cloud", "composer.newCloudMachine"],
        ["cloudPage", "composer.openCloud"],
        ["ssh", "composer.connectSSH"],
        ["addMachine", "composer.addMachine"],
        ["phone", "composer.connectPhone"],
      ] as const) {
        const cloudKind = kind === "cloud" || kind === "cloudPage";
        if (cloudKind && cloudOff) continue;
        items.push({
          id: kind,
          label: t(key),
          onSelect: () => (cloudKind && gate === "signIn" ? onConnect("cloudSignIn") : onConnect(kind)),
        });
      }
    }
    if (saved) {
      items.push({ id: "create", label: t("environment.create"), onSelect: saved.onCreate });
      if (editing !== undefined)
        items.push({ id: "edit", label: t("environment.edit"), onSelect: () => saved.onEdit(editing) });
    }
    return items;
  })();
  // The main list: This Mac, the picked machine or saved environment if neither This Mac nor a new
  // Cloud machine (so the pick is never hidden), a started chat's move, Cloud, and a new chat's Other devices.
  const pickedOther =
    checkedRow !== undefined && !isLocalId(checkedRow) && (positions.has(checkedRow) || checkedRow.startsWith(SAVED))
      ? checkedRow
      : undefined;
  const main = card
    ? [...cardActions, ...continueOn].map((action) => action.value)
    : [
        ...ordered.filter(isLocal).map((environment) => environment.id),
        ...autoRows,
        ...(pickedOther ? [pickedOther] : []),
        ...(move ? [move.value] : []),
        ...(cloudRow ? [cloudRow] : []),
        ...(devicesMenu ? [devicesMenu.value] : []),
      ];
  // Machines acpmux cannot reach for long sit behind the Unavailable row (Leo, 2026-11-09:
  // "drop retired and unreachable machines from the list, or group them at the bottom").
  const unavailableRow = (value: string) => {
    const environment = byId.get(value)?.environment;
    return (
      environment !== undefined && !isCloudMachineRow(environment) && environmentUnavailable(environment, groupedAt)
    );
  };
  const grouped = (rows: readonly string[], tail: readonly string[], searching = words.length > 0) =>
    groupUnavailableRows({
      rows,
      actions: tail,
      unavailable: unavailableRow,
      ...(checkedRow !== undefined ? { kept: checkedRow } : {}),
      searching,
      group: unavailableGroup,
      toggle: UNAVAILABLE,
      expanded: showUnavailable,
    });
  // Machines…: every machine, This Mac first, and New Tab's saved environments, as the search keeps them.
  const machinesGrouped = grouped(
    [
      ...shown.filter(isLocal).map((environment) => environment.id),
      ...savedShown.map((environment) => SAVED + environment.id),
      ...shown.filter((environment) => !isLocal(environment)).map((environment) => environment.id),
    ],
    [],
  );
  // Where: This Mac, Auto, Cloud, Other devices (checked for any other machine or saved
  // environment). The cloud toggle: This Mac and Cloud. A Cloud machine pick is Cloud's.
  const checkedKind = ordered.find((environment) => environment.id === checkedRow)?.kind;
  // With Cloud machines under Other devices, a specific one checks that row, not Cloud.
  const cloudChecked = clouded || (listRows === "where" && checkedKind === "cloud" && !cloudDevices);
  // A saved environment on this Mac is This Mac's row in the Where list.
  const savedLocal =
    listRows === "where" &&
    checkedRow?.startsWith(SAVED) === true &&
    saved?.environments.find((environment) => SAVED + environment.id === checkedRow)?.kind === "local";
  const anotherPicked = checkedRow !== undefined && !isLocalId(checkedRow) && !cloudChecked && !savedLocal;
  const where = [
    ...ordered.filter(isLocal).map((environment) => environment.id),
    ...autoRows,
    ...(cloudRow ? [cloudRow] : []),
    ...(devicesMenu ? [devicesMenu.value] : []),
  ];
  // Which machine: connected first, then dialing (drawn the same), then greyed; no Cloud row;
  // Add Machine… last. Saved environments stay behind Machines….
  const readyFirst = (items: Environment[]) => [
    ...items.filter(environmentReady),
    ...items.filter((environment) => !environmentReady(environment) && environmentPickable(environment, groupedAt)),
    ...items.filter((environment) => !environmentPickable(environment, groupedAt)),
  ];
  const choicesGrouped = grouped(
    [
      ...(includeLocal ? shown.filter(isLocal).map((environment) => environment.id) : []),
      ...readyFirst(
        shown.filter((environment) => !isLocal(environment) && !(ownOnly && environment.kind === "cloud")),
      ).map((environment) => environment.id),
    ],
    addMachine && words.length === 0 ? [addMachine.value] : [],
  );
  // Other devices' list: ready first, the rest greyed with their state (long-down ones under
  // Unavailable), as its own search keeps them; Add Machine… last.
  // With no search, agent machines sit behind their row, whose list opens to the side.
  // The person's own devices (their Macs, SSH machines) lead; Cloud machines (a Cloud chat's VM, kept or live) follow
  // as their own category under a heading, never mixed in as if they were devices (Austin, 2026-12-07: "these are
  // not my other devices these are all the cloud machines ... prioritize the other devices that the user has first").
  const deviceRows = (devicesWords.length === 0 ? ownDevices : devices).filter((environment) =>
    matches(devicesWords, searchText(environment)),
  );
  const devicesGrouped = grouped(
    [
      ...readyFirst(deviceRows.filter((environment) => !isCloudDevice(environment))),
      ...readyFirst(deviceRows.filter(isCloudDevice)),
    ].map((environment) => environment.id),
    devicesWords.length === 0
      ? [...(agentMachines.length > 0 ? [AGENTS_MENU] : []), ...(addMachine ? [addMachine.value] : [])]
      : [],
    devicesWords.length > 0,
  );
  // While open, a status landing never moves a row (Leo 2026-12-10: "there's a few weird layout shifts taht jitter
  // it"): rows keep the order the list first showed until its search changes (useStableOrder).
  const deviceList = useStableOrder(devicesGrouped.rows, open && devicesSide.state !== undefined, devicesSide.query);
  // Each category's heading sits on its first row as shown. Your devices is headed only when Cloud machines follow it.
  const deviceSections = useMemo(() => {
    const heads = new Map<string, string>();
    if (!devicesSide.state) return heads;
    const firstCloud = deviceList.find((value) => {
      const environment = byId.get(value)?.environment;
      return environment !== undefined && isCloudDevice(environment);
    });
    const firstOwn = deviceList.find((value) => {
      const environment = byId.get(value)?.environment;
      return environment !== undefined && !isCloudDevice(environment);
    });
    if (firstCloud !== undefined) {
      if (firstOwn !== undefined) heads.set(firstOwn, t("composer.yourDevices"));
      heads.set(firstCloud, t("composer.cloudMachines"));
    }
    return heads;
  }, [devicesSide.state, deviceList, byId]);
  // The agent machines' list: ready first, the rest greyed with their state, kept by its own search
  // (name and how each connects).
  const agentRows = readyFirst(
    agentMachines.filter((environment) =>
      matches(agentWords, `${environment.label} ${t(KIND_LABELS[environment.kind])}`),
    ),
  ).map((environment) => environment.id);
  const agentList = useStableOrder(
    agentRows,
    open && devicesSide.state !== undefined && agentsSide.state !== undefined,
    agentsSide.query,
  );
  const agentPicked = checkedRow !== undefined && agentMachines.some((environment) => environment.id === checkedRow);
  const machineChoices = choicesGrouped.rows;
  const machines = machinesGrouped.rows;
  const unavailableCount = listRows === "machines" && list === "main" ? choicesGrouped.count : machinesGrouped.count;
  const suggestions =
    list === "moves"
      ? moveRows
      : listRows === "machines" && list === "main"
        ? machineChoices
        : machineList
          ? machines
          : listRows === "where" || listRows === "run"
            ? listRows === "run"
              ? [
                  ...ordered.filter(isLocal).map((environment) => environment.id),
                  ...autoRows,
                  ...(cloudRow ? [cloudRow] : []),
                ]
              : where
            : main;
  // Rows as they settle while open (rowPresence.ts): it opens with final rows, and rows the data
  // adds or drops grow or shrink in place. Another list or a search replaces rows at once.
  const presence = useRowPresence(
    suggestions,
    open,
    `${list}\u0001${query}`,
    (value) => actions.find((action) => action.value === value)?.text ?? "",
  );
  // A list long enough that the Combobox mounts only visible rows (COMBOBOX_VIRTUAL_AFTER): rows
  // no longer size the popover, which would shrink and cut names off, so it takes its widest size.
  // Counted before the search so typing never changes it.
  const windowed =
    (machineList ? environments.length + listedSaved.length : presence.rows.length) > COMBOBOX_VIRTUAL_AFTER;
  // A leaving row draws as it last drew: its machine or action may be gone.
  const drawn = useRef(new Map<string, React.ReactNode>());
  // Cloud's row shows Sandboxed while ⌥ is held (or, once picked, until it is).
  const sandboxFace = offersSandbox && sandboxed !== alternate;
  // The kept list's Cloud rows (cloudLastSeenAt) and their age, in the pane's language.
  const lastSeenWhen = cloudLastSeenAt !== undefined ? goalUpdatedText(Date.now(), cloudLastSeenAt, lang) : undefined;
  const keptCloudRow = (value: string) => {
    const environment = byId.get(value)?.environment;
    return lastSeenWhen !== undefined && environment !== undefined && isCloudMachineRow(environment);
  };
  // The first heads the caption (dimmed-header); any shows the banner.
  const firstKeptRow = lastSeenWhen !== undefined ? suggestions.find(keptCloudRow) : undefined;

  const latest = useRef({ ordered, current: checkedRow, onPick, persistent });
  latest.current = { ordered, current: checkedRow, onPick, persistent };
  useMachineRefresh(open, onOpen);

  const close = () => {
    setOpen(false);
    reset();
    if (escaped.current) trigger.current?.focus();
    escaped.current = false;
  };
  // Picking the already chosen environment changes nothing, so the prompt takes focus back.
  const focusPrompt = () => {
    const scope = control.current?.closest(".acpmux-composer, .nt-composer");
    scope?.querySelector<HTMLElement>("textarea, [contenteditable='true']")?.focus();
  };
  const focusPromptRef = useRef(focusPrompt);
  focusPromptRef.current = focusPrompt;
  const closeRef = useRef(close);
  closeRef.current = close;
  // ⌥⌘1–9: while the list is open or focus is in the composer this picker heads.
  const openRef = useRef(open);
  openRef.current = open;
  useEffect(() => {
    if (!digits) return;
    const onKey = (event: KeyboardEvent) => {
      const digit = environmentDigit(event);
      if (digit === undefined) return;
      const scope = control.current?.closest(".acpmux-composer, .nt-composer");
      const active = document.activeElement;
      if (!openRef.current && !(scope && active && scope.contains(active))) return;
      const environment = environmentForDigit(latest.current.ordered, digit);
      // A digit that changes nothing in a closed picker stays the app's (a keymap may bind ⌥⌘1–9).
      if (!environment || (!openRef.current && environment.id === latest.current.current)) return;
      event.preventDefault();
      event.stopPropagation();
      if (openRef.current) closeRef.current();
      latest.current.persistent();
      if (environment.id !== latest.current.current) latest.current.onPick(environment.id);
      else focusPromptRef.current();
    };
    // ui-allow: ⌥⌘1–9 pick an environment while the list is open or the composer has focus, like an app menu key.
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [control, digits]);

  // The row Base UI highlighted itself (reason "none"), not via arrows or pointer.
  const autoHighlighted = useRef<string | undefined>(undefined);
  const submit = (value: string) => {
    // A leaving row (rowPresence.ts) keeps its place but is no pick. Not a disabled suggestion:
    // Combobox moves those to the end, so the row would jump.
    if (presence.motion(value) === "leave") return;
    // The Unavailable row toggles its group in place; the list stays open.
    if (value === UNAVAILABLE) {
      setShowUnavailable((shown) => !shown);
      return;
    }
    const action = actions.find((candidate) => candidate.value === value);
    // A machine that is down is greyed and no pick; the list stays open. One still dialing is a
    // pick (`environmentPickable`): the chat waits for its link.
    const machine = byId.get(value)?.environment;
    if (machine && !environmentPickable(machine, groupedAt) && !isCloudMachineRow(machine)) return;
    // A move that would refuse is no pick; its row says why.
    if (action?.reason) return;
    // Move to… opens its targets in place; the list stays open.
    if (value === MOVE_MENU) {
      setQuery("");
      setList("moves");
      return;
    }
    // Other devices opens beside the main list, Agent machines beside Other devices; the lists they open from stay.
    if (value === AGENTS_MENU) {
      agentsSide.open(true);
      return;
    }
    if (value === DEVICES_MENU) {
      devicesSide.open(true);
      return;
    }
    close();
    if (value === AUTO_RUN) {
      // Auto is a pick like Cloud: it changes no folder or machine; Send asks where.
      if (!autoPicked) {
        if (runMode && runMode.mode !== "persistent") runMode.onMode("persistent");
        auto?.onPick(true);
      }
      focusPrompt();
      return;
    }
    // Cloud itself is a new machine: a Cloud v2 machine picked before is no longer the start's.
    if (value === CLOUD_RUN) setCloudV2MachinePick(undefined);
    if (value === CLOUD_RUN) {
      if (cloudHeld()) return;
      if (autoPicked) auto?.onPick(false);
      // The mode changes no folder or machine, so the prompt takes focus.
      if (sandboxFace) {
        if (sandboxed) focusPrompt();
        else runMode?.onMode("sandboxed");
        return;
      }
      if (!clouded) runMode?.onMode("cloud");
      focusPrompt();
      return;
    }
    // A machine or Remote: Persistent again. Cloud with no `runMode` makes nothing and sets nothing.
    if (!action) persistent();
    if (action) action.run();
    // The chat's own machine, paused (cloudMachines.ts withCloudSleep), is still a pick: it resumes.
    else if (value === currentRow && !(machine && isCloudMachineRow(machine))) focusPrompt();
    else if (value.startsWith(SAVED)) saved?.onPick(value.slice(SAVED.length));
    else if (machine) onPick(value);
  };
  const submitRef = useRef(submit);
  submitRef.current = submit;
  const sideOpen = open && devicesSide.state !== undefined;
  // Where each press lands while a side list is open (pressInLists), before any popup's outside press reads it.
  useEffect(() => {
    if (!sideOpen) return;
    const onPress = (event: Event) => {
      pressTarget.current = event.target instanceof Element ? event.target : null;
    };
    // A click with no press before it (assistive tech, a scripted click) counts too: it is the event an outside
    // click reads.
    const events = ["pointerdown", "mousedown", "click"] as const;
    // ui-allow: tells each of the picker's lists that a press in another of them is not outside it.
    for (const name of events) window.addEventListener(name, onPress, true);
    return () => {
      for (const name of events) window.removeEventListener(name, onPress, true);
      pressTarget.current = null;
    };
  }, [sideOpen]);
  // The pointer's last move, so a side list stays while the pointer heads into it over other rows (aimsAt).
  const pointerTrail = usePointerTrail(sideOpen);
  // Escape closes the whole menu from any list, as a Mac menu's does (Leo's "Escape in Other devices closes the
  // menu, as Move to… does"); the trigger takes the keys back.
  const escapeAll = () => {
    escaped.current = true;
    close();
  };
  const row = (value: string): React.ReactNode => {
    const motion = presence.motion(value);
    if (motion === "leave") return drawn.current.get(value) ?? null;
    const node = rowContent(value);
    if (!React.isValidElement<{ "data-row-motion"?: string }>(node)) return node;
    drawn.current.set(value, React.cloneElement(node, { "data-row-motion": "leave" }));
    return motion ? React.cloneElement(node, { "data-row-motion": motion }) : node;
  };
  const rowContent = (value: string, look: PickerList | "devices" = list) => {
    // Agent machines' row: count of those a chat can start on now plus a chevron; checked while one
    // is the pick and the main list shows no row of its own for it.
    if (value === AGENTS_MENU) {
      const checked = agentPicked && (listRows === "where" || pickedOther === undefined);
      return (
        <span
          ref={(node) => {
            agentsSide.row.current = node?.closest<HTMLElement>("[role='option']") ?? node;
          }}
          className="acpmux-location-row acpmux-env-row acpmux-env-new"
          data-kind="ssh"
          data-action="agentMachines"
          data-expanded={agentsSide.state ? "" : undefined}
          aria-expanded={agentsSide.state !== undefined}
          aria-haspopup="listbox"
          data-current={checked ? "" : undefined}
        >
          <DevicesIcon />
          <span className="acpmux-menu-text acpmux-location-name">
            <span className="acpmux-menu-label">{t("composer.agentMachines")}</span>
          </span>
          {agentsReady > 0 && <span className="acpmux-env-count">{agentsReady}</span>}
          {checked && (
            <span className="acpmux-location-check" aria-hidden="true">
              <CheckIcon />
            </span>
          )}
          <span className="acpmux-location-check acpmux-env-more-chevron" aria-hidden="true">
            <ChevronIcon />
          </span>
        </span>
      );
    }
    // Auto: plain word at the other rows' size; its look is the icon (autoWhere.css); behavior is on
    // its hover card.
    if (value === AUTO_RUN && auto) {
      return (
        <WithFacts facts={[{ value: t("composer.autoRunDetail") }]}>
          {(facts) => (
            <span
              {...facts}
              className="acpmux-location-row acpmux-env-row acpmux-env-new"
              data-kind="auto"
              data-auto-look={auto.look}
              data-current={autoPicked ? "" : undefined}
            >
              <AutoIcon look={auto.look} />
              <span className="acpmux-menu-text acpmux-location-name">
                <span className="acpmux-menu-label">{t("composer.auto")}</span>
              </span>
              <span className="acpmux-location-check" aria-hidden="true">
                {autoPicked && <CheckIcon />}
              </span>
            </span>
          )}
        </WithFacts>
      );
    }
    if (value === CLOUD_RUN) {
      const checked = sandboxFace ? sandboxed : listRows === "where" ? cloudChecked : clouded;
      // Only once the app said signed out does the row show the Sign in pill (cmux#75337): before its answer, or
      // after a read that failed, the person may well be signed in, so the row says what Cloud is. A pick then still
      // signs in first (cloudGate.ts); on no plan (`gate === "plan"`), the row shows the Upgrade pill. Both gated
      // states stay one line with a `[lock ...]` pill matching locked machine sizes, and expose their detail on the
      // hover card and accessible label.
      const signInLocked = cloudSignedIn === false;
      const showPlanLock = gate === "plan";
      const gated = signInLocked || showPlanLock;
      const gateDetail = signInLocked
        ? t("composer.cloudSignIn")
        : showPlanLock && pricingOn
          ? t("cloudOptions.planNeeded", { plan: CLOUD_PLANS[CLOUD_PLAN_IDS[0]].name })
          : undefined;
      const rowLabel = sandboxFace ? t("composer.sandboxed") : t("composer.cloud");
      const content = (facts?: FactsTrigger) => (
        <span
          {...facts}
          className="acpmux-location-row acpmux-env-row acpmux-env-new"
          data-kind="cloud"
          data-mode={sandboxFace ? "sandboxed" : "cloud"}
          data-sign-in-locked={signInLocked || undefined}
          data-plan-locked={showPlanLock || undefined}
          data-current={checked ? "" : undefined}
        >
          <EnvironmentIcon kind="cloud" />
          <span className="acpmux-menu-text acpmux-location-name">
            <span className="acpmux-menu-label">{rowLabel}</span>
            {!sandboxFace && !gated && listRows === "run" && runDetails && (
              <span className="acpmux-menu-description">{runDetails.cloud}</span>
            )}
          </span>
          {signInLocked ? (
            <Tooltip label={gateDetail}>
              <span className="acpmux-location-lock-pill" data-sign-in-lock="" aria-label={gateDetail}>
                <LockIcon />
                <span>{t("source.github.signIn")}</span>
              </span>
            </Tooltip>
          ) : (
            showPlanLock &&
            pricingOn && (
              <Tooltip label={gateDetail}>
                <span className="acpmux-location-lock-pill" data-plan-lock={CLOUD_PLAN_IDS[0]} aria-label={gateDetail}>
                  <LockIcon />
                  <span>{t("computer.action.upgrade")}</span>
                </span>
              </Tooltip>
            )
          )}
          {(!gated || checked) && (
            <span className="acpmux-location-check" aria-hidden="true">
              {checked && <CheckIcon />}
            </span>
          )}
        </span>
      );
      if (sandboxFace && !gated) return content();
      return (
        <WithFacts facts={[{ value: gateDetail ?? t("composer.cloudRunDetail") }]}>
          {(facts) => content(facts)}
        </WithFacts>
      );
    }
    if (value === UNAVAILABLE) {
      return (
        <span
          className="acpmux-location-row acpmux-env-row acpmux-env-new acpmux-env-unavailable"
          data-action="unavailable"
          data-expanded={showUnavailable ? "" : undefined}
          aria-expanded={showUnavailable}
        >
          <UnavailableChevron />
          <span className="acpmux-menu-text acpmux-location-name">
            <span className="acpmux-menu-label">
              {t("composer.envUnavailableGroup", { n: look === "devices" ? devicesGrouped.count : unavailableCount })}
            </span>
          </span>
          <span className="acpmux-location-check" aria-hidden="true" />
        </span>
      );
    }
    const action = actions.find((candidate) => candidate.value === value);
    if (action) {
      const checked =
        action === here ||
        (action === devicesMenu && listRows === "where" && anotherPicked) ||
        (action === cloud && listRows === "where" && cloudChecked);
      const opensDevices = value === DEVICES_MENU;
      return (
        <span
          {...(opensDevices
            ? {
                ref: (node: HTMLSpanElement | null) => {
                  devicesSide.row.current = node?.closest<HTMLElement>("[role='option']") ?? node;
                },
                "data-expanded": devicesSide.state ? "" : undefined,
                "aria-expanded": devicesSide.state !== undefined,
                "aria-haspopup": "listbox" as const,
              }
            : {})}
          className="acpmux-location-row acpmux-env-row acpmux-env-new"
          data-kind={action.kind}
          {...(card && action === continueOn[0] ? { "data-divider": "", "data-card-section": card.continueOn } : {})}
          data-action={
            action === addMachine
              ? "addMachine"
              : value === MOVE_MENU
                ? "moveTo"
                : value === DEVICES_MENU
                  ? "otherDevices"
                  : value === MOVE_HERE
                    ? "moveHere"
                    : value.startsWith(MOVE_TO)
                      ? "moveTarget"
                      : undefined
          }
          data-current={checked ? "" : undefined}
          data-ready={action.reason ? "false" : undefined}
          aria-disabled={action.reason ? true : undefined}
        >
          {action.icon ? (
            action.icon
          ) : value === MOVE_MENU ? (
            <MoveIcon />
          ) : value === DEVICES_MENU ? (
            <DevicesIcon />
          ) : value === MOVE_HERE || value.startsWith(MOVE_TO) ? (
            <EnvironmentIcon kind={action.kind} {...(action.kind === "cloud" ? { name: action.text } : {})} />
          ) : action === addMachine ? (
            <PlusIcon />
          ) : (
            <EnvironmentIcon kind={action.kind} />
          )}
          <span className="acpmux-menu-text acpmux-location-name">
            <span className="acpmux-menu-label">{action.text}</span>
            {action.reason && <span className="acpmux-menu-description">{action.reason}</span>}
          </span>
          {/* How many of the person's machines a chat can start on now; none says nothing. */}
          {/* Its slot stays while the count is none, so a count landing never widens the row (or the list). */}
          {value === DEVICES_MENU && <span className="acpmux-env-count">{devicesReady > 0 ? devicesReady : ""}</span>}
          {/* Where's Other devices is checked while one of them is the pick; its chevron still opens them. */}
          {value === DEVICES_MENU && checked && (
            <span className="acpmux-location-check" aria-hidden="true">
              <CheckIcon />
            </span>
          )}
          {value === MOVE_MENU || value === DEVICES_MENU ? (
            <span className="acpmux-location-check acpmux-env-more-chevron" aria-hidden="true">
              <ChevronIcon />
            </span>
          ) : (
            <span className="acpmux-location-check" aria-hidden="true">
              {checked && <CheckIcon />}
            </span>
          )}
        </span>
      );
    }
    if (value.startsWith(SAVED)) {
      const environment = savedShown.find((candidate) => SAVED + candidate.id === value);
      if (!environment) return null;
      return (
        <span
          className="acpmux-location-row acpmux-env-row acpmux-env-saved"
          data-kind={environment.kind}
          data-current={value === checkedRow ? "" : undefined}
        >
          <EnvironmentIcon kind={environment.kind} />
          <span className="acpmux-menu-text acpmux-location-name">
            <span className="acpmux-menu-label">{savedLabels.get(environment.id) ?? environment.name}</span>
          </span>
          <span className="acpmux-location-check" aria-hidden="true">
            {value === checkedRow && <CheckIcon />}
          </span>
        </span>
      );
    }
    const position = byId.get(value);
    if (!position) return null;
    const { environment } = position;
    const number = numbers.get(environment.id);
    // A machine still dialing draws as ready: no greying, no Connecting word (environmentPickable).
    const ready = environmentPickable(environment, groupedAt);
    // An account Cloud machine acpmux does not list is a pick (it resumes or opens), not greyed.
    const greyed = !ready && !isCloudMachineRow(environment);
    // A Cloud row of the list kept from the last launch, drawn per `lastSeenStyle`.
    const kept = keptCloudRow(value) ? lastSeenStyle : undefined;
    return (
      <WithFacts
        facts={[
          {
            value:
              (isLocal(environment) && environment.label !== t("composer.thisMac") ? environment.label : undefined) ??
              "",
          },
        ]}
      >
        {(facts) => (
          <span
            {...facts}
            className="acpmux-location-row acpmux-env-row"
            data-kind={environment.kind}
            data-last-seen={kept}
            {...(kept === "dimmed-header" && value === firstKeptRow && lastSeenWhen !== undefined
              ? { "data-section": t("composer.envLastSeenCaption", { when: lastSeenWhen }) }
              : look === "devices" && deviceSections.has(value)
                ? { "data-section": deviceSections.get(value) }
                : {})}
            data-current={environment.id === checkedRow || (savedLocal && isLocal(environment)) ? "" : undefined}
            data-ready={greyed ? "false" : undefined}
            aria-disabled={greyed ? true : undefined}
            // This Mac's row says "This Mac"; its own name is on the row's hover card.
          >
            <EnvironmentIcon kind={environment.kind} name={environment.label} peer={environment.id} />
            <span className="acpmux-menu-text acpmux-location-name">
              <span className="acpmux-menu-label">
                {isLocal(environment) ? t("composer.thisMac") : environment.label}
              </span>
              {listRows === "run" && runDetails && isLocal(environment) && (
                <span className="acpmux-menu-description">{runDetails.local}</span>
              )}
              {/* An AutoCloud Mac says what it can build (RFD 0172 caps). */}
              {look !== "devices" && environment.autoCloud && autoCloudCapLabels(environment).length > 0 && (
                <span className="acpmux-menu-description" data-autocloud-caps="">
                  {autoCloudCapLabels(environment).join(" · ")}
                </span>
              )}
              {/* Other devices' rows say how each connects, in the words the search matches. A Cloud machine's
              heading already says Cloud. */}
              {look === "devices" && !isCloudDevice(environment) && (
                <span className="acpmux-menu-description">{t(KIND_LABELS[environment.kind])}</span>
              )}
            </span>
            {/* A machine a chat cannot start on yet says why, greyed; one that can shows a status dot.
            Only an SSH or Cloud machine acpmux lists has a status; this Mac never shows one. */}
            {!ready && (
              <span className="acpmux-env-state">
                {kept === "row-note" && lastSeenWhen !== undefined
                  ? t("composer.envLastSeenNote", { when: lastSeenWhen })
                  : environmentStateLabel(environment)}
              </span>
            )}
            {ready && environment.loadWarning && (
              <Tooltip label={environment.loadWarning}>
                <span className="acpmux-env-state" data-warning="true">
                  {environment.loadWarning}
                </span>
              </Tooltip>
            )}
            {/* Other devices marks every machine a chat can start on with the online dot. */}
            {ready &&
              !environment.loadWarning &&
              environment.kind !== "local" &&
              (environment.connected !== undefined || look === "devices") && (
                <span
                  className="acpmux-env-status"
                  data-connected={String(look === "devices" || environment.connected || !environmentReady(environment))}
                >
                  <span className="acpmux-env-status-text">
                    {t(
                      look === "devices" || environment.connected || !environmentReady(environment)
                        ? "composer.envConnected"
                        : "composer.envNotConnected",
                    )}
                  </span>
                </span>
              )}
            {number !== undefined && digits && <KeyHint keys={`⌥⌘${number}`} className="acpmux-env-key" />}
            <span className="acpmux-location-check" aria-hidden="true">
              {(environment.id === checkedRow || (savedLocal && isLocal(environment))) && <CheckIcon />}
            </span>
          </span>
        )}
      </WithFacts>
    );
  };

  const button = (
    <button
      ref={trigger}
      type="button"
      className="acpmux-location-button ui-ghost ui-ghost-sm"
      aria-label={label + ": " + value}
      {...press}
      onPointerDown={(event) => {
        altAtPress.current = event.altKey;
        press.onPointerDown(event);
      }}
    >
      {face}
    </button>
  );
  return (
    // tooltip-allow: at or under a 460 px pane the environment shows only its icon; the tooltip names it
    <Tooltip label={label + ": " + value}>
      <span
        ref={control}
        className="acpmux-location-picker"
        data-kind="computer"
        data-auto-look={autoPicked ? auto?.look : undefined}
        data-face={faceStyle}
        data-rows={listRows}
        data-machine-card={card ? "" : undefined}
        data-tooltip-shortcut={shortcut}
      >
        {moreActions.length > 0 ? (
          <ContextMenu items={moreActions} className="acpmux-env-more" targets="own">
            {button}
          </ContextMenu>
        ) : (
          button
        )}
        <Popover
          id={press["aria-controls"]}
          open={open}
          onOpenChange={(next, details) => {
            // A press in a side list is no press outside this one; Escape closes the whole menu.
            if (!next && devicesSide.live.current && !details?.escape && pressInLists()) return;
            if (!next && details?.escape) return escapeAll();
            setOpen(next);
            if (!next) reset();
          }}
          anchor={open ? anchor : null}
          label={label}
          className={
            "acpmux-menu acpmux-location-menu acpmux-folder-popover acpmux-env-popover" +
            (searchable ? "" : " acpmux-env-searchless") +
            (machineList ? " acpmux-env-machines" : "") +
            ` acpmux-env-rows-${listRows}` +
            (list === "moves" ? " acpmux-env-moves" : "") +
            (highlightAuto && query.trim() === "" ? " acpmux-env-highlight-auto" : "") +
            (card ? " acpmux-env-card" : "") +
            (windowed ? " acpmux-env-windowed" : "")
          }
          side={side}
          flip={flip}
          finalFocus={false}
        >
          {card?.header}
          {listRows === "run" && <div className="acpmux-env-heading">{t("composer.whereRun")}</div>}
          {list !== "main" && (
            <button
              type="button"
              className="acpmux-env-heading acpmux-env-back"
              data-action="back"
              aria-label={t("composer.listBack")}
              // The search field keeps focus so arrows and Return keep working.
              onMouseDown={(event) => event.preventDefault()}
              onClick={back}
            >
              <span className="acpmux-env-back-chevron" aria-hidden="true">
                <ChevronIcon />
              </span>
              {t(
                list === "moves"
                  ? "composer.moveToMenu"
                  : list === "machines"
                    ? "composer.machinesList"
                    : "composer.auto",
              )}
            </button>
          )}
          {lastSeenStyle === "banner" && firstKeptRow !== undefined && lastSeenWhen !== undefined && (
            <output className="acpmux-env-heading acpmux-env-last-seen-banner">
              <span className="acpmux-env-last-seen-text">
                {retrying ? t("composer.envCloudChecking") : t("composer.envCloudUnreachable", { when: lastSeenWhen })}
              </span>
              <Button
                type="button"
                bare
                className="acpmux-env-last-seen-retry ui-ghost ui-ghost-sm"
                disabled={retrying}
                aria-busy={retrying || undefined}
                onClick={() => {
                  // One fresh read (the app waits for the server, never re-answers the kept list); the notice reads
                  // Checking cmux Cloud… until it lands.
                  setRetrying(true);
                  void retryCloudMachines().finally(() => setRetrying(false));
                }}
              >
                {t("composer.envCloudRetry")}
              </Button>
            </output>
          )}
          <Combobox
            suggestions={presence.rows}
            // A short list has no search: the field only carries arrows, Return and Escape.
            onQuery={searchable ? setQuery : () => undefined}
            onSubmit={submit}
            // Focus moving into a side list is no cancel: the main list stays open (Escape is handled below).
            onCancel={() => {
              if (!devicesSide.live.current) close();
            }}
            onCommand={(event) => {
              // → on Other devices opens it to the side, its search taking the keys.
              if (event.key === "ArrowRight" && mainHighlighted.current === DEVICES_MENU) {
                event.preventDefault();
                event.preventBaseUIHandler?.();
                devicesSide.open(true);
                return;
              }
              // Escape closes the whole menu from here, once: it goes no further, so no popup's own Escape runs it again.
              if (event.key === "Escape") {
                event.preventDefault();
                event.stopPropagation();
                event.preventBaseUIHandler?.();
                escapeAll();
                return;
              }
              // ← with no search typed goes back to the list this one opened from.
              if (event.key === "ArrowLeft" && list !== "main" && query === "") {
                event.preventDefault();
                event.preventBaseUIHandler?.();
                back();
              }
              if (event.key === "Tab") event.preventDefault();
              // Return runs an action (Cloud opens New Cloud Machine; Move to Cloud moves the chat) only once
              // arrows or pointer reached it, never when Base UI highlighted it itself: a search with no
              // machine left moves that highlight onto an action.
              if (event.key === "Enter" && autoHighlighted.current?.startsWith(ACTION)) {
                event.preventDefault();
                event.preventBaseUIHandler?.();
              }
            }}
            onHighlight={(highlighted, by) => {
              autoHighlighted.current = by === "none" ? highlighted : undefined;
              mainHighlighted.current = highlighted;
              setHighlightAuto(by === "none");
              // Arrows onto another row close Other devices, as a Mac menu's do.
              if (by === "keyboard" && highlighted !== DEVICES_MENU && devicesSide.live.current) closeDevices(false);
              // The pointer resting on Other devices opens it; moving onto another row closes it after a delay, and
              // later while the pointer still heads into it, so a slanted path into the list does not.
              if (by !== "pointer") return;
              if (highlighted === DEVICES_MENU) {
                devicesSide.keep();
                if (!devicesSide.live.current) devicesSide.open(false);
              } else if (highlighted !== undefined && devicesSide.live.current)
                devicesSide.leaveSoon(pointerTrail, () => closeDevices(devicesSide.live.current?.focus === true));
            }}
            inputRef={mainInput}
            label={searchable ? t(searchKey) : label}
            {...(searchable ? { placeholder: t(searchKey) } : {})}
            inputClassName="acpmux-location-search"
            listClassName="acpmux-location-folders"
            itemClassName="acpmux-menu-item"
            renderItem={row}
            autoHighlight
            inline
            // Past a menu's worth of machines only the rows in view mount (`virtualRows` windows at any
            // length, so it is set only for a `windowed` list). Continue on's first row carries its
            // hairline and heading in its top margin: its size is keyed by that, and every row's by its
            // value, so a row that moves up as one above it leaves (rowPresence.ts) keeps its own size,
            // never the one that left.
            virtualRows={
              windowed
                ? {
                    estimate: 28,
                    sizeKey: (value) => (card && value === continueOn[0]?.value ? "continue-on" : ""),
                  }
                : undefined
            }
          />
          {machineList && query.trim() !== "" && shown.length === 0 && savedShown.length === 0 && (
            <div className="acpmux-location-empty">{t("composer.environmentNone")}</div>
          )}
        </Popover>
        {open && devicesSide.state && devicesSide.row.current && (
          <Popover
            open
            onOpenChange={(next, details) => {
              if (next) return;
              if (details?.escape) return escapeAll();
              // A press in any of the picker's lists is none outside this one: a main row's press picks or opens itself.
              if (pressInLists()) return;
              closeDevices(false);
            }}
            anchor={devicesSide.row.current}
            label={t("composer.otherDevices")}
            className={
              "acpmux-menu acpmux-location-menu acpmux-folder-popover acpmux-env-popover acpmux-env-machines acpmux-env-devices acpmux-env-side" +
              (devicesSearchable ? "" : " acpmux-env-searchless")
            }
            side="inline-end"
            align="start"
            initialFocus={devicesSide.state.focus ? devicesSide.input : false}
            finalFocus={false}
          >
            <div
              ref={devicesSide.body}
              className="acpmux-env-side-body"
              onPointerEnter={devicesSide.keep}
              onPointerMove={devicesSide.keep}
            >
              <Combobox
                suggestions={deviceList}
                // A short list has no search: the field only carries arrows, Return and Escape.
                onQuery={devicesSearchable ? devicesSide.setQuery : () => undefined}
                onSubmit={submit}
                // Focus leaving for Agent machines' list, or back to the main list, closes nothing.
                onCancel={() => undefined}
                onCommand={(event) => {
                  // → on Agent machines opens their list to the side, its search taking the keys.
                  if (event.key === "ArrowRight" && devicesHighlighted.current === AGENTS_MENU) {
                    event.preventDefault();
                    event.preventBaseUIHandler?.();
                    agentsSide.open(true);
                    return;
                  }
                  if (event.key === "Escape") {
                    event.preventDefault();
                    event.stopPropagation();
                    event.preventBaseUIHandler?.();
                    escapeAll();
                    return;
                  }
                  // ← with no search typed goes back to the main list, which never closed.
                  if (event.key === "ArrowLeft" && devicesSide.query === "") {
                    event.preventDefault();
                    event.preventBaseUIHandler?.();
                    closeDevices(true);
                  }
                  if (event.key === "Tab") event.preventDefault();
                }}
                onHighlight={(highlighted, by) => {
                  devicesHighlighted.current = highlighted;
                  if (by === "keyboard" && highlighted !== AGENTS_MENU && agentsSide.live.current) closeAgents(false);
                  if (by !== "pointer") return;
                  if (highlighted === AGENTS_MENU) {
                    agentsSide.keep();
                    if (!agentsSide.live.current) agentsSide.open(false);
                  } else if (highlighted !== undefined && agentsSide.live.current)
                    agentsSide.leaveSoon(pointerTrail, () => closeAgents(agentsSide.live.current?.focus === true));
                }}
                label={devicesSearchable ? t("composer.deviceSearch") : t("composer.otherDevices")}
                {...(devicesSearchable ? { placeholder: t("composer.deviceSearch") } : {})}
                inputRef={devicesSide.input}
                inputClassName="acpmux-location-search"
                listClassName="acpmux-location-folders"
                itemClassName="acpmux-menu-item"
                renderItem={(value) => rowContent(value, "devices")}
                autoHighlight
                inline
                virtualRows={deviceList.length > COMBOBOX_VIRTUAL_AFTER ? { estimate: 28 } : undefined}
              />
              {devicesWords.length > 0 && deviceRows.length === 0 && (
                <div className="acpmux-location-empty">{t("composer.environmentNone")}</div>
              )}
            </div>
          </Popover>
        )}
        {open && devicesSide.state && agentsSide.state && agentsSide.row.current && (
          <Popover
            open
            onOpenChange={(next, details) => {
              if (next) return;
              if (details?.escape) return escapeAll();
              if (pressInLists()) return;
              closeAgents(false);
            }}
            anchor={agentsSide.row.current}
            label={t("composer.agentMachines")}
            className="acpmux-menu acpmux-location-menu acpmux-folder-popover acpmux-env-popover acpmux-env-machines acpmux-env-devices acpmux-env-agents acpmux-env-side"
            side="inline-end"
            align="start"
            initialFocus={agentsSide.state.focus ? agentsSide.input : false}
            finalFocus={false}
          >
            <div
              ref={agentsSide.body}
              className="acpmux-env-side-body"
              onPointerEnter={() => {
                devicesSide.keep();
                agentsSide.keep();
              }}
              onPointerMove={() => {
                devicesSide.keep();
                agentsSide.keep();
              }}
            >
              <Combobox
                suggestions={agentList}
                onQuery={agentsSide.setQuery}
                onSubmit={submit}
                onCancel={() => undefined}
                onCommand={(event) => {
                  if (event.key === "Escape") {
                    event.preventDefault();
                    event.stopPropagation();
                    event.preventBaseUIHandler?.();
                    escapeAll();
                    return;
                  }
                  // ← with no search typed goes back to Other devices, which never closed.
                  if (event.key === "ArrowLeft" && agentsSide.query === "") {
                    event.preventDefault();
                    event.preventBaseUIHandler?.();
                    closeAgents(true);
                  }
                  if (event.key === "Tab") event.preventDefault();
                }}
                label={t("composer.machineSearch")}
                placeholder={t("composer.machineSearch")}
                inputRef={agentsSide.input}
                inputClassName="acpmux-location-search"
                listClassName="acpmux-location-folders"
                itemClassName="acpmux-menu-item"
                renderItem={(value) => rowContent(value, "devices")}
                autoHighlight
                inline
              />
              {agentList.length === 0 && agentsSide.query.trim() !== "" && (
                <div className="acpmux-location-empty">{t("composer.environmentNone")}</div>
              )}
            </div>
          </Popover>
        )}
      </span>
    </Tooltip>
  );
}

/// A Cloud machine (a Cloud chat's VM, listed by acpmux or by the account): its own category in Other devices.
function isCloudDevice(environment: Environment): boolean {
  return environment.kind === "cloud" || isCloudMachineRow(environment);
}

/// Which list the picker shows: This Mac and Cloud, every machine, or Move to…'s targets. Other devices and
/// Agent machines open beside it (useSubmenu), never in its place.
type PickerList = "main" | "machines" | "moves";

/// An action row's value: never a machine's id.
const ACTION = "\u0000action:";
/// A machine card row's value (MachineCard.tsx): its id follows.
const CARD = ACTION + "card:";
/// A started chat's Move to… row, which opens its targets.
const MOVE_MENU = ACTION + "moveTo";
/// One Move to… target's row: its id after this.
const MOVE_TO = ACTION + "moveTo:";
/// Move to…'s first row: where the chat runs now, checked. No target's value (id after the colon) is this.
const MOVE_HERE = ACTION + "moveHere";
/// A new chat's Other devices row, opening the person's machines.
const DEVICES_MENU = ACTION + "otherDevices";
/// A new chat's Agent machines row; its list opens beside the main one.
const AGENTS_MENU = ACTION + "agentMachines";

/// One place a started chat can move (Move to…); `local` is this Mac.
export interface MoveTarget {
  readonly id: string;
  readonly label: string;
  readonly kind: "local" | "cloud";
  /// Why a move there would refuse now: the row is greyed with it.
  readonly reason?: string;
}

/// A machine list's Unavailable row, opening the machines acpmux cannot reach.
const UNAVAILABLE = ACTION + "unavailable";

/// The Unavailable row's chevron, turned down while its group is open (CSS).
function UnavailableChevron() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon acpmux-env-icon acpmux-env-unavailable-chevron ui-ghost-icon"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.5}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M6 4l4 4-4 4" />
    </svg>
  );
}
/// A saved environment's row value: its id follows, never a machine's id.
const SAVED = "\u0000saved:";

/// Whether every search word is in `text`.
function matches(words: readonly string[], text: string): boolean {
  const lower = text.toLowerCase();
  return words.every((word) => lower.includes(word));
}

/// A machine's icon by kind. Other machines draw in their own color (machineColor), matching the
/// chip, list and Environment line; this Mac stays quiet (Leo 2026-10-20: another machine is the news).
/// `peer` names the machine to acpmux (environment id; `name` if absent) for the device kind.
/// The box keeps one size: this Mac's wide MacBook box, else square.
export function EnvironmentIcon({ kind, name, peer }: { kind: EnvironmentKind; name?: string; peer?: string }) {
  // Only an SSH machine reads its kind; this Mac and an unnamed SSH icon read none ("").
  const device = environmentDevice(kind, useDeviceKind(kind === "ssh" ? (peer ?? name ?? "") : ""));
  return (
    <svg
      className={`acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon${kind === "local" ? " acpmux-macbook-icon" : ""}${device ? " acpmux-device-icon" : ""}`}
      data-kind={kind}
      data-device={device}
      style={name && kind !== "local" ? { color: machineColor(name) } : undefined}
      width={14}
      height={14}
      viewBox={device ? DEVICE_GLYPH_VIEWBOX : "0 0 16 16"}
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      {device === "macbook" ? (
        <MacBookGlyph />
      ) : device ? (
        <DeviceGlyphShapes kind={device} />
      ) : kind === "ssh" ? (
        <>
          <rect x="2" y="3" width="12" height="10" rx="1.5" />
          <path d="m4.75 6.5 2 1.75-2 1.75M8.5 10h2.75" />
        </>
      ) : (
        <path d="M4.6 12.5h7a2.6 2.6 0 0 0 .4-5.17A3.6 3.6 0 0 0 5.1 6.2 3.15 3.15 0 0 0 4.6 12.5Z" />
      )}
    </svg>
  );
}

/// The device glyph for `kind`: an SSH machine draws what its daemon reports (`reported`), else a
/// terminal glyph. This Mac always draws the MacBook (#65784: the reported desktop glyph replaced
/// the familiar icon). Cloud keeps its own icon (none here).
export function environmentDevice(kind: EnvironmentKind, reported: DeviceKind | undefined): DeviceKind | undefined {
  if (kind === "cloud") return undefined;
  if (kind === "local") return "macbook";
  return reported;
}

/// Which machine (the machine chip): a server, like Codex desktop's chip.
export function ServerIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon"
      data-kind="server"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <rect x="3" y="2.5" width="10" height="7" rx="1.2" />
      <path d="M5.5 6h5M2.5 12h1M5.5 12h1M8.5 12h1M11.5 12h1" />
    </svg>
  );
}

function PlusIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon"
      data-kind="add"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M8 3.5v9M3.5 8h9" />
    </svg>
  );
}

/// Move to…: an arrow leaving a box.
function MoveIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon"
      data-kind="move"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M9.5 3H4a1.5 1.5 0 0 0-1.5 1.5v7A1.5 1.5 0 0 0 4 13h5.5M7 8h6.5M11 5.5 13.5 8 11 10.5" />
    </svg>
  );
}

/// Other devices (Where menu row and, when picked, the Where control): a laptop with a phone beside it.
export function DevicesIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon"
      data-kind="devices"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M10 10.5H2.5A1 1 0 0 1 1.5 9.5V4A1 1 0 0 1 2.5 3h7.75a1 1 0 0 1 1 1v1.5M.75 12.5H10" />
      <rect x="11.75" y="7" width="3.5" height="6" rx=".8" />
    </svg>
  );
}

/// A row that opens its own list: a chevron where a check goes.
function ChevronIcon() {
  return (
    <svg
      className="acpmux-icon"
      width={12}
      height={12}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.5}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="m6 3.5 4.5 4.5L6 12.5" />
    </svg>
  );
}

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
