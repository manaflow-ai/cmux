// Boots the icon picker page: one page per app, loaded once and kept warm, shown in a native
// popover for each pick (IconPickerPopover.swift). Each open arrives as a `cmux.iconPicker.session`
// event; the page resets its store and focuses the search field. `?mock` runs it in a browser with
// in-memory stand-ins (dev loop and the bench). main.tsx boots it; tests mount it directly.
import { createRoot } from "react-dom/client";
import { flushSync } from "react-dom";
import { createStrings, type Strings } from "../shared/i18n";
import type { PageClient } from "../shared/pageClient";
import { decodeEmojiTable, warmSearch, type RawEmojiTable } from "../../icon-picker/emojiData";
import rawEmoji from "../../icon-picker/generated/emoji-data.json";
import { encodeIcon, type IconValue } from "../../icon-picker/iconValue";
import { IconPicker } from "../../icon-picker/IconPicker";
import { PickerStore } from "../../icon-picker/store";
import { languageDirection, UiProvider } from "../../ui/UiProvider";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { SymbolMode } from "../../icon-picker/symbols";
import table from "./generated/strings.json";
import { CLIPBOARD_WRITE, hostAssets, hostPrefs, IconPickerOps, sessionCatalog, type PickerSession } from "./host";
import { appPopupHost } from "../shared/pagePopupHost";

const swallow = () => undefined;
const cancelPayload = { cancel: true } as const;
const clearPayload = { clear: true } as const;

export interface MountedPicker {
  readonly store: PickerStore;
  /** Starts a session (the host's stream calls this; the bench calls it directly). */
  open(session: PickerSession): void;
}

/**
 * A section title: emoji groups and fixed sections (`iconPicker.section.<id>`), system symbol
 * categories (`iconPicker.symbolCategory.<key>`). A category a newer system adds and this page
 * has no string for shows its key, capitalized.
 */
export function sectionTitle(strings: Strings, id: string): string {
  const category = id.startsWith("symbolCategory.") ? id.slice("symbolCategory.".length) : null;
  const key = category === null ? `iconPicker.section.${id}` : `iconPicker.symbolCategory.${category}`;
  const title = strings.t(key);
  if (title !== key || category === null) return title;
  return category.charAt(0).toUpperCase() + category.slice(1);
}

/**
 * The host's image of a symbol: `__symbol/<name>.png` is the template (monochrome);
 * `__symbol/<mode>/<name>.png` is drawn in that mode. `style` (light or dark) is in the query so a
 * changed appearance never reuses a cached image.
 */
export function symbolImageURL(name: string, mode: SymbolMode, style = ""): string {
  const file = `${encodeURIComponent(name)}.png`;
  if (mode === "monochrome") return `./__symbol/${file}`;
  return `./__symbol/${mode}/${file}?style=${encodeURIComponent(style)}`;
}

