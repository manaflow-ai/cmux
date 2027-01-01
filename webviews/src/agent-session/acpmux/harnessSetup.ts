// A model picked whose harness this Mac cannot run yet (Lawrence 2026-11-07: "we should make it
// possible to search for any model in cmux model picker and it needs to 'just work' aka download
// the relevant harness"): its CLI installs in place (the Harnesses page's own install command, run
// on the host; no terminal), acpmux looks for it again, a signed-out harness signs in through its
// login (the same terminal tab Log In opens), and then the composer starts the chat on the picked
// model (ComposerPickers). Setups are page-wide, so the model menu and its chip show the same progress
// however often the menu opens and closes, and keyed by harness (the person, 2026-12-13: an install
// held the picker, showed under every tab, and a second Install replaced the first): each harness
// installs in the background beside the others, a new pick replaces only its own harness's setup.
import { useSyncExternalStore } from "react";
import { confirmedLogin, discoverAfterInstall, type HarnessHealth } from "./harnessHealthNoticeModel";
import { HostCommandFailed, runHostCommand } from "./harnesses/hostCommand";
import { resolveNotListedSetupStep, resolvePostHealthSetupStep, type SetupFailureKey } from "./modelPickerState";

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// The pick waiting on its harness: what the chat starts on once the harness can run.
export type SetupPick = {
  /// The harness id the pick names (acpmux's, else the catalog's for one acpmux has not listed).
  harness: string;
  /// Its display name ("Gemini CLI").
  name: string;
  model: string;
  effort?: string;
  fast?: boolean;
};

/// Where the setup is: its CLI installing (`line`: the installer's last output line); acpmux
/// looking for it and its sign-in checked; a sign-in that waits for the person's Sign In click (the
/// install spent the pick's gesture, and the host opens a login terminal only on one); a login
/// terminal open, checked until it lands; ready (the composer starts the chat once acpmux lists the
/// harness); or failed (`reason`: the installer's last line, else a pane string key).
export type SetupPhase =
  | { kind: "installing"; line?: string }
  | { kind: "checking" }
  | { kind: "signIn" }
  | { kind: "signingIn" }
  | { kind: "ready" }
  | { kind: "failed"; reason?: string; reasonKey?: SetupFailureKey };

export type HarnessSetup = { pick: SetupPick; phase: SetupPhase; docsUrl?: string };

export type SetupDeps = {
  native: Native;
  /// The chat's folder: where the install and the login run.
  cwd?: string;
  /// The command that installs the harness's CLI (harnessRows.ts INSTALL_COMMANDS); absent when the
  /// harness is installed and only signed out.
  install?: string;
  /// The login command acpmux last named for the harness, when it found it signed out.
  login?: string;
  /// Catalog-derived fallback login (including ACP Registry `cmux harness login <id>`) used only
  /// when post-install health reports the harness signed out without naming a login command.
  fallbackLogin?: string;
  /// The harness's setup page, offered when the install fails.
  docsUrl?: string;
  /// Reads acpmux's harness list and the model catalog again, once acpmux looked again.
  refreshCatalog?(): Promise<void>;
  /// Opens `login` in a terminal tab (SignIn.logIn); false when the host refused it.
  logIn(login: string): Promise<boolean>;
  /// How often a login started here is checked, and for how long.
  pollMs?: number;
  waitMs?: number;
  /// How long a ready harness may take to show in acpmux's list before the setup says it cannot run.
  listMs?: number;
};

const POLL_MS = 3000;
const WAIT_MS = 3 * 60 * 1000;
const LIST_MS = 20_000;
/// How many `listMs` looks a ready harness gets to show in acpmux's list: about 3 minutes.
const LIST_SETTLE_LOOKS = 9;

/// One harness's setup: what it shows, how it runs, and its run number (bumped by a new start, a
/// cancel or a reset of that harness only: work of an older run stops at its next step).
type Slot = {
  setup: HarnessSetup;
  deps: SetupDeps;
  login?: string;
  run: number;
  timer?: ReturnType<typeof setTimeout>;
};

/// Every harness being set up, keyed by harness id; `chatPick` names the one whose setup carries the
/// chat's own model pick (the chip shows it, and the chat starts on its model once it is ready).
export type HarnessSetups = { readonly setups: ReadonlyMap<string, HarnessSetup>; readonly chatPick?: string };

const slots = new Map<string, Slot>();
let runs = 0;
let chatPick: string | undefined;
/// The latest started harness, for `useHarnessSetup()` with no harness named.
let latest: string | undefined;
let state: HarnessSetups = { setups: new Map() };
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const SWALLOW = () => undefined;
const RETURN_FALSE = () => false;
const getSnapshot = () => state;

function publish() {
  const setups = new Map<string, HarnessSetup>();
  for (const [id, slot] of slots) setups.set(id, slot.setup);
  state = chatPick && slots.has(chatPick) ? { setups, chatPick } : { setups };
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  const snap = (listenersSnapshot ??= Array.from(listeners));
  for (let i = 0; i < snap.length; i += 1) if (listeners.has(snap[i]!)) snap[i]!();
}

