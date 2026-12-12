// What the composer's mic dictates with (`agentPane.dictationSource`, composerSettings.ts): cmux's
// own dictation (the default) or macOS Dictation (`dictation.handoff`; Swift
// AgentPaneDictationHandoff).
import type { DictationSource } from "./composerSettings";
import type { Translate } from "./i18n";

/// The source's name for menus and labels.
export function dictationSourceName(source: DictationSource, t: Translate): string {
  return source === "macos" ? t("dictation.source.macos") : "cmux";
}

/// The notice for a hand-off the host refused.
export function handoffFailure(_code: string | undefined, _source: DictationSource, t: Translate): string {
  return t("dictation.unavailable");
}
