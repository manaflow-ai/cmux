// Files another app sent to this chat (Leo, 2026-11-08: "wow. those NEED to be written down
// and FIXED and IMPROVED", on a screenshot that could not reach a chat from another app): the Send to
// cmux Chat service, an image opened with cmux or dropped on its Dock icon. The host holds them and
// sends the page `attachExternal`; the page takes them (`chat.attach.external`) and adds them to the
// composer as a drop's files, so a chat on this Mac links each where it is and its chip says which
// app it came from (`external`, attachmentSources.ts). `chat.composer.get` reads the composer back
// through `composerReadback`.
import { withoutInlineTokens, type ComposerAttachment } from "../attachments";

type Call = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// The files of the host's `{files: [{name, type, data}]}` answer, each `data` its bytes as base64.
/// One without a name, or whose data is not base64, is left out.
export function externalFiles(value: unknown): File[] {
  const files = (value as { files?: unknown } | null | undefined)?.files;
  if (!Array.isArray(files) || files.length === 0) return [];
  const out: File[] = [];
  for (let i = 0; i < files.length; i += 1) {
    const { name, type, data } = (files[i] ?? {}) as { name?: unknown; type?: unknown; data?: unknown };
    if (typeof name !== "string" || !name || typeof data !== "string") continue;
    try {
      const binary = atob(data);
      const bytes = new Uint8Array(binary.length);
      for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index);
      out.push(new File([bytes], name, typeof type === "string" && type ? { type } : undefined));
    } catch {
      // Skip invalid base64 entries.
    }
  }
  return out;
}

/// The files the host holds for this chat, once (`chat.attach.external`); none from an older host.
export async function takeExternalFiles(call: Call): Promise<File[]> {
  try {
    return externalFiles(await call("chat.attach.external", {}));
  } catch {
    return [];
  }
}

/// Takes the host's files into the composer `composer` answers, with the keyboard, on the
/// `attachExternal` command. Without a composer nothing is asked, so the host keeps them, and the
/// answer is false: the page asks again when its composer mounts (only then, so a composer that
/// mounts with no command before it asks nothing).
export function takeExternalInto(
  composer: () => { attachFiles(files: File[], kind: "external"): void; focus(): void } | null | undefined,
  call: Call,
): boolean {
  if (!composer()) return false;
  void takeExternalFiles(call).then((files) => {
    const target = composer();
    if (!files.length || !target) return;
    target.attachFiles(files, "external");
    target.focus();
  });
  return true;
}

/// What `chat.composer.get` answers of the composer: its typed text (without the places of chips
/// set in it) and each chip's name, type, size and the name of the app it came from (empty when none).
export type ComposerReadback = {
  text: string;
  attachments: { name: string; mimeType: string; bytes: number; source: string }[];
  /// Why this page's last chat start was refused or failed, its prompt handed back to the composer
  /// (App.tsx's two restore paths), or null. A composer that reads the prompt it sent with no
  /// session says the start failed; this says why (feature-flows walk 46193898742 could not).
  start_refused: { error: string; at: number } | null;
};

let lastStartRefusal: { error: string; at: number } | null = null;

/// The words of a refused start: the error's message, with its code, reason and detail when it has
/// them (a host refusal's reason names which start folder failed, `path.no_start_folder`).
export function startRefusalText(error: unknown): string {
  const fields = error as { code?: unknown; reason?: unknown; detail?: unknown } | null;
  const code = fields?.code;
  let message: string;
  if (error instanceof Error) {
    message = error.message;
  } else if (typeof error === "string") {
    message = error;
  } else {
    try {
      message = JSON.stringify(error) ?? String(error);
    } catch {
      message = String(error);
    }
  }
  const codeStr = typeof code === "string" || typeof code === "number" ? String(code) : undefined;
  let text = codeStr !== undefined && !message.includes(codeStr) ? `${codeStr}: ${message}` : message;
  const reason = fields?.reason;
  if (typeof reason === "string" && reason !== "" && !text.includes(reason)) text += ` (${reason})`;
  const detail = fields?.detail;
  if (typeof detail === "string" && detail !== "" && !text.includes(detail)) text += ` (${detail})`;
  return text.length > 300 ? text.slice(0, 300) : text;
}

/// Notes a start whose prompt went back to the composer, for `chat.composer.get`.
export function noteStartRefused(error: unknown, now: number = Date.now()): void {
  lastStartRefusal = { error: startRefusalText(error), at: now };
}

/// Test seam: forget the last refusal.
export function resetStartRefused(): void {
  lastStartRefusal = null;
}

export function composerReadback(draft: {
  text: string;
  attachments: readonly ComposerAttachment[];
}): ComposerReadback {
  const attachments: ComposerReadback["attachments"] = [];
  for (let i = 0; i < draft.attachments.length; i += 1) {
    const chip = draft.attachments[i]!;
    attachments.push({
      name: chip.name,
      mimeType: chip.mimeType,
      bytes: chip.size,
      source: chip.source?.name ?? "",
    });
  }
  return {
    text: withoutInlineTokens(draft.text),
    attachments,
    start_refused: lastStartRefusal,
  };
}
