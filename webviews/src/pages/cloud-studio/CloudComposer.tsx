// The Cloud chat's composer after its first message: the one composer box every chat draws
// (acpmux/ComposerBox.tsx), over the Cloud helper's choices.
import { type FormEvent, useRef } from "react";
import { ComposerBox } from "../../agent-session/acpmux/ComposerBox";
import { lookRowInBox } from "../../agent-session/acpmux/composerLook";
import { COMPOSER_LABELS } from "../../agent-session/acpmux/composerModel";
import { useComposerLookWithV2 } from "../../agent-session/acpmux/composerV2";
import { useT } from "../../agent-session/acpmux/i18n";
import type { MarkdownFieldHandle } from "../../agent-session/acpmux/MarkdownField";
import { focusRoute } from "../../ui/focusRoute";
import type { ComposerEditCommand } from "../home-channels/composerEdit";
import { type CloudCall, CloudChips, CloudPlus, CloudSend, sendState, useAgentName } from "./CloudControls";
import type { StudioState } from "./state";

export type CloudComposerProps = {
  state: StudioState;
  draft: string;
  onDraft(text: string): void;
  /** Sends the text if Cloud can take it now; else the text stays. */
  onSend(text: string): void;
  onCall: CloudCall;
  /** The host's edits for the field's menu; none outside the app. */
  onEdit?: ((command: ComposerEditCommand) => void) | undefined;
};

export function CloudComposer({ state, draft, onDraft, onSend, onCall, onEdit }: CloudComposerProps) {
  const t = useT();
  const look = useComposerLookWithV2();
  const field = useRef<MarkdownFieldHandle | null>(null);
  const agent = useAgentName(state);
  const { answering } = sendState(state, draft);
  const empty = !draft.trim();
  const send = () => onSend(field.current?.value() ?? draft);
  const edit = (command: ComposerEditCommand) => () => onEdit?.(command);
  const submit = (event: FormEvent) => {
    event.preventDefault();
    send();
  };
  return (
    <form
      className="acpmux-composer"
      data-cmux-component="CloudComposer"
      data-foot=""
      data-composer-grid=""
      data-composer-look={lookRowInBox(look) ? "codex" : undefined}
      onSubmit={submit}
    >
      <ComposerBox
        fieldRef={(handle) => {
          field.current = handle;
        }}
        field={{
          className: "acpmux-composer-prompt",
          value: draft,
          selectionKey: state.session,
          placeholder: answering ? t("message.reply") : t("newTabPage.placeholder.agent", { agent }),
          attributes: { "aria-label": t(COMPOSER_LABELS.prompt), "aria-multiline": "true" },
          onChange: (markdown) => onDraft(markdown),
          onSubmit: send,
          onReturnInput: send,
          onReady: () => focusRoute(field.current, "system", "a Cloud chat opened: its composer"),
        }}
        attachments={[]}
        setAttachments={() => {}}
        onRemoveAttachment={() => {}}
        pasteKeepsText
        fieldMenu={[
          { id: "cut", label: t(COMPOSER_LABELS.cut), disabled: !onEdit || empty, onSelect: edit("cut") },
          { id: "copy", label: t(COMPOSER_LABELS.copy), disabled: !onEdit || empty, onSelect: edit("copy") },
          { id: "paste", label: t(COMPOSER_LABELS.paste), disabled: !onEdit, onSelect: edit("paste") },
        ]}
        leading={<CloudPlus onCall={onCall} />}
        chips={<CloudChips state={state} onCall={onCall} />}
        actionsLead={
          <span className="acpmux-send-slot" data-send-slot="filled">
            <CloudSend state={state} draft={draft} onSend={send} onCall={onCall} />
          </span>
        }
        chromeItems={[]}
      />
    </form>
  );
}
