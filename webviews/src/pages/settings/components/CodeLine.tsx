// A line to copy (a command, a token, a shell export) in a code box with its Copy button beside it:
// Settings > Developer's token lines and Cloud > Models' `claude setup-token` step.
import { useEffect, useState } from "react";
import { Button } from "../../../ui/Button";
import { useStore } from "../context";
import { t } from "../strings";

/** Copy with a moment of "Copied" on the button. */
export function CopyButton({ text, what, solid = false }: { text: string; what: string; solid?: boolean }) {
  const store = useStore();
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const timer = setTimeout(() => setCopied(false), 1500);
    return () => clearTimeout(timer);
  }, [copied]);
  return (
    <Button
      type="button"
      variant={solid ? "solid" : "subtle"}
      className="button"
      data-tokens-copy={what}
      onClick={() => {
        void store.copy(text).then(() => setCopied(true));
      }}
    >
      {copied ? t("settingsWindow.tokens.copied") : t("settingsWindow.tokens.copy")}
    </Button>
  );
}

export function CodeLine({ text, what }: { text: string; what: string }) {
  return (
    <div className="tokens-code-row">
      <pre className="tokens-code selectable" data-tokens-code={what}>
        {text}
      </pre>
      <CopyButton text={text} what={what} />
    </div>
  );
}
