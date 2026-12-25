// The Review inbox page's state owner. Everything it shows comes from the daemon (`cmux.review.inbox`):
// which pull requests are cards, their words, their checks and what was hidden. The page keeps only
// the person's place (the chosen card, the layout), each action's answer line, and the chosen card's
// media as blob URLs (the page's content policy loads no remote media). React reads it through
// `useSyncExternalStore`.
import { isPageError, type PageClient } from "../shared/pageClient";
import {
  LAYOUTS,
  ReviewOps,
  type ReviewAction,
  type ReviewActReply,
  type ReviewCard,
  type ReviewHidden,
  type ReviewInboxReply,
  type ReviewLayout,
  type ReviewMedia,
  type ReviewMediaRef,
} from "./types";

/** Blob URLs kept at once; the oldest is revoked past it. */
const MEDIA_KEEP = 24;
const LAYOUT_KEY = "cmux.review.layout";
/** The layout the page opens with until the person picks another. */
export const DEFAULT_LAYOUT: ReviewLayout = "list";

export type MediaState =
  | { status: "loading" }
  | { status: "ready"; src: string; type: string }
  | { status: "failed"; message: string };

/** An action's answer, or the one in flight. A refusal shows as the daemon worded it; it is never retried. */
export interface ActState {
  action: ReviewAction;
  pending: boolean;
  ok?: boolean;
  line?: string;
}

export interface ReviewSnapshot {
  status: "idle" | "loading" | "ready" | "failed" | "unavailable";
  failure?: string;
  cards: ReviewCard[];
  hidden: ReviewHidden;
  notes: string[];
  repo: string;
  base: string;
  readAt?: number;
  /** The chosen card's number. */
  selected?: number;
  layout: ReviewLayout;
  /** By card number. */
  acts: Record<number, ActState>;
  /** The card whose comment box is open. */
  commenting?: number;
  /** By media URL. */
  media: Record<string, MediaState>;
}

const NO_HIDDEN: ReviewHidden = { fixes: [], proof: [], closed: [], drafts: [], snoozed: [], unrouted: [] };

export interface ReviewQuery {
  repo?: string;
  base?: string;
  /** Exactly these pull requests (`?prs=1,2,3` on the page URL); none: every open one into the base. */
  prs?: number[];
}

