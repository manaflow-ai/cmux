// Pause and Resume for a chat's Cloud machine, in the chat menu (cmuxterm-hq#4755: "Pause/resume
// with acpmux and the GUI chat"). A chat on one of the account's Cloud machines (the chat's peer,
// matched by name as the app matches a peer to a Cloud machine) offers Pause Machine while the
// machine runs, and Resume Machine while it is paused. Pausing while the chat's turn runs stops
// the turn first and says so in the row ("Stop and Pause Machine"): a paused machine freezes the
// turn mid-call, and a stopped turn ends on the chat's hand-off as stopped (acpmux reports it,
// daemon/cloud_handoff.rs) instead of reading as running while the machine sleeps. A stop
// request returns before the turn stops, so the pause waits for the turn to end
// (`StopWaiter`, on the chat's own turn state, not the working indicator a forced stop clears)
// and is not sent if the turn still runs after STOP_WAIT_MS, or if the pane shows another chat.
//
// Delete Machine… sits after them while the machine runs or is paused (Leo, 2026-11-08: "how would
// I be able to shut it down?"): it asks the app (`cloudMachine.delete`), which shows Kill Machine's
// own confirmation and deletes it only on the person's answer. A paused machine's rows start with
// what pausing means: a message resumes it, opening the chat or this menu does not. When the server says
// so (`evictAt`, a machine with a time to live), the date it is deleted, running or paused, drawn as a
// warning within its last EVICT_WARN_MS. While one of the three is under way the rows are one: Pausing….
import type { ChatMenuChild, ChatMenuItem } from "./header/chatHeaderToolsModel";
import type { CloudMachine } from "./cloudMachines";
import { currentLanguage, type Translate } from "./i18n";
import { intl } from "../../ui/intl";

/// `confirmed` runs once the person said yes to the call's own question (Delete Machine…).
type Call = (method: string, params?: Record<string, unknown>, confirmed?: () => void) => Promise<unknown>;

/// A machine's delete date within this long (7 days, in ms) is drawn as a warning.
export const EVICT_WARN_MS = 7 * 24 * 60 * 60 * 1000;

/// How long the menu says Pausing…, Resuming… or Deleting… for a change nobody answers: as long as the bridge
/// itself waits for a machine to wake (cmux-bridge WAKE_WAIT_MS). Then the change counts as failed.
export const CHANGE_WAIT_MS = 150_000;

/// How long Stop and Pause waits for the chat's turn to end before it gives up on the pause.
export const STOP_WAIT_MS = 10_000;

/// Resolves waits for the chat's turn to end. The pane calls `changed` when its chat's state
/// changes; each wait also ends after its own timeout, so none outlives STOP_WAIT_MS.
export type StopWaiter = {
  /// The chat's state changed: each wait whose turn no longer runs resolves true.
  changed(): void;
  /// True once the turn ends (at once when `working()` is false), false after `ms`.
  wait(working: () => boolean, ms?: number): Promise<boolean>;
};

export function createStopWaiter(): StopWaiter {
  const waiting = new Set<() => void>();
  return {
    changed() {
      // A Set may lose its current entry while it is iterated (each wait removes itself).
      for (const check of waiting) check();
    },
    wait(working, ms = STOP_WAIT_MS) {
      if (!working()) return Promise.resolve(true);
      return new Promise((resolve) => {
        const finish = (stopped: boolean) => {
          clearTimeout(timer);
          waiting.delete(check);
          resolve(stopped);
        };
        const check = () => {
          if (!working()) finish(true);
        };
        const timer = setTimeout(() => finish(false), ms);
        waiting.add(check);
      });
    },
  };
}

