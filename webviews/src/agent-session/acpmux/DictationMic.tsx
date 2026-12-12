// The dictation mic as every composer draws it (the chat's and the New Tab page's): beside Send,
// unless `agentPane.showDictation` hides it. Its right-click picks what it dictates with (cmux's
// own or macOS Dictation; dictationSources.ts), starts dictation with that source, and offers Hide
// Dictation Button; a right-click on the composer's button row offers Show (composerChrome.tsx),
// in every composer.
// While a session runs, its strip (DictationListening: the waveform, and Codex's ✕) comes in before
// it, in the same slot, so the row's fit (composerRowFit.ts) keeps them with the listening mic. The
// chat's composer draws the strip itself, before its Send (`strip={false}`), so Claude's look reads
// waveform, ↵, mic, as Claude's composer does.
import React, { useMemo } from "react";
import type { ContextMenuItem } from "../../ui/ContextMenu";
import { HideableChrome } from "../../ui/HideableChrome";
import { useComposerChrome } from "./composerChromeModel";
import { DICTATION_SOURCES, setDictationSource, useComposerSettings } from "./composerSettings";
import { isActive, type Dictation } from "./dictation";
import { DictationButton } from "./DictationButton";
import { DictationStrip } from "./DictationListening";
import { dictationSourceName } from "./dictationSources";
import { useT } from "./i18n";

export function DictationMic({ dictation, strip = true }: { dictation: Dictation; strip?: boolean }) {
  const { dictation: item } = useComposerChrome();
  const running = isActive(dictation.state);
  const sources = useDictationSourceItems(dictation);
  return (
    // A session still running ends with its button.
    <HideableChrome className="acpmux-mic-menu" item={item} menuItems={sources} onHide={() => dictation.cancel()}>
      {strip && <DictationStrip dictation={dictation} shown={running} />}
      <DictationButton dictation={dictation} />
    </HideableChrome>
  );
}

/// The mic menu's sources, the picked one checked: cmux and macOS Dictation. Clicking an item
/// switches the source and immediately starts dictating with it.
function useDictationSourceItems(dictation: Dictation): ContextMenuItem[] {
  const t = useT();
  const { dictationSource } = useComposerSettings();
  return useMemo(
    () =>
      DICTATION_SOURCES.map((id) => ({
        id: `dictation-source-${id}`,
        label: t("dictation.dictateWith", { name: dictationSourceName(id, t) }),
        checked: dictationSource === id,
        onSelect: () => {
          setDictationSource(id);
          dictation.start(id);
        },
      })),
    [t, dictationSource, dictation],
  );
}