export function mountIconPicker(
  root: HTMLElement,
  client: PageClient | null,
  initialStrings?: Strings,
  makeRoot: typeof createRoot = createRoot,
): MountedPicker {
  let strings = initialStrings ?? createStrings(table);
  const emoji = decodeEmojiTable(rawEmoji as RawEmojiTable);
  const store = new PickerStore({
    emoji,
    prefs: client ? hostPrefs(client) : undefined,
    language: strings.language,
    titles: (id) => sectionTitle(strings, id),
  });
  let session: PickerSession = { id: "" };
  // A refused finish (an unknown session, an icon the host rejects) is shown and logged, never
  // dropped: the picker stays open so the person sees that the icon did not change.
  let failure: string | undefined;
  // The refused line is about one try. It goes at the start of the next one (a pick, or a file or
  // URL that the Image or SVG sheet takes or refuses): the line is a band over the picker's lower
  // edge, and one that stayed lay over the sheet's own error line.
  const newTry = () => {
    if (failure === undefined) return;
    failure = undefined;
    render();
  };
  // A pick belongs to the session it was made in. An image or URL pick can resolve seconds later,
  // after the popover was closed and opened again for another target; its icon is then dropped, never
  // sent with the newer session's id (which the host would apply to that other target).
  const finish = (id: string, result: { value?: string; clear?: true; cancel?: true }) => {
    if (id !== session.id) return;
    newTry();
    void client?.call(IconPickerOps.finish, { session: id, ...result }).catch((error: unknown) => {
      console.error("icon picker: the host refused the pick", error);
      if (result.cancel || id !== session.id) return;
      // retry-prompt-ok: "Try again" re-applies the person's pick to the icon, a write they choose.
      failure = strings.t("iconPicker.finishFailed");
      flushSync(render);
    });
  };
  const reactRoot = makeRoot(root);
  const popupHost = appPopupHost(client);
  const assetSink = client ? hostAssets(client) : undefined;
  const copyText = client ? (text: string) => void client.call(CLIPBOARD_WRITE, { text }).catch(swallow) : undefined;
  const render = () => {
    const id = session.id;
    reactRoot.render(
      <UiProvider container={root} popupHost={popupHost} dir={languageDirection(strings.language)}>
        <IconPicker
          key={session.id}
          store={store}
          strings={strings}
          onPick={(value: IconValue) => finish(id, { value: encodeIcon(value) })}
          onCancel={() => finish(id, cancelPayload)}
          onClear={session.canClear ? () => finish(id, clearPayload) : undefined}
          onCopyText={copyText}
          assets={session.assets ? assetSink : undefined}
          symbolImageURL={(name, mode) => symbolImageURL(name, mode, session.symbolStyle)}
          error={failure}
          onTry={newTry}
        />
      </UiProvider>,
    );
  };
  const open = (next: PickerSession) => {
    const catalog = sessionCatalog(next);
    if (catalog) store.configure(catalog, next.maxEmojiVersion);
    session = next;
    failure = undefined;
    store.reset(next.tab ?? "emoji");
    // Synchronous so the host can show the popover right after this event without a stale frame.
    flushSync(render);
    root.querySelector<HTMLInputElement>(".icon-picker-search")?.focus();
  };
  document.title = strings.t("iconPicker.title");
  flushSync(render);
  if (!initialStrings) {
    root.ownerDocument?.defaultView?.addEventListener("languagechange", () => {
      const next = createStrings(table);
      if (next.language === strings.language) return;
      strings = next;
      store.setLanguage(strings.language);
      document.title = strings.t("iconPicker.title");
      flushSync(render);
    });
  }
  // The search text is built after the first frame, so it is ready before the first keystroke
  // without slowing the page's first paint. Defer while parked so hidden pages hold no stalled rAF.
  if (typeof requestAnimationFrame === "function") {
    const doc = root.ownerDocument;
    let warmed = false;
    let warmFrame = 0;
    let stopWarmVisibility: (() => void) | undefined;
    const scheduleWarm = () => {
      if (warmed || warmFrame || isPageHidden(doc)) return;
      warmFrame = requestAnimationFrame(() => {
        warmFrame = 0;
        if (warmed) return;
        warmed = true;
        stopWarmVisibility?.();
        stopWarmVisibility = undefined;
        setTimeout(() => warmSearch(emoji), 0);
      });
    };
    scheduleWarm();
    if (!warmed && doc && typeof doc.addEventListener === "function") {
      stopWarmVisibility = onPageVisibilityChange((hidden) => {
        if (warmed) return;
        if (hidden) {
          if (warmFrame && typeof cancelAnimationFrame === "function") {
            cancelAnimationFrame(warmFrame);
            warmFrame = 0;
          }
        } else {
          scheduleWarm();
        }
      }, doc);
    }
  }
  if (client) void client.subscribe<PickerSession>(IconPickerOps.session, open).catch(swallow);
  return { store, open };
}
