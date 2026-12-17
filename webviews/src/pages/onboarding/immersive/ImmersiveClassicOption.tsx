import { useEffect } from "react";
import type { Strings } from "../../shared/i18n";
import type { ImmersiveSendFn } from "./ImmersiveStageChrome";
import { tr } from "./immStrings";

/**
 * The Import step's cmux Classic row: checked unless the person unchecks it. Classic's workspaces come over once
 * onboarding closes, with no dialog then, so the person already knows what will open. Drawn only when Classic left
 * something to bring over (`classicImport.phase === "available"`); reports its answer once drawn and on each toggle.
 */
export function ImmersiveClassicOption({
  wanted,
  send,
  strings,
}: {
  wanted: boolean;
  send: ImmersiveSendFn;
  strings: Strings;
}) {
  useEffect(() => {
    send("classicImportWanted", { on: wanted });
    // Once drawn: the shown default is the answer until the person toggles it.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  const title = tr(strings, "onboarding.imm.import.classicTitle", "Import my cmux Classic workspaces");
  return (
    <label className="bi-row imm-classic-option" data-testid="imm-import-classic-option">
      <span className="bi-row-copy">
        <span className="bi-row-title">{title}</span>
        <span className="bi-row-detail">
          {tr(
            strings,
            "onboarding.imm.import.classicDetail",
            "They open here when setup ends. cmux Classic stays as it is.",
          )}
        </span>
      </span>
      <span className="bi-check" data-checked={wanted}>
        <input
          type="checkbox"
          className="bi-check-input"
          aria-label={title}
          checked={wanted}
          onChange={(event) => send("classicImportWanted", { on: event.currentTarget.checked })}
        />
        <span className="bi-check-mark" aria-hidden="true">
          {wanted && (
            <svg
              width={12}
              height={12}
              viewBox="0 0 16 16"
              fill="none"
              stroke="currentColor"
              strokeWidth="2.4"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <path d="M3.5 8.4L6.6 11.5L12.6 4.8" />
            </svg>
          )}
        </span>
      </span>
    </label>
  );
}
