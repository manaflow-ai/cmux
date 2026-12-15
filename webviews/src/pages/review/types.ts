// The Review inbox page's ops (`cmux.review.*`): the app relays each to the local acpmux's
// `_acpmux/review/*` (ReviewPageProvider.swift). The daemon reads GitHub, decides which pull requests
// need a decision, words each card and runs every action; the page only draws and asks.

export const ReviewOps = {
  /** `{repo?, base?, prs?, freshSecs?}` → `ReviewInboxReply`. */
  inbox: "cmux.review.inbox",
  /** `{repo?, pr, action, head?, text?, via}` → `ReviewActReply`. */
  act: "cmux.review.act",
  /** `{url}` → `ReviewMedia`: one card picture or video, as base64 (the page loads only blob: media). */
  media: "cmux.review.media",
} as const;

export type ReviewAction = "ship" | "try" | "comment" | "later";
export type ReviewKind = "held" | "feature" | "setting" | "look" | "behaviour";
export type CheckState = "green" | "running" | "red" | "unknown";

export interface ReviewMediaRef {
  kind: "video" | "image";
  url: string;
  /** `before`, `after` or empty. */
  label: string;
  alt: string;
}

export interface ReviewChecks {
  state: CheckState;
  passed: number;
  failed: string[];
  pending: number;
}

export interface ReviewCard {
  repo: string;
  number: number;
  url: string;
  title: string;
  /** The full head the card was read at; Ship sends it back and is refused if the PR moved. */
  head: string;
  author: string;
  /** What changes for the person, in one plain line. */
  line: string;
  /** The decision asked, in one short question. */
  decision: string;
  kind: ReviewKind;
  highRisk: boolean;
  ios: boolean;
  /** Videos first. */
  media: ReviewMediaRef[];
  checks: ReviewChecks;
  /** Why it is held, or null. */
  held: string | null;
  /** Other open pull requests with the same change, folded into this card. */
  also: number[];
  additions: number;
  deletions: number;
  files: number;
  updatedAt: string;
}

/** What the inbox left out, so nothing vanishes unexplained. */
export interface ReviewHidden {
  fixes: number[];
  proof: number[];
  closed: number[];
  drafts: number[];
  snoozed: number[];
  unrouted: number[];
}

export interface ReviewInboxReply {
  inbox: { cards: ReviewCard[]; hidden: ReviewHidden };
  repo: string;
  base: string;
  notes: string[];
  /** Seconds since the epoch. */
  readAt: number;
}

export interface ReviewActReply {
  ok: boolean;
  line: string;
}

export interface ReviewMedia {
  contentType: string;
  size: number;
  /** Base64. */
  data: string;
}

/** The page's three layouts (Leo, 2026-11-22: "try some variants"). */
export type ReviewLayout = "list" | "focus" | "grid";
export const LAYOUTS: readonly ReviewLayout[] = ["list", "focus", "grid"];
