// A model picked whose harness this Mac cannot run yet (Lawrence 2026-11-07: "we should make it
// possible to search for any model in cmux model picker and it needs to 'just work' aka download
// the relevant harness"): its CLI installs in place (the Harnesses page's own install command, run
// on the host; no terminal), acpmux looks for it again, a signed-out harness signs in through its
// login (the same terminal tab Log In opens), and then the composer starts the chat on the picked
// model (ComposerPickers). One setup at a time, page-wide, so the model menu and its chip show the
// same progress however often the menu opens and closes; a new pick replaces it.
import { useSyncExternalStore } from "react";
import { confirmedLogin, discoverAfterInstall, type HarnessHealth, needsLogin } from "./harnessHealthNoticeModel";
import { loginFor } from "./localAccountSignIn";
import { HostCommandFailed, runHostCommand } from "./harnesses/hostCommand";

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
  | { kind: "failed"; reason?: string; reasonKey?: "harnesses.commandFailed" | "harnesses.stillCannotRun" };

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

let current: HarnessSetup | undefined;
let deps: SetupDeps | undefined;
/// The login command a waiting sign-in runs.
let login: string | undefined;
/// Bumped by every new pick, cancel and reset: work of an older one stops at its next step.
let generation = 0;
let timer: ReturnType<typeof setTimeout> | undefined;
const listeners = new Set<() => void>();

function publish(next: HarnessSetup | undefined) {
  current = next;
  for (const listener of listeners) listener();
}

function phase(run: number, next: SetupPhase) {
  if (run !== generation || !current) return;
  if (timer) clearTimeout(timer);
  timer = undefined;
  publish({ ...current, phase: next });
  // A ready harness acpmux never lists fails rather than leaving the chip on Starting, unless
  // acpmux learned meanwhile that it is signed out: a fresh install reads "unknown" until its first
  // model probe answers "Authentication required" (Cursor, 2026-12-13), and that is a Sign In.
  if (next.kind === "ready") waitForListing(run, deps, current.pick.harness);
}

/// Looks again every `listMs` while acpmux still reads the ready harness as one that runs, up to
/// LIST_SETTLE_LOOKS looks: a large CLI's first start (oh-my-pi's 302 MB `omp`, 2026-12-13) can
/// outlast one look, and that is no program that cannot run.
function waitForListing(run: number, setup: SetupDeps | undefined, id: string, looks = 0) {
  timer = setTimeout(() => {
    timer = undefined;
    void notListed(run, setup, id, looks + 1);
  }, setup?.listMs ?? LIST_MS);
}

/// The ready harness acpmux still does not list: its sign-in when acpmux now finds it signed out,
/// else the failure for a program cmux cannot run.
async function notListed(run: number, setup: SetupDeps | undefined, id: string, looks: number) {
  const checked = setup ? await health(run, setup, id, false) : undefined;
  if (!alive(run) || current?.phase.kind !== "ready") return;
  // acpmux still reads it ready (health's own look refreshed the catalog): keep waiting, bounded.
  if (checked?.verdict === "ready" && !needsLogin(checked.auth) && looks < LIST_SETTLE_LOOKS) {
    waitForListing(run, setup, id, looks);
    return;
  }
  const owed = checked?.verdict === "installed-signed-out" || needsLogin(checked?.auth);
  const command = owed ? checked?.login?.trim() || login || loginFor([], [], id) : undefined;
  if (command) {
    login = command;
    phase(run, { kind: "signIn" });
    return;
  }
  phase(run, { kind: "failed", reasonKey: "harnesses.stillCannotRun" });
}

const alive = (run: number) => run === generation;

/// The harness's health as acpmux checks it now (`rescan`: after an install, it looks for the CLI
/// again first); undefined when the host did not answer.
async function health(run: number, setup: SetupDeps, id: string, rescan: boolean): Promise<HarnessHealth | undefined> {
  try {
    const reply = (await setup.native("harness.health", {
      id,
      refresh: true,
      ...(rescan ? { rescan: true } : {}),
    })) as {
      health?: HarnessHealth | null;
    } | null;
    return reply?.health?.id === id ? reply.health : undefined;
  } catch {
    return undefined;
  } finally {
    if (alive(run)) await setup.refreshCatalog?.().catch(() => undefined);
  }
}

