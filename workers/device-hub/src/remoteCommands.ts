/**
 * The audit of what another of the person's machines asked a machine's terminals to do (Leo,
 * 2026-11-29: "oh and we should be able to just send commands to the remote machine by default,
 * mac or linux or windows"). The machine whose terminals opened (the host) posts one entry per
 * terminal it opened for another machine, with the command it was asked to run
 * (`POST /v1/audit/remote-commands`, PROTOCOL.md). The host is the caller: the entry names the
 * caller as its host, so no device can write an entry about another device's terminals.
 */
import { badRequest } from "./errors";

/** The characters of a command an entry keeps (acpmux `session_audit::COMMAND_MAX`). */
export const COMMAND_MAX = 1024;
export const ACTIONS = ["command", "terminal_opened"] as const;
export const RESULTS = ["ok", "error", "no_reply", "sent"] as const;
/** The daemon verbs that open a terminal (acpmux `session_audit::VERBS`). */
export const VERBS = ["create-workspace", "create-terminal", "new-tab", "new-pane", "new-pane-right", "new-row", "split"] as const;

/** One posted entry, checked. */
export interface RemoteCommand {
  action: (typeof ACTIONS)[number];
  verb: (typeof VERBS)[number];
  command: string | null;
  result: (typeof RESULTS)[number];
  code: string | null;
  /** The asking machine's name as the host's book lists it. */
  viewerMachine: string | null;
}

function oneOf<T extends string>(v: unknown, field: string, allowed: readonly T[]): T {
  if (typeof v !== "string" || !(allowed as readonly string[]).includes(v)) throw badRequest(`${field} must be one of ${allowed.join(", ")}`);
  return v as T;
}

function optional(v: unknown, field: string, max: number): string | null {
  if (v === undefined || v === null) return null;
  if (typeof v !== "string" || v.length > max) throw badRequest(`${field} must be a string of at most ${max} characters`);
  return v.length ? v : null;
}

/** The body of `POST /v1/audit/remote-commands`, checked; a bad one is a 400. */
export function parseRemoteCommand(body: Record<string, unknown>): RemoteCommand {
  const action = oneOf(body.action, "action", ACTIONS);
  const command = optional(body.command, "command", COMMAND_MAX);
  if (action === "command" && command === null) throw badRequest("a command entry names its command");
  if (action === "terminal_opened" && command !== null) throw badRequest("a terminal_opened entry has no command");
  return {
    action,
    verb: oneOf(body.verb, "verb", VERBS),
    command,
    result: oneOf(body.result, "result", RESULTS),
    code: optional(body.code, "code", 64),
    viewerMachine: optional(body.viewerMachine, "viewerMachine", 128),
  };
}

/** The entry's `detail`: what History words (cmux-rd-core `rd_devices::settings`). */
export function remoteCommandDetail(e: RemoteCommand): string {
  return JSON.stringify({
    action: e.action,
    verb: e.verb,
    ...(e.command === null ? {} : { command: e.command }),
    result: e.result,
    ...(e.code === null ? {} : { code: e.code }),
    ...(e.viewerMachine === null ? {} : { by: e.viewerMachine }),
  });
}