/** The page URL's query as the inbox call's params: `?repo=o/r&base=b&prs=1,2,3`. */
export function queryFrom(search: string): ReviewQuery {
  const params = new URLSearchParams(search);
  const prs = (params.get("prs") ?? "")
    .split(/[\s,]+/)
    .map((n) => Number(n.replace(/^#/, "")))
    .filter((n) => Number.isInteger(n) && n > 0);
  return {
    ...(params.get("repo") ? { repo: params.get("repo")! } : {}),
    ...(params.get("base") ? { base: params.get("base")! } : {}),
    ...(prs.length ? { prs } : {}),
  };
}

function storedLayout(): ReviewLayout {
  try {
    const value = localStorage.getItem(LAYOUT_KEY);
    return LAYOUTS.includes(value as ReviewLayout) ? (value as ReviewLayout) : DEFAULT_LAYOUT;
  } catch {
    return DEFAULT_LAYOUT;
  }
}

export class ReviewStore {
  private snapshot: ReviewSnapshot;
  private listeners = new Set<() => void>();
  private request = 0;
  private blobs: string[] = [];

  constructor(
    private readonly client: PageClient | null,
    private readonly query: ReviewQuery = {},
    layout?: ReviewLayout,
  ) {
    this.snapshot = {
      status: "idle",
      cards: [],
      hidden: NO_HIDDEN,
      notes: [],
      repo: "",
      base: "",
      layout: layout ?? storedLayout(),
      acts: {},
      media: {},
    };
  }

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  };

  getSnapshot = (): ReviewSnapshot => this.snapshot;

  /** Reads the inbox. A refresh keeps the cards on screen until the new ones arrive, and the chosen card. */
  async start(): Promise<void> {
    if (!this.client) return this.set({ status: "unavailable" });
    const request = ++this.request;
    if (this.snapshot.status !== "ready") this.set({ status: "loading", failure: undefined });
    try {
      const reply = await this.client.call<ReviewInboxReply>(ReviewOps.inbox, this.query);
      if (request !== this.request) return;
      const cards = reply.inbox?.cards ?? [];
      const kept = cards.some((c) => c.number === this.snapshot.selected) ? this.snapshot.selected : cards[0]?.number;
      this.set({
        status: "ready",
        failure: undefined,
        cards,
        hidden: { ...NO_HIDDEN, ...reply.inbox?.hidden },
        notes: reply.notes ?? [],
        repo: reply.repo,
        base: reply.base,
        readAt: reply.readAt,
        selected: kept,
      });
      const card = this.selectedCard();
      if (card) void this.loadMedia(card);
    } catch (error) {
      if (request !== this.request) return;
      // A refresh that fails keeps the cards it had; the first read says why.
      if (this.snapshot.status === "ready") return;
      this.set({ status: "failed", failure: messageOf(error) });
    }
  }

  selectedCard(): ReviewCard | undefined {
    return this.snapshot.cards.find((c) => c.number === this.snapshot.selected);
  }

  select(number: number): void {
    if (number === this.snapshot.selected) return;
    const card = this.snapshot.cards.find((c) => c.number === number);
    if (!card) return;
    this.set({ selected: number, commenting: undefined });
    void this.loadMedia(card);
  }

  /** j / k: the next or previous card. */
  move(delta: number): void {
    const { cards, selected } = this.snapshot;
    if (!cards.length) return;
    const at = cards.findIndex((c) => c.number === selected);
    const next = cards[Math.min(cards.length - 1, Math.max(0, (at < 0 ? 0 : at) + delta))];
    if (next) this.select(next.number);
  }

  setLayout(layout: ReviewLayout): void {
    if (!LAYOUTS.includes(layout)) return;
    try {
      localStorage.setItem(LAYOUT_KEY, layout);
    } catch {
      // Not kept: the page still switches.
    }
    this.set({ layout });
  }

  openComment(number: number): void {
    this.set({ commenting: number });
  }

  closeComment(): void {
    this.set({ commenting: undefined });
  }

  /**
   * Runs one action on a card through the daemon and shows its answer line. Ship sends the head the
   * card showed, so a pull request that moved since is refused there. One action per card at a time;
   * nothing is retried. In focus mode a done Ship or Not now moves on to the next card.
   */
  async act(number: number, action: ReviewAction, text?: string): Promise<void> {
    const card = this.snapshot.cards.find((c) => c.number === number);
    if (!card || !this.client || this.snapshot.acts[number]?.pending) return;
    if (action === "comment" && !text?.trim()) return;
    this.setAct(number, { action, pending: true });
    try {
      const reply = await this.client.call<ReviewActReply>(ReviewOps.act, {
        repo: card.repo,
        pr: card.number,
        action,
        head: card.head,
        ...(text?.trim() ? { text: text.trim() } : {}),
        via: "app",
      });
      this.setAct(number, { action, pending: false, ok: reply.ok, line: reply.line });
      if (action === "comment" && reply.ok) this.closeComment();
      if (reply.ok && this.snapshot.layout === "focus" && (action === "ship" || action === "later")) this.move(1);
    } catch (error) {
      this.setAct(number, { action, pending: false, ok: false, line: messageOf(error) });
    }
  }

  /** The card's media, as blob URLs, read once each. Only the chosen card's (and a grid tile's first picture). */
  async loadMedia(card: ReviewCard, only?: ReviewMediaRef): Promise<void> {
    const wanted = only ? [only] : card.media;
    await Promise.all(wanted.map((ref) => this.loadOne(ref)));
  }

  private async loadOne(ref: ReviewMediaRef): Promise<void> {
    if (!this.client || this.snapshot.media[ref.url]) return;
    this.setMedia(ref.url, { status: "loading" });
    try {
      const got = await this.client.call<ReviewMedia>(ReviewOps.media, { url: ref.url });
      const src = blobURL(got);
      this.blobs.push(ref.url);
      this.setMedia(ref.url, { status: "ready", src, type: got.contentType });
      while (this.blobs.length > MEDIA_KEEP) {
        const old = this.blobs.shift()!;
        const state = this.snapshot.media[old];
        if (state?.status === "ready") URL.revokeObjectURL(state.src);
        const { [old]: _dropped, ...rest } = this.snapshot.media;
        this.set({ media: rest });
      }
    } catch (error) {
      this.setMedia(ref.url, { status: "failed", message: messageOf(error) });
    }
  }

  private setAct(number: number, state: ActState): void {
    this.set({ acts: { ...this.snapshot.acts, [number]: state } });
  }

  private setMedia(url: string, state: MediaState): void {
    this.set({ media: { ...this.snapshot.media, [url]: state } });
  }

  private set(patch: Partial<ReviewSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...patch };
    for (const listener of this.listeners) listener();
  }
}

function blobURL(media: ReviewMedia): string {
  const bytes = Uint8Array.from(atob(media.data), (c) => c.charCodeAt(0));
  return URL.createObjectURL(new Blob([bytes], { type: media.contentType }));
}

function messageOf(error: unknown): string {
  if (isPageError(error)) return error.message || error.code;
  return error instanceof Error ? error.message : String(error);
}
