/// Where a composer command that starts a chat starts it (Leo, 2026-11-06: "Shared chat commands
/// can start in cloud."). The option is the CLI's own: `cmux chat --on cloud` starts a chat in
/// `--on here|cloud` on a slash command that starts a chat (`/side`, `/cd`): the command-line form
/// of the composer's Where menu (`cmux chat --on cloud`). `/side --on cloud` in a new chat picks
/// Cloud, and `/cd --on cloud` in a new chat picks its folder and Cloud, so its first Send is the
/// composer's own `cloud.startChat` with the Environment chip's pick (Auto by default). From a
/// started chat, `/side --on cloud` and `/cd --on cloud` open New Cloud Chat with the prompt or
/// folder handed to it (below), and that tab's first Send is the same Cloud start. `--on here` (or
/// no `--on`) keeps a command where it ran before: where the chat runs.

export type CommandPlace = "here" | "cloud";

/// The place a command's arguments name, and the arguments without it. `--on` goes first:
/// `/side --on cloud fix the tests`, `/cd --on=cloud ~/src` is refused only for its `~`.
/// `refused`: an `--on` the composer cannot start a chat in (a VM or a device: `cmux chat --on`
/// takes those, the composer's Where menu picks them).
export type PlacedArgs = { place?: CommandPlace; rest: string } | { refused: true; on: string };

const UNICODE_WS = /\s/;

function isSpaceAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c < 128) return c === 32 || (c >= 9 && c <= 13);
  return UNICODE_WS.test(text[index]!);
}

function hasNonWhitespace(text: string): boolean {
  for (let i = 0, len = text.length; i < len; i++) {
    if (!isSpaceAt(text, i)) return true;
  }
  return false;
}

function equalsAsciiLowerRange(text: string, start: number, end: number, lowerTarget: string): boolean {
  const len = lowerTarget.length;
  if (end - start !== len) return false;
  for (let i = 0; i < len; i++) {
    let c = text.charCodeAt(start + i);
    if (c >= 65 && c <= 90) c |= 32;
    if (c !== lowerTarget.charCodeAt(i)) return false;
  }
  return true;
}

export function commandPlace(args: string | undefined): PlacedArgs {
  if (!args) return { rest: "" };
  const len = args.length;
  let start = 0;
  while (start < len && isSpaceAt(args, start)) start += 1;
  let end = len;
  while (end > start && isSpaceAt(args, end - 1)) end -= 1;
  if (
    end - start < 4 ||
    args.charCodeAt(start) !== 45 ||
    args.charCodeAt(start + 1) !== 45 ||
    args.charCodeAt(start + 2) !== 111 ||
    args.charCodeAt(start + 3) !== 110
  ) {
    return { rest: start === 0 && end === len ? args : args.slice(start, end) };
  }
  const afterFlag = start + 4;
  if (afterFlag === end) return { refused: true, on: "" };
  let onStart: number;
  let onEnd: number;
  if (args.charCodeAt(afterFlag) === 61) {
    onStart = afterFlag + 1;
    onEnd = onStart;
    while (onEnd < end && !isSpaceAt(args, onEnd)) onEnd += 1;
  } else if (isSpaceAt(args, afterFlag)) {
    onStart = afterFlag + 1;
    while (onStart < end && isSpaceAt(args, onStart)) onStart += 1;
    onEnd = onStart;
    while (onEnd < end && !isSpaceAt(args, onEnd)) onEnd += 1;
  } else {
    return { rest: start === 0 && end === len ? args : args.slice(start, end) };
  }
  let restStart = onEnd;
  while (restStart < end && isSpaceAt(args, restStart)) restStart += 1;
  const rest = restStart < end ? args.slice(restStart, end) : "";
  if (equalsAsciiLowerRange(args, onStart, onEnd, "here")) return { place: "here", rest };
  if (equalsAsciiLowerRange(args, onStart, onEnd, "cloud")) return { place: "cloud", rest };
  return { refused: true, on: onStart === onEnd ? "" : args.slice(onStart, onEnd).toLowerCase() };
}

/// What a started chat's `/side --on cloud` or `/cd --on cloud` hands the New Cloud Chat tab it
/// opens: the prompt for its composer, or the folder it starts in. The page keeps it in the panes'
/// shared web data store (cloudRun.ts CloudStartKeyStore) under a one-time token, and the app hands
/// only that token to the new tab (`action.run palette.newCloudChat {handoff}`, the handshake's
/// `cloudStartHandoff`). Only the tab with the token reads it, once, within its time.
/// `agent`: a started Cloud chat's pick of another agent in the model picker (ComposerPickers.tsx,
/// cmux#51731): the new Cloud chat starts on it, whatever this Mac last picked in its folder.
export type HandedCloudStart = { prompt?: string; cwd?: string; agent?: { harness: string; model?: string } };

export type HandoffStore = {
  getItem(name: string): string | null;
  setItem(name: string, value: string): void;
  removeItem(name: string): void;
};

