import type { StringKey, Translate } from "./i18n";

/// What a person reads when a chat did not start for a reason that starting it again does not change:
/// what is wrong and what they can do, never "Try again". Keyed on acpmux's `data.reason`, never its
/// words. `start_refusal_codes.json` (acpmux) lists every code a start can end with: acpmux's test
/// keeps it complete, startRefusedText.test.ts keeps a text here for each of its `final` codes.
const REFUSED_TEXT: Readonly<Record<string, StringKey>> = {
  "remote.sandbox_refused": "startRefused.machine",
  "remote.start_refused": "startRefused.folderOrAgent",
  "session_new.invalid_params": "startRefused.folderOrAgent",
  "remote.executable_refused": "startRefused.agentElsewhere",
  "remote.mode_not_asking": "startRefused.agentElsewhere",
  "remote.cwd_missing": "startRefused.folder",
  "remote.cwd_not_checkout": "startRefused.gitFolder",
  "remote.chat_folder_unusable": "startRefused.chatFolder",
  "remote.credential_expiring": "startRefused.claudeSignIn",
  "harness.terminal": "startRefused.terminalAgent",
  "session_new.bad_request": "startRefused.agentUnknown",
  "model.ambiguous": "startRefused.model",
  peer_version_skew: "startRefused.update",
  "session_new.method_not_found": "startRefused.update",
  "trust.peer_unsupported": "startRefused.update",
  "version.incompatible": "startRefused.update",
  policy_unenforceable: "startRefused.cannotAsk",
};

/// Codes a named agent's card already words with the agent's name (startFailure.ts, startRefusal.ts):
/// these are for a start with no card, or with no agent to name.
const UNNAMED_TEXT: Readonly<Record<string, StringKey>> = {
  agent_launch_disabled: "startRefused.agentsOff",
  "agent.sign_in_required": "switch.signInRequiredUnnamed",
  "auth.expired": "switch.signInRequiredUnnamed",
  "auth.signed_out": "switch.signInRequiredUnnamed",
  "agent.not_installed": "switch.notInstalledUnnamed",
  "route.invalid": "switch.routeUnavailableUnnamed",
  "route.not_found": "switch.routeUnavailableUnnamed",
  "route.settings_secret": "switch.routeUnavailableUnnamed",
  "route.unavailable": "switch.routeUnavailableUnnamed",
};

/// Kinds a failed turn has words for already ("The agent" as `{harness}`).
const TURN_TEXT: Readonly<Record<string, StringKey>> = {
  "account.disabled": "turn.failure.accountDisabled",
  "credentials.needs_mac": "turn.failure.needsMac",
  "daemon.login_session_ended": "turn.failure.loginEnded",
  "disk.full": "turn.failure.diskFull",
  "model.unrecognized": "turn.failure.modelNotFound",
  "usage.limit": "turn.failure.usageLimit",
};

function own(table: Readonly<Record<string, StringKey>>, code: unknown): StringKey | undefined {
  return typeof code === "string" && Object.hasOwn(table, code) ? table[code] : undefined;
}

function reasonOf(error: unknown): unknown {
  return typeof error === "object" && error !== null ? (error as { reason?: unknown }).reason : undefined;
}

/// `error`'s reason when it is one ``refusedText`` words: the code the start-failed card keeps.
export function refusedReason(error: unknown): string | undefined {
  const reason = reasonOf(error);
  return own(REFUSED_TEXT, reason) ? (reason as string) : undefined;
}

/// The sentence for a refusal `code`, whatever the agent.
export function refusedText(t: Translate, code: unknown): string | undefined {
  const key = own(REFUSED_TEXT, code);
  return key && t(key);
}

/// The sentence for a start with no agent to name: ``refusedText``, the unnamed ones, else what a
/// failed turn of the same kind says.
export function unnamedRefusedText(t: Translate, error: unknown): string | undefined {
  const reason = reasonOf(error);
  const said = refusedText(t, reason);
  if (said) return said;
  const key = own(UNNAMED_TEXT, reason);
  if (key) return t(key);
  const turn = own(TURN_TEXT, reason);
  return turn && t(turn, { harness: t("turn.failure.theAgent") });
}