const alive = (id: string, run: number) => slots.get(id)?.run === run;

function phase(id: string, run: number, next: SetupPhase) {
  const slot = slots.get(id);
  if (!slot || slot.run !== run) return;
  if (slot.timer) clearTimeout(slot.timer);
  slot.timer = undefined;
  slot.setup = { ...slot.setup, phase: next };
  publish();
  // A ready harness acpmux never lists fails rather than leaving the chip on Starting, unless
  // acpmux learned meanwhile that it is signed out: a fresh install reads "unknown" until its first
  // model probe answers "Authentication required" (Cursor, 2026-12-13), and that is a Sign In.
  if (next.kind === "ready") waitForListing(id, run);
}

/// Looks again every `listMs` while acpmux still reads the ready harness as one that runs, up to
/// LIST_SETTLE_LOOKS looks: a large CLI's first start (oh-my-pi's 302 MB `omp`, 2026-12-13) can
/// outlast one look, and that is no program that cannot run.
function waitForListing(id: string, run: number, looks = 0) {
  const slot = slots.get(id);
  if (!slot || slot.run !== run) return;
  slot.timer = setTimeout(() => {
    const current = slots.get(id);
    if (current && current.run === run) current.timer = undefined;
    void notListed(id, run, looks + 1);
  }, slot.deps.listMs ?? LIST_MS);
}

/// The ready harness acpmux still does not list: its sign-in when acpmux now finds it signed out,
/// else the failure for a program cmux cannot run.
async function notListed(id: string, run: number, looks: number) {
  const slot = slots.get(id);
  if (!slot || slot.run !== run) return;
  const checked = (await health(run, slot.deps, id, false)).health;
  const now = slots.get(id);
  if (!now || now.run !== run || now.setup.phase.kind !== "ready") return;
  const stepArgs: Parameters<typeof resolveNotListedSetupStep>[0] = {
    id,
    checked,
    looks,
    maxLooks: LIST_SETTLE_LOOKS,
  };
  if (now.login) stepArgs.slotLogin = now.login;
  if (now.deps.fallbackLogin) stepArgs.fallbackLogin = now.deps.fallbackLogin;
  const step = resolveNotListedSetupStep(stepArgs);
  if (step.kind === "wait") {
    waitForListing(id, run, looks);
    return;
  }
  if (step.kind === "signIn") {
    now.login = step.login;
    phase(id, run, { kind: "signIn" });
    return;
  }
  phase(id, run, { kind: "failed", reasonKey: step.reasonKey });
}

/// The harness's health as acpmux checks it now (`rescan`: after an install, it looks for the CLI
/// again first), preserving any transport rejection so connection outages are not swallowed.
async function health(
  run: number,
  setup: SetupDeps,
  id: string,
  rescan: boolean,
): Promise<{ health: HarnessHealth | undefined; error?: unknown }> {
  try {
    const params: Record<string, unknown> = { id, refresh: true };
    if (rescan) params.rescan = true;
    const reply = (await setup.native("harness.health", params)) as {
      health?: HarnessHealth | null;
    } | null;
    return { health: reply?.health?.id === id ? reply.health : undefined };
  } catch (error) {
    return { health: undefined, error };
  } finally {
    if (alive(id, run)) await setup.refreshCatalog?.().catch(SWALLOW);
  }
}

/// One pick's setup: install (when it needs one), look again, sign in (when it needs one), ready.
/// `gesture`: the pick's own gesture is still unspent, so a login terminal may open at once.
async function setUp(run: number, setup: SetupDeps, id: string, gesture: boolean) {
  if (setup.install) {
    phase(id, run, { kind: "installing" });
    try {
      const cmdOpts: Parameters<typeof runHostCommand>[2] = {
        alive: () => alive(id, run),
        onLine: (line) => phase(id, run, { kind: "installing", line }),
      };
      if (setup.cwd) cmdOpts.cwd = setup.cwd;
      const ended = await runHostCommand(setup.native, setup.install, cmdOpts);
      if (ended === "stopped") return;
    } catch (error) {
      phase(
        id,
        run,
        error instanceof HostCommandFailed
          ? error.line
            ? { kind: "failed", reason: error.line }
            : { kind: "failed", reasonKey: "harnesses.commandFailed" }
          : { kind: "failed", reason: error instanceof Error ? error.message : String(error) },
      );
      return;
    }
    // The install spent the pick's gesture: a login terminal now needs the person's own click.
    gesture = false;
  }
  if (!alive(id, run)) return;
  phase(id, run, { kind: "checking" });
  let lastHealthError: unknown;
  const checked = setup.install
    ? await discoverAfterInstall(
        async () => {
          const result = await health(run, setup, id, true);
          lastHealthError = result.error;
          return result.health;
        },
        () => alive(id, run),
        setup.pollMs,
      )
    : await (async () => {
        const result = await health(run, setup, id, false);
        lastHealthError = result.error;
        return result.health;
      })();
  if (!alive(id, run)) return;
  const postArgs: Parameters<typeof resolvePostHealthSetupStep>[0] = {
    id,
    checked,
    healthError: lastHealthError,
    hadInstall: Boolean(setup.install),
  };
  if (setup.login) postArgs.setupLogin = setup.login;
  if (setup.fallbackLogin) postArgs.fallbackLogin = setup.fallbackLogin;
  const step = resolvePostHealthSetupStep(postArgs);
  if (step.kind === "failed") {
    phase(id, run, step);
    return;
  }
  if (step.kind === "ready") {
    phase(id, run, { kind: "ready" });
    return;
  }
  const slot = slots.get(id);
  if (slot && slot.run === run) slot.login = step.login;
  if (gesture) await signIn(run, setup, id);
  else phase(id, run, { kind: "signIn" });
}