/// The account's machine the chat runs on: a Cloud chat whose peer is one of the account's
/// machines by name (any case). Two machines of that name (names are not unique) give none:
/// a pause or resume must never land on the other one.
export function chatCloudMachine(
  summary: { peer?: unknown; host?: unknown; hostKind?: unknown } | undefined,
  machines: readonly CloudMachine[],
): CloudMachine | undefined {
  if (summary?.hostKind !== "cloud") return undefined;
  const names = new Set(
    [summary.peer, summary.host]
      .filter((name): name is string => typeof name === "string" && name !== "")
      .map((name) => name.toLowerCase()),
  );
  // Both the peer's and the host's name: exactly one of the account's machines, or none.
  const named = new Map(
    machines.filter((machine) => names.has(machine.name.toLowerCase())).map((machine) => [machine.id, machine]),
  );
  return named.size === 1 ? [...named.values()][0] : undefined;
}

/// The change the person asked for that has not been answered yet, by machine: a menu opened meanwhile says so
/// instead of offering it again.
const underway = new Map<string, { method: keyof typeof UNDERWAY }>();

/// The machines whose delete question is open: a second Delete asks nothing until the first is answered.
const asking = new Set<string>();
const UNDERWAY = {
  "cloudMachine.pause": ["chatMenu.machinePausing", "action.pause"],
  "cloudMachine.resume": ["chatMenu.machineResuming", "action.resume"],
  "cloudMachine.delete": ["chatMenu.machineDeleting", "action.delete"],
} as const;

/// The menu rows for the chat's machine: Pause while it runs (stopping a running turn first),
/// Resume while it is paused (after what pausing means, `pausedInfoRows`), Delete Machine… in
/// both, none while it starts, fails or is not one of the account's.
/// Each row's pick is the person's click (the app runs it only on a gesture); `after` reads the
/// account's list again so the next look shows the machine's new stage. `live` is the chat the
/// pane shows now and whether its turn runs, read at the pick (not when the menu was drawn);
/// `stopped(session)` resolves true once that chat's turn has ended after a stop (false: it still
/// runs, and nothing is paused).
export function cloudMachineRows(
  machine: CloudMachine | undefined,
  working: boolean,
  t: Translate,
  call: Call,
  after: (machine: CloudMachine) => void,
  live: () => { session: string | undefined; running: boolean },
  stopped: (session: string | undefined) => Promise<boolean>,
  /// The chat the menu was drawn for: a Pause picked once the pane shows another does nothing.
  drawnFor?: string,
  /// The time the paused rows count the delete date from (tests pass their own).
  now: number = Date.now(),
  /// Whether the pane still shows the chat the menu was drawn for: a row picked from a menu kept
  /// open across a chat switch runs nothing, so Delete never lands on another chat's machine.
  current: () => boolean = () => true,
  /// Pause, Resume or Delete was refused, or never answered: the person must hear it, since a machine they
  /// believe paused or deleted goes on costing money.
  failed: (method: string, machine: CloudMachine) => void = () => {},
  /// How long a change may stay unanswered before the rows come back (tests pass their own).
  limit: number = CHANGE_WAIT_MS,
): ChatMenuItem[] {
  if (!machine) return [];
  const change = underway.get(machine.id);
  if (change) {
    const [label, icon] = UNDERWAY[change.method];
    return [{ key: "machineChanging", label: t(label), icon, disabled: true, note: true }];
  }
  const run = (method: keyof typeof UNDERWAY) => () => {
    // A menu drawn before the last pick was answered asks nothing twice.
    if (!current() || underway.has(machine.id) || asking.has(machine.id)) return;
    const deleting = method === "cloudMachine.delete";
    const change = { method };
    let over = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const end = (refused: boolean) => {
      if (deleting) asking.delete(machine.id);
      if (!over) {
        over = true;
        clearTimeout(timer);
        if (underway.get(machine.id) === change) underway.delete(machine.id);
        if (refused) failed(method, machine);
      }
      // An answer after the limit too: the list read here shows what became of the machine.
      after(machine);
    };
    const begin = () => {
      if (over || underway.has(machine.id)) return;
      asking.delete(machine.id);
      underway.set(machine.id, change);
      timer = setTimeout(() => end(true), limit);
    };
    const work = async () => {
      const { session, running } = live();
      const pausing = method === "cloudMachine.pause";
      if (pausing && (session === undefined || session !== drawnFor)) return;
      if (pausing && running) {
        await call("chat.cancel");
        // A paused machine would freeze a turn that has not stopped yet: no pause then.
        if (!(await stopped(session))) throw new Error("the turn still runs"); // l10n-allow: never shown.
      }
      // The pane moved to another chat meanwhile (this pick was for the one it left), or a
      // turn started again in it: no pause freezes it.
      // A Resume freezes nothing, and a paused machine's chat may show no live session.
      const before = live();
      if (pausing && (session === undefined || before.session !== session || before.running)) return;
      // A stop awaited above may outlast a chat switch, or the limit: check again before the call.
      if (!current() || over) return;
      await call(method, { id: machine.id }, begin);
    };
    // A delete is under way only once the person said yes to its question (`begin`, from the call).
    if (deleting) asking.add(machine.id);
    else begin();
    // Refused: the list read in `end` shows the machine's stage.
    void work().then(
      () => end(false),
      () => end(true),
    );
  };
  // The app asks before it deletes (Kill Machine's sheet); the row's ellipsis says so.
  const remove: ChatMenuItem = {
    key: "deleteMachine",
    label: t("chatMenu.deleteMachine"),
    icon: "action.delete",
    destructive: true,
    onSelect: run("cloudMachine.delete"),
  };
  if (machine.stage === "ready") {
    return [
      ...deleteDateRow(machine, t, now),
      {
        key: "pauseMachine",
        label: t(working ? "chatMenu.stopAndPauseMachine" : "chatMenu.pauseMachine"),
        icon: "action.pause",
        onSelect: run("cloudMachine.pause"),
      },
      remove,
    ];
  }
  if (machine.stage === "paused") {
    return [
      ...pausedInfoRows(machine, t, now),
      {
        key: "resumeMachine",
        label: t("chatMenu.resumeMachine"),
        icon: "action.resume",
        onSelect: run("cloudMachine.resume"),
      },
      remove,
    ];
  }
  return [];
}

