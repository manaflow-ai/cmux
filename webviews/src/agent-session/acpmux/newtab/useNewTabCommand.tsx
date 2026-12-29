import React, { useInsertionEffect, useRef, useState, type Dispatch, type SetStateAction } from "react";
import {
  CMUX_PASS_THROUGH,
  CmuxCommandRefused,
  composerCommand,
  harnessTakesToo,
  type CmuxCommand,
  type CmuxCommandResult,
} from "../cmuxCommands";
import { useT } from "../i18n";
import { withoutInlineTokens, type ComposerAttachment } from "../attachments";

export type NewTabCommandActions = {
  importError?: string | undefined;
  importSandboxed?: boolean;
  /// The chat this page starts runs somewhere other than this machine (customizeCommand.ts
  /// `startsElsewhere`): read when a command is typed, since the picks change under the page.
  startsElsewhere?(): boolean;
  onCmuxCommand?(command: CmuxCommand, args?: string): CmuxCommandResult;
  onImportFile?(file: File): void | Promise<void>;
  /** `/help`: open the sheet of commands, skills and keys (HelpSheet.tsx). */
  onHelp?(): void;
};

/** Both New Tab templates consume owned commands before omnibar or chat dispatch. */
export function useNewTabCommand(
  text: string,
  setText: Dispatch<SetStateAction<string>>,
  actions: NewTabCommandActions,
  intake: {
    attachments: readonly ComposerAttachment[];
    setAttachments: Dispatch<SetStateAction<ComposerAttachment[]>>;
    pending: readonly { id: string }[];
    cancel(id: string): void;
    cancelHeldSend(): void;
  },
) {
  const t = useT();
  const [refusal, setRefusal] = useState<{ text: string; message: string }>();
  const [fileError, setFileError] = useState<string>();
  const importInput = useRef<HTMLInputElement>(null);
  const pending = useRef(false);
  const currentText = useRef(text);
  useInsertionEffect(() => {
    currentText.current = text;
  });
  const intercept = (prompt: string, harness?: string, attachmentCount = 0, ownedOnly = false): boolean => {
    // Inline chips mark positions, not command words; pending chips count too.
    const hasChipId = (id: string) => {
      for (let i = 0; i < intake.attachments.length; i += 1) {
        if (intake.attachments[i]!.id === id) return true;
      }
      for (let i = 0; i < intake.pending.length; i += 1) {
        if (intake.pending[i]!.id === id) return true;
      }
      return false;
    };
    const words = withoutInlineTokens(prompt, hasChipId);
    const command = composerCommand(words, harness, attachmentCount);
    if (!command) return false;
    const refuse = (message: string) => setRefusal({ text, message });
    if (command.kind === "cliOnly") {
      if (ownedOnly) return false;
      refuse(t(command.key, { command: command.name }));
      return true;
    }
    if (pending.current) return true;
    const consumeAttachments = () => {
      // This command supersedes any earlier Return still waiting for those files.
      intake.cancelHeldSend();
      // Consume only this dispatch's chips. A later paste survives an asynchronous command.
      if (intake.attachments.length > 0) {
        const went = new Set<string>();
        for (let i = 0; i < intake.attachments.length; i += 1) went.add(intake.attachments[i]!.id);
        intake.setAttachments((current) => {
          const kept: ComposerAttachment[] = [];
          for (let i = 0; i < current.length; i += 1) {
            const attachment = current[i]!;
            if (!went.has(attachment.id)) kept.push(attachment);
          }
          return kept.length === current.length ? current : kept;
        });
      }
      for (const attachment of intake.pending) intake.cancel(attachment.id);
    };
    const clear = () => {
      consumeAttachments();
      setText((current) => (current === text ? "" : current));
      setRefusal(undefined);
    };
    if (command.command.action === "help") {
      if (!actions.onHelp) refuse(t("composer.cmuxUnavailable"));
      else {
        actions.onHelp();
        clear();
      }
      return true;
    }
    if (command.command.action === "import") {
      if (actions.importSandboxed) refuse(t("composer.cmuxImportSandbox"));
      else if (!actions.onImportFile) refuse(t("composer.cmuxUnavailable"));
      else {
        setFileError(undefined);
        importInput.current?.click();
        clear();
      }
      return true;
    }
    if (command.command.action === "customize" && actions.startsElsewhere?.()) {
      refuse(t("composer.cmuxCustomizeHere"));
      return true;
    }
    if (command.command.action === "appTry" && actions.startsElsewhere?.()) {
      refuse(t("composer.cmuxTryHere"));
      return true;
    }
    if (!actions.onCmuxCommand && harnessTakesToo(command.command)) return false;
    if (!actions.onCmuxCommand) {
      refuse(t("composer.cmuxUnavailable"));
      return true;
    }
    const accepted = actions.onCmuxCommand(command.command, command.args);
    // A passthrough command is not intercepted: it goes on as a normal prompt.
    if (accepted === CMUX_PASS_THROUGH) return false;
    if (typeof accepted === "string") refuse(accepted);
    else if (accepted instanceof Promise) {
      // Consume files immediately, but retain the question until the host accepts it.
      consumeAttachments();
      setRefusal(undefined);
      pending.current = true;
      void accepted.then(
        () => {
          pending.current = false;
          setText((current) => (current === text ? "" : current));
        },
        (reason: unknown) => {
          pending.current = false;
          // The command's own refusal (`/resume`: no chat has that id), as the chat composer says it.
          const message = reason instanceof CmuxCommandRefused ? reason.message : t("composer.cmuxUnavailable");
          setRefusal({ text: currentText.current, message });
        },
      );
    } else if (accepted === false) refuse(t("composer.cmuxUnavailable"));
    else clear();
    return true;
  };
  const input = (
    <input
      ref={importInput}
      className="acpmux-import-input"
      type="file"
      accept=".json,.jsonl,.txt,application/json,text/plain"
      tabIndex={-1}
      aria-label="/import"
      hidden
      onChange={async (event) => {
        const file = event.currentTarget.files?.[0];
        event.currentTarget.value = "";
        if (!file) return;
        // The selected mode can change while the native picker is open.
        if (actions.importSandboxed) {
          setFileError(t("composer.cmuxImportSandbox"));
          return;
        }
        setFileError(undefined);
        const onImport = actions.onImportFile;
        if (!onImport) return;
        const failed = await runImportFile(onImport, file);
        if (failed !== undefined) setFileError(failed);
      }}
    />
  );
  return {
    intercept,
    input,
    error: (refusal?.text === text ? refusal.message : undefined) ?? fileError ?? actions.importError,
  };
}

async function runImportFile(onImport: (file: File) => void | Promise<void>, file: File): Promise<string | undefined> {
  try {
    await onImport(file);
    return undefined;
  } catch (error) {
    return error instanceof Error ? error.message : String(error);
  }
}