/// Opens the login terminal and waits (bounded) until acpmux finds the harness signed in.
async function signIn(run: number, setup: SetupDeps, id: string) {
  const login = slots.get(id)?.login;
  if (!login) return;
  // Signing in from here on, so a second click while the host opens the tab opens no second one.
  phase(id, run, { kind: "signingIn" });
  if (!(await setup.logIn(login).catch(RETURN_FALSE))) {
    phase(id, run, { kind: "signIn" });
    return;
  }
  const ends = Date.now() + (setup.waitMs ?? WAIT_MS);
  while (alive(id, run) && Date.now() < ends) {
    await new Promise((resolve) => setTimeout(resolve, setup.pollMs ?? POLL_MS));
    if (!alive(id, run)) return;
    // Only an answered check ends the wait: an unanswered one is no sign-in.
    const checked = (await health(run, setup, id, false)).health;
    if (confirmedLogin(checked, id)) {
      phase(id, run, { kind: "ready" });
      return;
    }
  }
  // The wait ended: Sign In again is the person's.
  phase(id, run, { kind: "signIn" });
}

/// Starts setting up `pick`'s harness, replacing only that harness's setup if one is still running
/// (its command stops); another harness's setup goes on. A pick with a model is the chat's: the chip
/// shows its progress and the chat starts on it once ready. Call it straight from the pick: the
/// install and a login terminal run on the pick's gesture.
export function startHarnessSetup(pick: SetupPick, next: SetupDeps): void {
  const id = pick.harness;
  const old = slots.get(id);
  if (old?.timer) clearTimeout(old.timer);
  const run = ++runs;
  const setupEntry: HarnessSetup = {
    pick,
    phase: next.install ? { kind: "installing" } : { kind: "checking" },
  };
  if (next.docsUrl) setupEntry.docsUrl = next.docsUrl;
  const slot: Slot = { setup: setupEntry, deps: next, run };
  if (next.login) slot.login = next.login;
  slots.set(id, slot);
  latest = id;
  if (pick.model) chatPick = id;
  else if (chatPick === id) chatPick = undefined;
  publish();
  void setUp(run, next, id, true);
}

/// The strip's Sign In for `harness`: opens the login terminal on this click, then waits for it.
export function signInHarnessSetup(harness: string): void {
  const slot = slots.get(harness);
  if (slot?.setup.phase.kind !== "signIn") return;
  void signIn(slot.run, slot.deps, harness);
}

/// Try Again on `harness`'s failed setup: the same pick, from its start.
export function retryHarnessSetup(harness: string): void {
  const slot = slots.get(harness);
  if (!slot || slot.setup.phase.kind !== "failed") return;
  startHarnessSetup(slot.setup.pick, slot.deps);
}

/// Drops `harness`'s setup (Cancel, Dismiss, or the composer took its ready pick); with none named,
/// every setup.
export function clearHarnessSetup(harness?: string): void {
  let changed = false;
  if (harness === undefined) {
    if (slots.size > 0) {
      for (const slot of slots.values()) {
        if (slot.timer) clearTimeout(slot.timer);
      }
      slots.clear();
      chatPick = undefined;
      changed = true;
    }
  } else {
    const slot = slots.get(harness);
    if (slot) {
      if (slot.timer) clearTimeout(slot.timer);
      slots.delete(harness);
      if (chatPick === harness) chatPick = undefined;
      changed = true;
    }
  }
  runs++;
  if (changed) publish();
}

/// The person picked a model of a harness that runs here while setups ran: they go on in the
/// background, and none starts the chat once ready (the chip follows the new pick).
export function supersedeSetupPick(): void {
  if (chatPick === undefined) return;
  chatPick = undefined;
  publish();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// Every setup running now, and the one carrying the chat's pick.
export function useHarnessSetups(): HarnessSetups {
  return useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
}

/// Non-hook snapshot read of `harness`'s setup, for pure callers and fast regression tests.
export function getHarnessSetup(harness?: string): HarnessSetup | undefined {
  const id = harness ?? latest;
  return id === undefined ? undefined : state.setups.get(id);
}

/// `harness`'s setup, if any; with none named, the one started last.
export function useHarnessSetup(harness?: string): HarnessSetup | undefined {
  const { setups } = useHarnessSetups();
  const id = harness ?? latest;
  return id === undefined ? undefined : setups.get(id);
}

/// Test seam: no setup, and nothing of an earlier one still running.
export function resetHarnessSetupForTests(): void {
  clearHarnessSetup();
  latest = undefined;
}