/// The rows above as one row of the chat menu, which holds at most ten: a submenu, its info rows disabled.
export function cloudMachineMenu(rows: ChatMenuItem[], t: Translate): ChatMenuItem[] {
  const children = rows.flatMap((row): ChatMenuChild[] =>
    row === "separator"
      ? []
      : [
          {
            key: row.key,
            label: row.label,
            disabled: row.disabled,
            note: row.note,
            destructive: row.note && row.destructive,
            separatorBefore: row.key === "deleteMachine",
            onSelect: () => row.onSelect?.(),
          },
        ],
  );
  return children.length > 0 ? [{ key: "cloudMachine", label: t("machineCard.label"), icon: "cloud", children }] : [];
}

/// What a paused machine's pause means, as rows no click runs: a message resumes it, and the date the server
/// deletes it (`deleteDateRow`).
export function pausedInfoRows(machine: CloudMachine, t: Translate, now: number = Date.now()): ChatMenuItem[] {
  return [
    { key: "machinePaused", label: t("chatMenu.machinePausedInfo"), icon: "agent.paused", disabled: true, note: true },
    ...deleteDateRow(machine, t, now),
  ];
}

/// The date the server deletes the machine, when its record carries one (`evictAt`): a warning within EVICT_WARN_MS.
function deleteDateRow(machine: CloudMachine, t: Translate, now: number): ChatMenuItem[] {
  if (machine.evictAt === undefined) return [];
  const language = currentLanguage() || globalThis.navigator?.language || "en";
  const date = intl.DateTimeFormat(language, { dateStyle: "medium" }).format(new Date(machine.evictAt));
  const soon = machine.evictAt - now <= EVICT_WARN_MS;
  return [
    {
      key: "machineEvicts",
      label: t("chatMenu.machineDeletedOn", { date }),
      icon: soon ? "status.warning" : "time.waiting",
      disabled: true,
      note: true,
      ...(soon ? { destructive: true } : {}),
    },
  ];
}