const HANDED_CLOUD_START = "cmux.cloudCommand.handoff.";
/// The new tab opens within a second or two; a hand-off older than this is no one's.
export const HANDED_CLOUD_START_TTL_MS = 60_000;

/// Keeps `start` for the tab the app opens with the returned token; undefined when nothing could be
/// kept (the tab then opens without it). `token`: tests name one.
export function handCloudStart(
  store: HandoffStore | undefined,
  start: HandedCloudStart,
  now: number,
  token: string = crypto.randomUUID(),
): string | undefined {
  try {
    if (!store) return undefined;
    store.setItem(HANDED_CLOUD_START + token, JSON.stringify({ ...start, at: now }));
    return token;
  } catch {
    return undefined;
  }
}

/// Drops a hand-off whose tab did not open (the app refused New Cloud Chat).
export function dropHandedCloudStart(store: HandoffStore | undefined, token: string | undefined): void {
  if (!token) return;
  try {
    store?.removeItem(HANDED_CLOUD_START + token);
  } catch {
    // Nothing to drop it from.
  }
}

/// The hand-off `token` names, taken once: a second read, another token, or one past its time get
/// nothing.
export function takeHandedCloudStart(
  store: HandoffStore | undefined,
  token: string,
  now: number,
): HandedCloudStart | undefined {
  let kept: { prompt?: unknown; cwd?: unknown; agent?: unknown; at?: unknown } | undefined;
  try {
    const text = store?.getItem(HANDED_CLOUD_START + token);
    kept = text ? JSON.parse(text) : undefined;
  } catch {
    kept = undefined;
  }
  dropHandedCloudStart(store, token);
  if (!kept || typeof kept !== "object") return undefined;
  const at = typeof kept.at === "number" ? kept.at : Number.NaN;
  const age = now - at;
  if (!(age >= 0 && age <= HANDED_CLOUD_START_TTL_MS)) return undefined;
  const out: HandedCloudStart = {};
  if (typeof kept.prompt === "string" && hasNonWhitespace(kept.prompt)) out.prompt = kept.prompt;
  if (typeof kept.cwd === "string" && kept.cwd.charCodeAt(0) === 47) out.cwd = kept.cwd;
  const agent = handedAgent(kept.agent);
  if (agent) out.agent = agent;
  return out;
}

/// A handed agent pick, as rememberPick (lastPick.ts) takes one: a harness id and an optional model.
function handedAgent(value: unknown): { harness: string; model?: string } | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { harness, model } = value as { harness?: unknown; model?: unknown };
  if (typeof harness !== "string" || !harness || harness.length > 128) return undefined;
  if (typeof model === "string" && model && model.length <= 256) return { harness, model };
  return { harness };
}

/// The one place a new chat page reads its hand-off: from its first handshake (never a
/// reconnect's, never a chat's that has a session), by the token the app handed it. It answers the
/// handshake as the page reads it, with Cloud picked and the prompt in its composer (or New Tab
/// field) unless the app seeded one, and the folder the page then opens in (`chooseProject`).
export function receiveHandedCloudStart<
  T extends { sessionId?: string; draft?: string; newTab?: unknown; pickCloud?: unknown; cloudStartHandoff?: unknown },
>(
  host: T,
  reconnect: boolean,
  store: HandoffStore | undefined,
  now: number,
): { host: T; folder?: string; agent?: { harness: string; model?: string } } {
  const token = host.cloudStartHandoff;
  if (reconnect || host.sessionId || typeof token !== "string" || !token) return { host };
  const handed = takeHandedCloudStart(store, token, now);
  if (!handed) return { host };
  const prompt = handed.prompt;
  const page = host.newTab;
  const pageObject = typeof page === "object" && page !== null ? (page as Record<string, unknown>) : undefined;
  let newTab = page;
  if (page === true || pageObject) {
    const nextPage: Record<string, unknown> = pageObject ? { ...pageObject } : {};
    if (prompt) {
      const pageDraft =
        typeof pageObject?.draft === "string" && hasNonWhitespace(pageObject.draft) ? pageObject.draft : undefined;
      nextPage.draft = pageDraft ?? prompt;
    }
    if (handed.cwd) nextPage.cwd = handed.cwd;
    newTab = nextPage;
  }
  const nextHost: T = { ...host, pickCloud: true };
  if (prompt && !(typeof host.draft === "string" && hasNonWhitespace(host.draft))) nextHost.draft = prompt;
  if (newTab !== undefined) nextHost.newTab = newTab;
  const result: { host: T; folder?: string; agent?: { harness: string; model?: string } } = { host: nextHost };
  if (handed.cwd) result.folder = handed.cwd;
  if (handed.agent) result.agent = handed.agent;
  return result;
}

/// The panes' shared web data store, when this page has one.
export function handoffStore(): HandoffStore | undefined {
  try {
    return typeof window === "undefined" ? undefined : window.localStorage;
  } catch {
    return undefined;
  }
}
