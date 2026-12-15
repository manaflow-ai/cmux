// An in-memory `cmux.review.*` provider for the browser dev loop (`/review/?mock`) and the gallery:
// a few cards shaped like `_acpmux/review/inbox`'s answer (one held, one red, one folded, one with a
// before/after pair), media as tiny generated pictures, and acts answered the way the daemon words
// them (Ship refuses with no ship command configured).
import { pageError, type PageClient, type PageHandler } from "../shared/pageClient";
import { ReviewOps, type ReviewCard, type ReviewInboxReply, type ReviewMedia } from "./types";

export type MockReviewKind = "cards" | "empty";

const HEAD = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678";

function card(number: number, patch: Partial<ReviewCard>): ReviewCard {
  return {
    repo: "manaflow-ai/cmux",
    number,
    url: `https://github.com/manaflow-ai/cmux/pull/${number}`,
    title: `PR ${number}`,
    head: HEAD,
    author: "cmux-agent",
    line: "",
    decision: "Changes what you see: ship it?",
    kind: "look",
    highRisk: false,
    ios: false,
    media: [],
    checks: { state: "green", passed: 41, failed: [], pending: 0 },
    held: null,
    also: [],
    additions: 120,
    deletions: 14,
    files: 6,
    updatedAt: "2026-12-14T20:00:00Z",
    ...patch,
  };
}

const media = (name: string, kind: "image" | "video" = "image", label = "") => ({
  kind,
  url: `https://github.com/user-attachments/assets/${name}`,
  label,
  alt: name,
});

export const MOCK_CARDS: ReviewCard[] = [
  card(83015, {
    title: "feat(settings): add inline segmented selectors for crisp 2-3 option rows",
    line: "Settings rows with two or three choices show them as one segmented control instead of a menu.",
    kind: "setting",
    media: [media("segmented-before", "image", "before"), media("segmented-after", "image", "after")],
  }),
  card(82739, {
    title: "Read grant card: Always Allow This Folder, Allow All Reads, and a Folder Access list in Settings",
    line: "An agent asking to read a folder offers Always Allow This Folder and Allow All Reads, listed in Settings.",
    decision: "Changes what an agent may do: ship it?",
    kind: "feature",
    highRisk: true,
    held: "label hold: wants Leo's call on Allow All Reads",
    media: [media("read-grant-card")],
  }),
  card(83555, {
    title: "Draw no scroll rail when the list fits",
    line: "Lists that fit their pane no longer draw an empty scroll rail.",
    also: [83556, 83557, 83558, 83559],
    checks: { state: "red", passed: 38, failed: ["webviews-unit", "swift-pages-tests"], pending: 0 },
  }),
  card(79121, {
    title: "fix: prevent blank chat video fullscreen transitions",
    line: "A chat video going full screen no longer flashes blank first.",
    kind: "behaviour",
    checks: { state: "running", passed: 30, failed: [], pending: 9 },
    media: [media("fullscreen-video.mp4", "video")],
  }),
];

const HIDDEN = { fixes: [83403, 83776, 83115], proof: [83750], closed: [83873], drafts: [], snoozed: [], unrouted: [] };

/** A small picture per URL: a coloured panel with its name, so before and after read apart. */
function picture(name: string): ReviewMedia {
  let hue = 7;
  for (let i = 0; i < name.length; i += 1) hue = (hue * 31 + name.charCodeAt(i)) % 360;
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="640" height="400"><rect width="640" height="400" fill="hsl(${hue} 40% 30%)"/><text x="32" y="210" font-family="system-ui" font-size="36" fill="white">${name}</text></svg>`;
  return { contentType: "image/svg+xml", size: svg.length, data: btoa(svg) };
}

export class MockReviewProvider implements PageClient {
  constructor(private readonly kind: MockReviewKind = "cards") {}

  async call<R>(op: string, params: unknown): Promise<R> {
    const p = (params ?? {}) as { pr?: number; action?: string; url?: string; text?: string };
    if (op === ReviewOps.inbox) {
      const reply: ReviewInboxReply = {
        inbox: { cards: this.kind === "empty" ? [] : MOCK_CARDS, hidden: HIDDEN },
        repo: "manaflow-ai/cmux",
        base: "feat-cmux-next",
        notes: [],
        readAt: 1_797_000_000,
      };
      return reply as R;
    }
    if (op === ReviewOps.media) {
      const name = (p.url ?? "").split("/").pop() ?? "";
      if (name.endsWith(".mp4")) throw pageError("cmux.review.failed", "media: GitHub answered 404 Not Found");
      return picture(name) as R;
    }
    if (op === ReviewOps.act) {
      const n = p.pr ?? 0;
      const line =
        p.action === "ship"
          ? 'no ship command: set "shipCommand" in ~/.acpmux/review-inbox/config.json'
          : p.action === "later"
            ? `#${n} put off until its head moves from ${HEAD.slice(0, 12)}`
            : p.action === "try"
              ? `opening #${n} in a try copy of the app`
              : `https://github.com/manaflow-ai/cmux/pull/${n}#issuecomment-1`;
      return { ok: p.action !== "ship", line } as R;
    }
    throw pageError("cmux.protocol.unknown_op", op);
  }

  async subscribe(): Promise<() => void> {
    return () => {};
  }

  handle(_op: string, _handler: PageHandler): () => void {
    return () => {};
  }
}