/// One pick's setup: install (when it needs one), look again, sign in (when it needs one), ready.
/// `gesture`: the pick's own gesture is still unspent, so a login terminal may open at once.
async function setUp(run: number, setup: SetupDeps, id: string, gesture: boolean) {
  if (setup.install) {
    phase(run, { kind: "installing" });
    try {
      const ended = await runHostCommand(setup.native, setup.install, {
        ...(setup.cwd ? { cwd: setup.cwd } : {}),
        alive: () => alive(run),
        onLine: (line) => phase(run, { kind: "installing", line }),
      });
      if (ended === "stopped") return;
    } catch (error) {
      phase(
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
  if (!alive(run)) return;
  phase(run, { kind: "checking" });
  const checked = setup.install
    ? await discoverAfterInstall(
        () => health(run, setup, id, true),
        () => alive(run),
        setup.pollMs,
      )
    : await health(run, setup, id, false);
  if (!alive(run)) return;
  // A successful installer exit can leave the executable outside the host's PATH.
  // Older hosts omit verdict, but can still provide a path or an explicit auth check.
  if (
    checked?.verdict === "missing" ||
    (setup.install &&
      !checked?.verdict &&
      !checked?.path &&
      !checked?.version &&
      !confirmedLogin(checked, id) &&
      !needsLogin(checked?.auth))
  ) {
    phase(run, { kind: "failed", reasonKey: "harnesses.stillCannotRun" });
    return;
  }
  const signedOut =
    checked?.verdict === "installed-signed-out" ||
    needsLogin(checked?.auth) ||
    (!!setup.login && !confirmedLogin(checked, id));
  if (!signedOut) {
    phase(run, { kind: "ready" });
    return;
  }
  login = checked?.login?.trim() || setup.login || loginFor([], [], id);
  if (!login) {
    phase(run, { kind: "failed", reasonKey: "harnesses.stillCannotRun" });
    return;
  }
  if (gesture) await signIn(run, setup, id);
  else phase(run, { kind: "signIn" });
}

/// Opens the login terminal and waits (bounded) until acpmux finds the harness signed in.
async function signIn(run: number, setup: SetupDeps, id: string) {
  if (!login) return;
  // Signing in from here on, so a second click while the host opens the tab opens no second one.
  phase(run, { kind: "signingIn" });
  if (!(await setup.logIn(login).catch(() => false))) {
    phase(run, { kind: "signIn" });
    return;
  }
  const ends = Date.now() + (setup.waitMs ?? WAIT_MS);
  while (alive(run) && Date.now() < ends) {
    await new Promise((resolve) => setTimeout(resolve, setup.pollMs ?? POLL_MS));
    if (!alive(run)) return;
    // Only an answered check ends the wait: an unanswered one is no sign-in.
    const checked = await health(run, setup, id, false);
    if (confirmedLogin(checked, id)) {
      phase(run, { kind: "ready" });
      return;
    }
  }
  // The wait ended: Sign In again is the person's.
  phase(run, { kind: "signIn" });
}

/// Starts setting up `pick`'s harness, replacing any setup still running (its command stops).
/// Call it straight from the pick: the install and a login terminal run on the pick's gesture.
export function startHarnessSetup(pick: SetupPick, next: SetupDeps): void {
  const run = ++generation;
  deps = next;
  login = next.login;
  if (timer) clearTimeout(timer);
  timer = undefined;
  publish({
    pick,
    phase: next.install ? { kind: "installing" } : { kind: "checking" },
    ...(next.docsUrl ? { docsUrl: next.docsUrl } : {}),
  });
  void setUp(run, next, pick.harness, true);
}

/// The strip's Sign In: opens the login terminal on this click, then waits for the sign-in.
export function signInHarnessSetup(): void {
  if (current?.phase.kind !== "signIn" || !deps) return;
  void signIn(generation, deps, current.pick.harness);
}

/// Try Again on a failed setup: the same pick, from its start.
export function retryHarnessSetup(): void {
  if (!current || !deps || current.phase.kind !== "failed") return;
  startHarnessSetup(current.pick, deps);
}

/// Drops the setup: Cancel, or the composer took the ready pick and starts the chat.
export function clearHarnessSetup(): void {
  generation++;
  if (timer) clearTimeout(timer);
  timer = undefined;
  deps = undefined;
  login = undefined;
  if (current) publish(undefined);
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/// The setup a pick started, if any.
export function useHarnessSetup(): HarnessSetup | undefined {
  return useSyncExternalStore(
    subscribe,
    () => current,
    () => current,
  );
}

/// Test seam: no setup, and nothing of an earlier one still running.
export function resetHarnessSetupForTests(): void {
  clearHarnessSetup();
}
