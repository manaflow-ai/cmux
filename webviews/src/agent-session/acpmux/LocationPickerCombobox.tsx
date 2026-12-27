// Lazy Combobox body for ComposerContext LocationPicker popups. Keeps ui/Combobox and
// @base-ui/react's combobox + autocomplete modules (~53 KiB / 59 modules) out of pane.js's cold
// startup graph while preloading on pointer-enter/focus of the chip trigger.
import type { RefObject } from "react";
import { Combobox } from "../../ui/Combobox";
import { focusAfterEscape } from "../../ui/escapeFocus";
import { useT } from "./i18n";

export type LocationComboboxOption = {
  id: string;
  label: string;
  detail?: string;
  section?: string;
  disabled?: boolean;
  warning?: boolean;
};

export type LocationPickerComboboxProps = {
  addingExtra: boolean;
  allowPath: boolean;
  kind?: "computer" | "folder";
  label: string;
  selected?: string;
  suggestions: string[];
  options: readonly LocationComboboxOption[];
  shown: readonly LocationComboboxOption[];
  suffixes?: ReadonlyMap<string, string>;
  folderSearchPlaceholder: string;
  trigger: RefObject<HTMLButtonElement | null>;
  onQuery: (query: string) => void;
  onPick: (id: string) => void;
  onClose: () => void;
};

export function LocationPickerCombobox({
  addingExtra,
  allowPath,
  kind,
  label,
  selected,
  suggestions,
  options,
  shown,
  suffixes,
  folderSearchPlaceholder,
  trigger,
  onQuery,
  onPick,
  onClose,
}: LocationPickerComboboxProps) {
  const t = useT();
  return (
    <Combobox
      key={addingExtra ? "extra" : "pick"}
      suggestions={suggestions}
      onQuery={onQuery}
      onSubmit={(id) => {
        const option = options.find((candidate) => candidate.id === id);
        if (option?.disabled) return;
        if (option || (allowPath && /^(?:\/|~\/)/.test(id))) onPick(id);
      }}
      onCancel={onClose}
      cancelOnBlur={false}
      autoHighlight={kind === "computer" ? "always" : false}
      // Escape closes back onto the folder chip (escapeFocus.ts).
      onCommand={(event) => {
        if (event.key === "Escape") focusAfterEscape(trigger.current);
      }}
      label={addingExtra ? t("composer.addFolderSearch") : label}
      placeholder={
        addingExtra
          ? t("composer.addFolderSearch")
          : allowPath
            ? folderSearchPlaceholder
            : t("composer.environmentSearch")
      }
      inputClassName="acpmux-location-search block h-8 w-full min-w-60 appearance-none border-0 bg-transparent px-2 font-[inherit] text-fg outline-none placeholder:text-muted"
      listClassName="acpmux-location-folders m-0 list-none border-t-[0.5px] border-edge p-0 pt-1 [&:not([hidden])]:mt-1"
      itemClassName="acpmux-menu-item rounded-lg data-[highlighted]:bg-hover"
      itemLabel={(id) => {
        const option = options.find((candidate) => candidate.id === id);
        return allowPath ? [option?.label, id].filter(Boolean).join(" ") : (option?.label ?? id);
      }}
      completionText={(id) => (allowPath ? id : (options.find((option) => option.id === id)?.label ?? id))}
      isItemCurrent={(id) => !addingExtra && id === selected}
      renderItem={(path) => {
        const folder = options.find((option) => option.id === path);
        const suffix = suffixes?.get(path);
        const index = shown.indexOf(folder!);
        const section =
          folder?.section && (index <= 0 || shown[index - 1]!.section !== folder.section) ? folder.section : undefined;
        return (
          // tooltip-allow: the row shows the folder name; the tooltip is its full path
          <span
            className="acpmux-menu-text acpmux-location-name"
            data-section={section}
            data-first-section={section && index === 0 ? "" : undefined}
            data-ready={folder?.disabled ? "false" : undefined}
            data-warning={folder?.warning ? "true" : undefined}
            aria-disabled={folder?.disabled ? true : undefined}
          >
            <span className="acpmux-menu-label">{folder?.label ?? path}</span>
            {!allowPath && folder?.detail && <span className="acpmux-menu-description">{folder.detail}</span>}
            {suffix && (
              <>
                {" "}
                <span className="acpmux-location-suffix-dot" aria-hidden="true">
                  ·
                </span>{" "}
                <span className="acpmux-location-suffix">{suffix}</span>
              </>
            )}
          </span>
        );
      }}
      inline
      keepHeight
    />
  );
}
