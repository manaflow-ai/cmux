import { QUICK_MESSAGES } from "../paneSurface";
import { callNative } from "../callNative";

const SWALLOW = () => undefined;

/// Asks the host to show the Quick Composer's chat in a window.
export const postOpenInWindow = (sessionId: string) =>
  void callNative(QUICK_MESSAGES.openInWindow, { sessionId }).catch(SWALLOW);

/// The longest workspace name a background start asks for (AgentPaneQuickStart.maximumName).
const QUICK_NAME_LIMIT = 80;

/// A started chat's workspace name: the prompt's first non-empty line, or none.
export function quickChatName(text: string): string | undefined {
  let start = 0;
  let line = "";
  const len = text.length;
  while (start <= len) {
    const nl = text.indexOf("\n", start);
    const end = nl === -1 ? len : nl;
    const part = text.slice(start, end).trim();
    if (part !== "") {
      line = part;
      break;
    }
    if (nl === -1) break;
    start = nl + 1;
  }
  if (!line) return undefined;
  if (line.length <= QUICK_NAME_LIMIT) return line;
  // By code point, so the cut never splits a surrogate pair.
  let points = 0;
  let cut = 0;
  while (cut < line.length && points < QUICK_NAME_LIMIT) {
    const code = line.charCodeAt(cut);
    cut +=
      code >= 0xd800 && code <= 0xdbff && cut + 1 < line.length && (line.charCodeAt(cut + 1) & 0xfc00) === 0xdc00
        ? 2
        : 1;
    points += 1;
  }
  return cut === line.length ? line : line.slice(0, cut);
}

/// Asks the host to put the Quick Composer's started chat in the sidebar, in the background.
export const postStartInBackground = (sessionId: string, cwd: string | undefined, name: string | undefined) => {
  const payload: { sessionId: string; cwd?: string; name?: string } = { sessionId };
  if (cwd) payload.cwd = cwd;
  if (name) payload.name = name;
  void callNative(QUICK_MESSAGES.startInBackground, payload).catch(SWALLOW);
};
