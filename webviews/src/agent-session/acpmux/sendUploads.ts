// Attachments too large to go inline in a prompt with no saved copy (an older draft's PDF, a
// recording, an image whose original did not upload) upload at the person's Send and go as links
// (promptBudget.ts `uploadsToFit`). The Send is one gesture, and the prompt needs it: so the page
// reserved it as the prompt's ticket, bound to the chat (direct.ts `bindSendGesture`), and each
// `chat.upload.begin` carries that ticket, which the host holds while the upload runs instead of
// spending a gesture (CmuxNextAgentPane AgentPaneModel+UploadHolds.swift). The prompt then goes
// under the ticket.
import { utf8Encoder } from "../../ui/utf8";
import { savedAttachment, type ComposerAttachment } from "./attachments";
import { uploadToMachine } from "./cloudUploads";
import { translate } from "./i18n";

export type SendPrompt = { sessionId: string; promptId: string; ticket: string };
export type SendUploadResult = { ticket: string; attachments: ComposerAttachment[] } | { error: string };
type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

const uploadUtf8 = utf8Encoder;

/// Uploads `chips` to the chat's machine under the Send's ticket (`prompt.ticket`, bound to
/// `prompt.sessionId`) and answers each as the link to its copy, in its place (its id kept), with
/// the ticket the prompt goes under; or the upload's error.
export async function uploadForSend(
  chips: ComposerAttachment[],
  prompt: SendPrompt,
  call: Call,
): Promise<SendUploadResult> {
  const { ticket } = prompt;
  // A text file or a large paste carries its contents as text, not base64: upload them as UTF-8.
  const files = chips.map(
    (chip) =>
      new File([chip.data ? bytesOf(chip.data) : uploadUtf8.encode(chip.text ?? "")], chip.name, {
        type: chip.mimeType || "text/plain",
      }),
  );
  const sent = await uploadToMachine(files, call, undefined, undefined, {
    sessionId: prompt.sessionId,
    promptId: prompt.promptId,
    ticket,
  }).catch((failure: unknown) => ({ error: failure instanceof Error ? failure.message : String(failure) }));
  if (sent && "error" in sent) return { error: sent.error };
  const paths = sent?.paths ?? [];
  if (paths.length !== chips.length || paths.some((path) => !path)) return { error: translate("upload.notCompleted") };
  return {
    ticket,
    attachments: chips.map((chip, index) => {
      const saved = savedAttachment(paths[index]!, chip.name);
      saved.id = chip.id;
      saved.mimeType = chip.mimeType;
      saved.size = chip.size;
      if (chip.inline) saved.inline = true;
      return saved;
    }),
  };
}

function bytesOf(data: string): Uint8Array<ArrayBuffer> {
  const binary = atob(data);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
  return bytes;
}
