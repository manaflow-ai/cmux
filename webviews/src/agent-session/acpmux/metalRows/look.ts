// What the person's chat display asks of the app's Metal transcript (schema.ts `MetalLook`): whether the chat is drawn
// as the app draws its own rows (`plain`), where its column stops and its code face. The app's rows know the default
// look and only these two of its settings; any other (a font, a size, a look, high contrast) is the page's to draw.
// Told with a list's first batch and again once it changed (told.ts): a `display` event, the density's text size, or
// the host's theme with its terminal font (`--cmux-diff-code-font-family`).
import { experimentArm } from "../../../experiments/experiment";
import {
  chatDisplay,
  chatDisplayKnown,
  chatDisplayVariables,
  chatPartAttributes,
  DEFAULT_CHAT_DISPLAY,
  drawnFontSize,
  subscribeChatDisplay,
  type ChatDisplay,
} from "../chatDisplay";
import { transcriptLookAttributes } from "../conversation/transcriptLook";
import { HIGH_CONTRAST_CHAT_VARIABLES, highContrastLook } from "../highContrastLook.experiment";
import type { MetalLook } from "./schema";

/**
 * The chat display's variables (chatDisplay.ts `chatDisplayVariables`) the app draws itself: `column` and `mono`. Any
 * other one set is a look the app's rows lack, so one added there later makes a chat not plain until it is added here.
 */
export const DRAWN_VARIABLES: ReadonlySet<string> = new Set(["--cv-column", "--cv-mono"]);

/** The root attribute the transcript's colour arm sets (transcriptColor.experiment.ts), besides the look's own. */
const COLOR_ATTRIBUTE = "data-transcript-color";

/** Whether `variables` set none but the ones the app draws itself. */
export const plainVariables = (variables: Readonly<Record<string, string | null>>): boolean =>
  Object.entries(variables).every(([name, value]) => value === null || DRAWN_VARIABLES.has(name));

/** Whether `display`, on the page whose root is `root`, is drawn as the app draws its own rows. */
export function plainDisplay(display: ChatDisplay, root: HTMLElement): boolean {
  if (!plainVariables(chatDisplayVariables(display))) return false;
  // At the density's text scale (`--cmux-chat-text-scale`) the person's size draws at another.
  if (drawnFontSize(display) !== DEFAULT_CHAT_DISPLAY.fontSize) return false;
  if (experimentArm(highContrastLook) === "high") return false;
  if (Object.keys(HIGH_CONTRAST_CHAT_VARIABLES).some((name) => root.style.getPropertyValue(name) !== "")) return false;
  // The stylesheet's rules by attribute (chatDisplay.ts applyChatDisplay): as the look has them and as the root does.
  const attributes = { ...transcriptLookAttributes(display.transcriptLook), ...chatPartAttributes(display) };
  if (Object.values(attributes).some((value) => value !== null)) return false;
  return ![...Object.keys(attributes), COLOR_ATTRIBUTE].some((name) => root.hasAttribute(name));
}

/** The families of a computed `font-family`, in order and unquoted; generics as they are. */
export function fontFamilies(computed: string): string[] {
  const families: string[] = [];
  let name = "";
  let quote = "";
  const end = () => {
    const family = name.trim();
    if (family) families.push(family);
    name = "";
  };
  for (let at = 0; at < computed.length; at += 1) {
    const char = computed[at]!;
    if (quote) {
      if (char === "\\" && at + 1 < computed.length) {
        at += 1;
        name += computed[at];
      } else if (char === quote) quote = "";
      else name += char;
    } else if (char === '"' || char === "'") quote = char;
    else if (char === ",") end();
    else name += char;
  }
  end();
  return families;
}

/** The code face's families at `probe` (`font-family: var(--cv-mono)`), or none where the page cannot compute it. */
function monoAt(probe: HTMLElement): string[] {
  const view = probe.ownerDocument.defaultView;
  if (!view || !probe.isConnected) return [];
  probe.style.fontFamily = "var(--cv-mono)";
  const computed = view.getComputedStyle(probe).fontFamily;
  probe.style.fontFamily = "";
  // A document without the stylesheets' engine (jsdom) gives the declaration back.
  return computed.includes("var(") ? [] : fontFamilies(computed);
}

/**
 * The chat's look through `probe`, an element in the transcript's tree; undefined before the host's first `display` (the
 * page draws the defaults until then, and does not guess) and where the page cannot compute it.
 */
export function readLook(probe: HTMLElement): MetalLook | undefined {
  if (!chatDisplayKnown()) return undefined;
  const mono = monoAt(probe);
  if (!mono.length) return undefined;
  const display = chatDisplay();
  // In px at a ui scale of 1, as the person set it; 0 fills the pane; the default column is the app's own.
  const column = display.fullWidth ? 0 : display.width === DEFAULT_CHAT_DISPLAY.width ? undefined : display.width;
  return {
    plain: plainDisplay(display, probe.ownerDocument.documentElement),
    ...(column !== undefined && { column }),
    mono,
  };
}

/** Calls `changed` whenever the look may have changed: the chat's display (its `display` event, the density's text
 * size) or the host's theme, which carries the terminal font. Returns the cleanup. */
export function watchLook(view: Window, changed: () => void): () => void {
  const off = subscribeChatDisplay(changed);
  view.addEventListener("cmux-theme", changed);
  return () => {
    off();
    view.removeEventListener("cmux-theme", changed);
  };
}
