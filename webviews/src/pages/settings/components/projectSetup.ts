// Settings > Cloud > Project & Setup's rules, apart from drawing: who may see the page, and the order of the
// environments in its list.
import { cloudGate } from "../../../agent-session/acpmux/cloudGate";
import { compareLocale } from "../../../ui/compareLocale";
import type { CloudEnvironment } from "../../cloud/environmentModel";
import type { AccountsCmux } from "../ops";

/** The cmux account row's buttons while signed out, or while a sign-in is still running. */
const SIGNED_OUT = new Set(["cmux.signIn", "cmux.cancelSignIn", "cmux.continueInBrowser"]);
/** Only a signed-in account can be switched or signed out of. */
const SIGNED_IN = new Set(["cmux.signOut", "cmux.switchAccount"]);

/**
 * Whether the app's cmux account is signed in, read from the account row the host serves (AccountsCmux): its
 * buttons are the actions the host offers. Undefined when the row is not read yet, or offers neither.
 */
export function cmuxSignedIn(cmux: AccountsCmux | null | undefined): boolean | undefined {
  const buttons = cmux?.buttons;
  if (!buttons || buttons.length === 0) return undefined;
  let signedIn = false;
  for (let i = 0; i < buttons.length; i += 1) {
    const id = buttons[i]!.id;
    if (SIGNED_OUT.has(id)) return false;
    if (SIGNED_IN.has(id)) signedIn = true;
  }
  return signedIn ? true : undefined;
}

/**
 * What the page shows. `signIn`: the sign-in prompt, and nothing is read or written: an environment's variables
 * and secrets belong to an account, so the page never asks for them before it knows whose they are. `checking`:
 * the account row is still being read. `open`: the environments. An older host that answers no account row
 * (`accountsRead` with no answer) leaves it to the app, which refuses every environment request while signed
 * out (`cloud_disabled`, CloudEnvironmentRunner).
 */
export type ProjectSetupAccess = "checking" | "signIn" | "open";

export function projectSetupAccess(cmux: AccountsCmux | null | undefined, accountsRead: boolean): ProjectSetupAccess {
  const signedIn = cmuxSignedIn(cmux);
  if (signedIn === undefined) return accountsRead && !cmux ? "open" : accountsRead ? "signIn" : "checking";
  // The composer's rule (cloudGate.ts). A plan is not asked for: setting up an environment costs nothing, and
  // the server holds a start without a plan.
  return cloudGate(signedIn, { state: "unknown", id: null, maxSize: null }) === "signIn" ? "signIn" : "open";
}

function envRank(row: CloudEnvironment): number {
  return (row.is_default ? 0 : 2) + (row.scope === "personal" ? 0 : 1);
}

/** The Default first, then personal before team, then by name. */
export function orderedEnvironments(environments: readonly CloudEnvironment[]): CloudEnvironment[] {
  const out = environments.slice();
  if (out.length <= 1) return out;
  return out.sort((a, b) => envRank(a) - envRank(b) || compareLocale(a.name, b.name));
}

/** The environment to show: the one picked if it is still listed, else the Default, else the first. */
export function selectedEnvironment(
  environments: readonly CloudEnvironment[],
  picked: string | null,
): CloudEnvironment | undefined {
  let fallback: CloudEnvironment | undefined;
  for (let i = 0; i < environments.length; i += 1) {
    const row = environments[i]!;
    if (row.id === picked) return row;
    if (fallback === undefined && row.is_default) fallback = row;
  }
  return fallback ?? environments[0];
}
