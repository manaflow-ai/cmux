// The model picker's sign-in on this Mac (QuickModelColumns): a signed-out agent signs in in the
// account card, in the same card a chat and the New Tab's rows use (CloudSignIn: the page, Copy link, a
// device code, a pasted code, an API key), never a terminal tab running its login command.
import { createContext, useContext } from "react";
import { type CloudSignIn, type LoginAgent, loginAgent } from "./cloudAgentLogin";

/// The agent whose own login a picker entry signs in: the entry's id is the agent's (`agy` is
/// Antigravity's CLI). A route or launcher (`claude-sr2`, `claude-cr`) signs in its own way: undefined.
export function machineSignInAgent(harness: string | undefined): LoginAgent | undefined {
  const leaf = harness?.split("/").pop();
  return leaf === "agy" ? "antigravity" : loginAgent(leaf);
}

/// The card for `harness` on this Mac, or undefined where the daemon cannot sign it in here (no
/// `agent_login_machine`, a route, a chat on another machine): the picker keeps its older way.
export type HarnessSignIn = (harness: string) => CloudSignIn | undefined;

export const HarnessSignInContext = createContext<HarnessSignIn | undefined>(undefined);

export const useHarnessSignIn = () => useContext(HarnessSignInContext);
