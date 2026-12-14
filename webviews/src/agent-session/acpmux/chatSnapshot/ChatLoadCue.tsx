import { createPortal } from "react-dom";
import { useEffect, useState } from "react";
import { useT } from "../i18n";
import { CHAT_LOAD_ATTRIBUTE, chatLoadCueHold, type ChatLoadPhase } from "./shared";

const LOADED_CUE_MS = 900;

function phaseOf(doc: Document): ChatLoadPhase | undefined {
  const phase = doc.documentElement.getAttribute(CHAT_LOAD_ATTRIBUTE);
  return phase === "loading" || phase === "loaded" ? phase : undefined;
}

/// A small status pill over the saved history. It lives outside #root because the snapshot
/// intentionally covers that tree until the live transcript is ready.
export function ChatLoadCue() {
  const t = useT();
  const [phase, setPhase] = useState<ChatLoadPhase | undefined>(() =>
    typeof document === "undefined" ? undefined : phaseOf(document),
  );

  useEffect(() => {
    const doc = document;
    const root = doc.documentElement;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const update = () => {
      if (timer !== undefined) clearTimeout(timer);
      const next = phaseOf(doc);
      setPhase(next);
      if (next === "loaded" && chatLoadCueHold(doc) !== "loaded") {
        timer = setTimeout(() => setPhase(undefined), LOADED_CUE_MS);
      }
    };
    update();
    const observer = new MutationObserver((records) => {
      if (records.some((record) => record.attributeName === CHAT_LOAD_ATTRIBUTE)) update();
    });
    observer.observe(root, { attributes: true, attributeFilter: [CHAT_LOAD_ATTRIBUTE] });
    return () => {
      observer.disconnect();
      if (timer !== undefined) clearTimeout(timer);
    };
  }, []);

  if (!phase || typeof document === "undefined") return null;
  return createPortal(
    <output
      className="acpmux-chat-load-cue"
      data-chat-load-cue={phase}
      aria-live={phase === "loaded" ? "polite" : "off"}
    >
      {t(phase === "loading" ? "chatLoad.loading" : "chatLoad.loaded")}
    </output>,
    document.body,
  );
}
