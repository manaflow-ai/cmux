// A dev build link (the cmux hq opener's `http://127.0.0.1:17320/<tag>`) and the state its card shows. The same
// link rules as Home's card (MessagesLabHome HomeActionCards.devBuildTag) and the app's click route
// (HomeDevBuildLink), so a link is a card here exactly when the app opens it as a build.

export const DEV_BUILD_OPENER_PORT = "17320";

/** A line that is one dev build link. */
export type DevBuildLink = { tag: string; url: string; label: string; pullRequest?: number };

/** What the app says about one build (CmuxNextAgentPane AgentPaneDevBuilds.Build): the words are the app's. */
export type DevBuildState = {
  /** The line under the title: "tag · Not downloaded", "Downloading 37% · 129 MB / 349 MB", or why it failed. */
  status: string;
  /** The button's word: Open, the percent, "…" or Show. */
  button: string;
  /** 0 to 1 while it downloads or prepares: the button's fill. */
  progress?: number;
  busy: boolean;
  dot?: "ready" | "failed";
};

const TAG = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const RESERVED = new Set(["healthz", "tags"]);

/** The build's tag when `raw` is a dev build link (`127.0.0.1` or `localhost`, port 17320, `/<tag>` or
 * `/open/<tag>`, no query or fragment), else undefined. */
export function devBuildTag(raw: string): string | undefined {
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return undefined;
  }
  if (url.protocol !== "http:" || url.port !== DEV_BUILD_OPENER_PORT) return undefined;
  if (url.hostname !== "127.0.0.1" && url.hostname !== "localhost") return undefined;
  if (url.search || url.hash || url.username || url.password) return undefined;
  const parts = url.pathname.split("/").filter(Boolean);
  const tag = parts.length === 1 ? parts[0] : parts.length === 2 && parts[0] === "open" ? parts[1] : undefined;
  return tag && TAG.test(tag) && !RESERVED.has(tag) ? tag : undefined;
}

/** `pr-74371-0ff6350e` -> 74371. */
function pullRequest(tag: string): number | undefined {
  const match = /^pr-(\d+)(?:-|$)/.exec(tag);
  const number = match ? Number(match[1]) : 0;
  return number > 0 ? number : undefined;
}

// The whole line is one Markdown link: `[label](url)`, a label with no brackets, a URL with no spaces.
const WHOLE_LINK = /^\[([^[\]]*)\]\(<?(\S+?)>?\)$/;

/** The card a heading or paragraph makes: only when its whole text is one dev build link; a link in a sentence
 * stays a link. A leading ▶ in the label is the card's own glyph, so it is dropped. */
export function devBuildLink(text: string): DevBuildLink | undefined {
  const match = WHOLE_LINK.exec(text.trim());
  if (!match) return undefined;
  const url = match[2]!;
  const tag = devBuildTag(url);
  if (!tag) return undefined;
  const label = match[1]!.replace(/^\s*[▶►]️?\s*/, "").trim();
  const number = pullRequest(tag);
  return number ? { tag, url, label, pullRequest: number } : { tag, url, label };
}

function state(value: unknown): DevBuildState | undefined {
  if (!value || typeof value !== "object") return undefined;
  const v = value as Record<string, unknown>;
  if (typeof v.status !== "string" || typeof v.button !== "string" || typeof v.busy !== "boolean") return undefined;
  const out: DevBuildState = { status: v.status, button: v.button, busy: v.busy };
  if (v.progress !== undefined) {
    if (typeof v.progress !== "number" || !(v.progress >= 0 && v.progress <= 1)) return undefined;
    out.progress = v.progress;
  }
  if (v.dot !== undefined) {
    if (v.dot !== "ready" && v.dot !== "failed") return undefined;
    out.dot = v.dot;
  }
  return out;
}

/** A push (`{tag: state | null}`) as states by tag; null clears a tag. A malformed entry is left out. */
export function parseDevBuilds(value: unknown): Map<string, DevBuildState | null> {
  const out = new Map<string, DevBuildState | null>();
  if (!value || typeof value !== "object" || Array.isArray(value)) return out;
  for (const [tag, entry] of Object.entries(value as Record<string, unknown>)) {
    if (entry === null) {
      out.set(tag, null);
      continue;
    }
    const parsed = state(entry);
    if (parsed) out.set(tag, parsed);
  }
  return out;
}
