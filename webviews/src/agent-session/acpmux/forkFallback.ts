/// RFD 0168 piece 2b, part 3: a new chat started from a Cloud chat goes to a fork of that chat's
/// machine when `_acpmux/place_chat` says `fork`; any refusal, error or timeout of the fork call falls
/// back to the reply's `placement` (the warm path), never a silent cold create. The daemon decides
/// the fallback and its one line (acpmux `fork_fallback.rs`); this file only carries it out.

/// The reply's `fork` field (acpmux `fork_place::to_json`).
export type ForkReply = { at: "fork"; machine: string; clientKey: string } | { at: "warm"; why: string };

/// The reply's `fallback` field (acpmux `fork_fallback::fallback`).
export type ForkFallback = { placement: unknown; forkTimeoutMs: number; line?: string };

/// Where the chat starts: on the copy, or on the fallback placement with the line to show (if any)
/// and why the fork did not happen.
export type ForkStart =
  | { on: "fork"; machine: string }
  | { on: "placement"; placement: unknown; line?: string; why?: string };

/// Default bound when an older daemon sends no `forkTimeoutMs`.
const DEFAULT_TIMEOUT_MS = 90_000;

export function parseFork(reply: unknown): { fork?: ForkReply; fallback?: ForkFallback } {
  if (!reply || typeof reply !== "object") return {};
  const { fork, fallback } = reply as Record<string, unknown>;
  const out: { fork?: ForkReply; fallback?: ForkFallback } = {};
  if (fork && typeof fork === "object") {
    const f = fork as Record<string, unknown>;
    if (f.at === "fork" && typeof f.machine === "string" && typeof f.clientKey === "string")
      out.fork = { at: "fork", machine: f.machine, clientKey: f.clientKey };
    else if (f.at === "warm") out.fork = { at: "warm", why: typeof f.why === "string" ? f.why : "" };
  }
  if (fallback && typeof fallback === "object") {
    const b = fallback as Record<string, unknown>;
    out.fallback = {
      placement: b.placement,
      forkTimeoutMs: typeof b.forkTimeoutMs === "number" && b.forkTimeoutMs > 0 ? b.forkTimeoutMs : DEFAULT_TIMEOUT_MS,
      ...(typeof b.line === "string" && b.line ? { line: b.line } : {}),
    };
  }
  return out;
}

/// Carries out a place_chat reply. `forkCall` is `cloud.machine.fork` (it answers the copy's
/// machine id, or rejects or answers nothing on refusal). Never rejects: every failure is the
/// fallback placement, with its line when that is a fresh machine.
export async function startOnForkOrFallback(
  reply: unknown,
  forkCall: (machine: string, clientKey: string) => Promise<string | undefined>,
): Promise<ForkStart> {
  const { fork, fallback } = parseFork(reply);
  const placement = (reply as { placement?: unknown } | undefined)?.placement;
  const fall = (why?: string): ForkStart => ({
    on: "placement",
    placement: fallback?.placement ?? placement,
    ...(fallback?.line ? { line: fallback.line } : {}),
    ...(why ? { why } : {}),
  });
  if (!fork) return fall();
  if (fork.at === "warm") return fall(fork.why);
  const timeoutMs = fallback?.forkTimeoutMs ?? DEFAULT_TIMEOUT_MS;
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const copy = await Promise.race([
      forkCall(fork.machine, fork.clientKey),
      new Promise<"timeout">((resolve) => {
        timer = setTimeout(() => resolve("timeout"), timeoutMs);
      }),
    ]);
    if (copy === "timeout") return fall(`the fork of ${fork.machine} took over ${Math.round(timeoutMs / 1000)} s`);
    if (typeof copy !== "string" || !copy) return fall(`the fork of ${fork.machine} was refused`);
    return { on: "fork", machine: copy };
  } catch (err) {
    return fall(`the fork of ${fork.machine} failed: ${err instanceof Error ? err.message : String(err)}`);
  } finally {
    if (timer) clearTimeout(timer);
  }
}
