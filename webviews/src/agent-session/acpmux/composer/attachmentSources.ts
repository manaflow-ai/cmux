// Where an attachment came from (Leo, 2026-10-29: "Also, I guess it's, like, you know, be
// interesting to add, like, attributions for screenshots and attachments and whatnot, right? I think,
// like, Spotlight has an interesting feature for that, where just at the top right, there's a little
// icon that says, Oh, hey, this came from Cmax, this came from Claude, or whatever."). The host says
// it (AttachmentSource.swift): a paste's pasteboard owner, a drop's dragging app, a file's own
// metadata, cmux's own captures. The page never guesses one: an unknown source is none.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { AttachmentSource, SourceKind } from "../attachments";
import { attachmentSource } from "../attachments";
import { postNative } from "../native";

/// How long the host may take to say where a drop's or paste's files came from; past it they have
/// no source (the chips never wait for it).
export const SOURCES_DEADLINE_MS = 1500;

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// The host's answer to `method`: the page's direct action when it has one (the gallery, a test), else the bridge.
export const callHost: Call = (method, params) => {
  const direct = window.cmuxAcpmuxActions?.[method];
  return direct ? Promise.resolve(direct(params)) : postNative(method, params);
};

function emptySources(count: number): (AttachmentSource | undefined)[] {
  const out: (AttachmentSource | undefined)[] = [];
  for (let i = 0; i < count; i += 1) out.push(undefined);
  return out;
}

/// The host's `chat.attach.source {kind, names, gestureAt}` answer for `files`: each file's source in
/// order, undefined for one it does not know (and for all of them from an older host, or past the
/// deadline: a late answer is dropped). `gestureAt`: when the page took the gesture (`Date.now()`,
/// the Mac's own clock, as the host's). The host answers only from a record made before it, so an ask
/// that reaches the host late never takes a newer gesture's record (AgentPaneDroppedPaths.swift).
export async function attachSources(
  kind: SourceKind,
  files: readonly File[],
  call: Call = callHost,
  gestureAt: number = Date.now(),
): Promise<(AttachmentSource | undefined)[]> {
  if (files.length === 0) return [];
  let timer: ReturnType<typeof setTimeout> | undefined;
  let settled = false;
  const nowAt = Date.now();
  const dueAt = nowAt + SOURCES_DEADLINE_MS;
  let stopVisibility: (() => void) | undefined;

  const clearDeadline = () => {
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };

  const late = new Promise<undefined>((resolve) => {
    const finishLate = () => {
      if (settled) return;
      settled = true;
      stopVisibility?.();
      stopVisibility = undefined;
      clearDeadline();
      resolve(undefined);
    };
    const arm = (delay: number) => {
      if (settled || timer !== undefined) return;
      // timeout: bounded deadline for host attachment-source attribution while page is visible
      timer = setTimeout(() => {
        timer = undefined;
        if (settled || isPageHidden()) return;
        const remaining = dueAt - Date.now();
        if (remaining > 0) {
          arm(remaining);
          return;
        }
        finishLate();
      }, delay);
    };
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (settled) return;
      if (hidden) {
        clearDeadline();
        return;
      }
      const remaining = dueAt - Date.now();
      if (remaining > 0) arm(remaining);
      else finishLate();
    });
    if (!isPageHidden()) arm(SOURCES_DEADLINE_MS);
  });

  const names: string[] = [];
  for (let i = 0; i < files.length; i += 1) names.push(files[i]!.name);

  try {
    const answer = await Promise.race([
      call("chat.attach.source", { kind, names, gestureAt }).catch(() => undefined),
      late,
    ]);
    const sources = (answer as { sources?: unknown } | null | undefined)?.sources;
    if (!Array.isArray(sources) || sources.length !== files.length) return emptySources(files.length);
    const out: (AttachmentSource | undefined)[] = [];
    for (let i = 0; i < sources.length; i += 1) out.push(attachmentSource(sources[i]));
    return out;
  } finally {
    settled = true;
    stopVisibility?.();
    stopVisibility = undefined;
    clearDeadline();
  }
}
