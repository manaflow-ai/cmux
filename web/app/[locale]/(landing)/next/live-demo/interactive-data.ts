export type ProviderId = "account" | "favorites" | "claude" | "openai" | "gemini" | "opencode" | "copilot";

export type ReasoningLevel = "Low" | "Medium" | "High" | "Extra High" | "Max" | "Ultracode";

export type ModelOption = {
  id: string;
  name: string;
  provider: Exclude<ProviderId, "account" | "favorites">;
  favorite?: boolean;
};

export const DEFAULT_DEMO_MODEL: ModelOption = {
  id: "gpt-6.3-astra",
  name: "GPT-6.3 Astra",
  provider: "openai",
  favorite: true,
};

export const TOUR_SWITCH_MODEL: ModelOption = {
  id: "fable-5.2",
  name: "Fable 5.2",
  provider: "claude",
  favorite: true,
};

export const MODEL_CATALOG: ModelOption[] = [
  { id: "opus-5.5", name: "Opus 5.5", provider: "claude", favorite: true },
  TOUR_SWITCH_MODEL,
  { id: "sonnet-5.5", name: "Sonnet 5.5", provider: "claude", favorite: true },
  { id: "haiku-5.5", name: "Haiku 5.5", provider: "claude" },
  { id: "fable-5.1", name: "Fable 5.1", provider: "claude" },
  { id: "fable-5", name: "Fable 5", provider: "claude" },
  { id: "opus-5", name: "Opus 5", provider: "claude" },
  { id: "opus-4.8", name: "Opus 4.8", provider: "claude" },
  { id: "sonnet-5", name: "Sonnet 5", provider: "claude" },
  { id: "sonnet-4.6", name: "Sonnet 4.6", provider: "claude" },
  DEFAULT_DEMO_MODEL,
  { id: "gpt-6.3-sol", name: "GPT-6.3 Sol", provider: "openai" },
  { id: "gpt-6.3-luna", name: "GPT-6.3 Luna", provider: "openai" },
  { id: "gpt-6.1-sol", name: "GPT-6.1 Sol", provider: "openai" },
  { id: "gpt-6-astra", name: "GPT-6 Astra", provider: "openai", favorite: true },
  { id: "gpt-6-luna", name: "GPT-6 Luna", provider: "openai" },
  { id: "gpt-5.6-sol", name: "GPT-5.6 Sol", provider: "openai" },
  { id: "gpt-5.6-luna", name: "GPT-5.6 Luna", provider: "openai" },
  { id: "gpt-5.6-terra", name: "GPT-5.6 Terra", provider: "openai" },
  { id: "gpt-5.5", name: "GPT-5.5", provider: "openai" },
  { id: "gemini-4-neon", name: "Gemini 4 Neon", provider: "gemini", favorite: true },
  { id: "gemini-4-flash", name: "Gemini 4 Flash", provider: "gemini" },
  { id: "gemini-4-pro", name: "Gemini 4 Pro", provider: "gemini" },
  { id: "deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash", provider: "opencode", favorite: true },
  { id: "deepseek-v4.1-pro", name: "DeepSeek V4.1 Pro", provider: "opencode" },
  { id: "opencode-gpt-6.1-sol", name: "GPT-6.1 Sol", provider: "opencode" },
  { id: "opencode-fable-5.2", name: "Claude Fable 5.2", provider: "opencode" },
  { id: "copilot-opus-5.5", name: "Opus 5.5", provider: "copilot" },
  { id: "copilot-gpt-6.1-sol", name: "GPT-6.1 Sol", provider: "copilot" },
  { id: "copilot-sonnet-5.5", name: "Sonnet 5.5", provider: "copilot" },
];

export const REASONING_LEVELS: ReasoningLevel[] = [
  "Low",
  "Medium",
  "High",
  "Extra High",
  "Max",
  "Ultracode",
];

export const PERMISSION_MODES = [
  "default",
  "accept-edits",
  "auto",
  "bypass",
] as const;

export type PermissionMode = (typeof PERMISSION_MODES)[number];

export const PROJECTS = ["cmux", "cmux-web", "cmux-ios"] as const;
export const MACHINES = ["This Mac", "Cloud"] as const;

export type ChatToolStep = {
  tool: string;
  detail: string;
  duration: string;
};

export type ChatWorkingState = {
  startedAt: number;
  durationSec: number;
  activities: string[];
};

export type ChatMention = {
  kind: "computer-use" | "browser-use" | "chat";
  label?: string;
  provider?: "claude" | "openai" | "gemini" | "opencode";
};

/** A message another session sent this chat (cmux agent send): the app shows
    it inline as the sender's mark, a chip with its name and a one-line preview. */
export type ChatPeer = {
  from: string;
  provider: "claude" | "openai" | "gemini" | "opencode";
};

export type ChatMessage = {
  id: string;
  role: "user" | "assistant";
  text: string;
  mention?: ChatMention;
  peer?: ChatPeer;
  codeChip?: string;
  afterChip?: string;
  workedLabel?: string;
  workingLabel?: string;
  workingActivity?: string;
  steps?: ChatToolStep[];
  working?: ChatWorkingState;
  permissionCard?: {
    command: string;
    reason: string;
    resolved?: "allowed" | "denied";
  };
};

export type BrowserTabKind = "github-pr" | "x-home" | "localhost";

export type DiffLine = {
  kind: "meta" | "hunk" | "del" | "add" | "ctx";
  text: string;
};

export type DemoWorkspaceKind = "split" | "newtab";

export type DemoWorkspace = {
  id: string;
  title: string;
  sidebarIcon?: "x" | "github" | "terminal";
  status?: "dot" | "spinner";
  /** Persistent workspace color tint (`unread` = purple, `waiting` = amber). */
  glow?: "unread" | "waiting";
  kind: DemoWorkspaceKind;
  chatTabTitle: string;
  modelId?: string;
  reasoning?: ReasoningLevel;
  messages: ChatMessage[];
  browserTab: BrowserTabKind;
  diffTitle: string;
  diffLines: DiffLine[];
};

export const PRIME_DIFF_LINES: DiffLine[] = [
  { kind: "meta", text: "diff --git a/src/middleware/rate-limit.ts b/src/middleware/rate-limit.ts" },
  { kind: "meta", text: "index 90df67f..adbe132 100644" },
  { kind: "meta", text: "--- a/src/middleware/rate-limit.ts" },
  { kind: "meta", text: "+++ b/src/middleware/rate-limit.ts" },
  { kind: "hunk", text: "@@ -18,14 +18,18 @@ export async function checkQuota(key: string) {" },
  { kind: "ctx", text: "   const now = Date.now();" },
  { kind: "ctx", text: "   const windowStart = now - WINDOW_MS;" },
  { kind: "del", text: "-  const count = await redis.zcount(key, windowStart, now);" },
  { kind: "del", text: "-  if (count >= MAX_REQUESTS) return { allowed: false };" },
  { kind: "del", text: "-  await redis.zadd(key, now, crypto.randomUUID());" },
  { kind: "add", text: "+  const [count] = await redis" },
  { kind: "add", text: "+    .multi()" },
  { kind: "add", text: "+    .zremrangebyscore(key, 0, windowStart)" },
  { kind: "add", text: "+    .zcard(key)" },
  { kind: "add", text: "+    .zadd(key, now, `${now}:${crypto.randomUUID()}`)" },
  { kind: "add", text: "+    .pexpire(key, WINDOW_MS)" },
  { kind: "add", text: "+    .exec();" },
  { kind: "ctx", text: "" },
  { kind: "ctx", text: "   return { allowed: Number(count) < MAX_REQUESTS, remaining: Math.max(0, MAX_REQUESTS - Number(count)) };" },
  { kind: "ctx", text: " }" },
];

export const GLASS_DIFF_LINES: DiffLine[] = [
  { kind: "meta", text: "diff --git a/src/checkout/tax.ts b/src/checkout/tax.ts" },
  { kind: "meta", text: "index 4e91c2a..91b8f04 100644" },
  { kind: "meta", text: "--- a/src/checkout/tax.ts" },
  { kind: "meta", text: "+++ b/src/checkout/tax.ts" },
  { kind: "hunk", text: "@@ -34,10 +34,12 @@ export function roundLineTax(cents: number, rateBps: number) {" },
  { kind: "ctx", text: "   const numerator = BigInt(cents) * BigInt(rateBps);" },
  { kind: "del", text: "-  return Number(numerator / 10000n);" },
  { kind: "add", text: "+  // Half-to-even banker's rounding matches Stripe invoice totals." },
  { kind: "add", text: "+  return Number(divRoundHalfEven(numerator, 10000n));" },
  { kind: "ctx", text: " }" },
];

export const INITIAL_WORKSPACES: DemoWorkspace[] = [
  {
    id: "workspace-22",
    title: "workspace-22",
    kind: "newtab",
    chatTabTitle: "New Tab",
    messages: [],
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: PRIME_DIFF_LINES,
  },
  {
    id: "greeting",
    title: "Fix rate limiter race",
    kind: "split",
    chatTabTitle: "Fix rate limiter race",
    modelId: DEFAULT_DEMO_MODEL.id,
    reasoning: "Medium",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: PRIME_DIFF_LINES,
    messages: [
      {
        id: "m1",
        role: "user",
        text: "Some requests get through even after they hit the rate limit. Can you fix it and open a PR?",
      },
      {
        id: "m2",
        role: "assistant",
        workedLabel: "Worked for 4s",
        text: "Requests arriving at the same time could slip past the limit. I fixed it and checked that the limit holds with 200 simultaneous requests.",
        codeChip: "bun test",
        afterChip: "(42/42 passed). Opened PR #418.",
        steps: [
          { tool: "Read", detail: "src/middleware/rate-limit.ts", duration: "0.4s" },
          { tool: "Edit", detail: "src/middleware/rate-limit.ts (+7 -3)", duration: "1.1s" },
          { tool: "Bash", detail: "bun test tests/rate-limit.test.ts · 42 pass", duration: "2.5s" },
        ],
      },
    ],
  },
  {
    id: "scroll-usage",
    title: "Idempotent Stripe webhooks",
    status: "dot",
    kind: "split",
    chatTabTitle: "Idempotent Stripe webhooks",
    modelId: "gpt-6.1-sol",
    reasoning: "High",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: GLASS_DIFF_LINES,
    messages: [
      { id: "su1", role: "user", text: "Make Stripe webhook replay idempotent across worker restarts." },
      {
        id: "su2",
        role: "assistant",
        workedLabel: "Worked for 9s",
        text: "Added a unique constraint on stripe_event_id and wrapped handler commits in an advisory lock. Duplicate deliveries now return 200 without double-crediting.",
        steps: [
          { tool: "Read", detail: "src/billing/webhooks.ts", duration: "1.1s" },
          { tool: "Edit", detail: "src/billing/webhooks.ts (+18 -6)", duration: "3.2s" },
          { tool: "Test", detail: "webhook-replay.test.ts · 19 pass", duration: "4.7s" },
        ],
      },
    ],
  },
  {
    id: "find-source",
    title: "Profile slow memberships query",
    status: "spinner",
    kind: "split",
    chatTabTitle: "Profile slow memberships query",
    modelId: "gemini-4-neon",
    reasoning: "High",
    browserTab: "localhost",
    diffTitle: "git diff",
    diffLines: PRIME_DIFF_LINES,
    messages: [
      { id: "fs1", role: "user", text: "Profile the slow org-members query on the dashboard." },
      {
        id: "fs2",
        role: "assistant",
        workedLabel: "Worked for 6s",
        text: "Seq scan on memberships(org_id, archived_at). Adding a partial composite index dropped p95 latency from 240ms to 4.8ms.",
        steps: [
          { tool: "Bash", detail: "EXPLAIN ANALYZE SELECT ... FROM memberships", duration: "1.8s" },
          { tool: "Edit", detail: "migrations/0041_memberships_idx.sql", duration: "4.2s" },
        ],
      },
    ],
  },
  {
    id: "spaces-chief",
    title: "Sheet fling velocity",
    kind: "split",
    chatTabTitle: "Sheet fling velocity",
    modelId: "fable-5.2",
    reasoning: "Medium",
    browserTab: "x-home",
    diffTitle: "git diff",
    diffLines: GLASS_DIFF_LINES,
    messages: [
      { id: "sc1", role: "user", text: "Make the bottom sheet track finger velocity on fling dismiss." },
      {
        id: "sc2",
        role: "assistant",
        workedLabel: "Worked for 7s",
        text: "Switched release threshold to projected velocity > 420px/s and removed the tap delay on iOS Safari.",
      },
    ],
  },
  {
    id: "new-window-styles",
    title: "OpenAPI v2 examples",
    status: "dot",
    kind: "split",
    chatTabTitle: "OpenAPI v2 examples",
    modelId: "deepseek-v4.1-flash",
    reasoning: "Medium",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: PRIME_DIFF_LINES,
    messages: [
      { id: "nw1", role: "user", text: "Generate OpenAPI examples for the v2 webhooks endpoints." },
      {
        id: "nw2",
        role: "assistant",
        workedLabel: "Worked for 5s",
        text: "Added typed request/response examples for all 8 webhook events and verified schema validation.",
      },
    ],
  },
  // Purple colored workspace group (Checkout v2)
  {
    id: "remove-chief-pets",
    title: "Apple Pay express checkout",
    kind: "split",
    chatTabTitle: "Apple Pay express checkout",
    modelId: "gemini-4-neon",
    reasoning: "Medium",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: GLASS_DIFF_LINES,
    messages: [
      { id: "rc1", role: "user", text: "Wire Apple Pay express checkout into the unified payment sheet." },
      {
        id: "rc2",
        role: "assistant",
        workedLabel: "Worked for 11s",
        text: "Mounted PaymentRequestButton with live shipping rate callbacks and fallback card capture.",
      },
    ],
  },
  {
    id: "chief-onboarding",
    title: "Fix 1-cent VAT rounding",
    kind: "split",
    chatTabTitle: "Fix 1-cent VAT rounding",
    modelId: "gpt-6-astra",
    reasoning: "High",
    browserTab: "localhost",
    diffTitle: "git diff",
    diffLines: GLASS_DIFF_LINES,
    messages: [
      { id: "co1", role: "user", text: "Fix the 1-cent VAT rounding drift between cart preview and invoice." },
      {
        id: "co2",
        role: "assistant",
        workedLabel: "Worked for 6s",
        text: "Switched line-item tax calculation to BigInt half-to-even rounding to match Stripe totals.",
      },
    ],
  },
  {
    id: "remove-preview",
    title: "Move PDF invoices to queue",
    kind: "split",
    chatTabTitle: "Move PDF invoices to queue",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: PRIME_DIFF_LINES,
    messages: [
      { id: "rp1", role: "user", text: "Move PDF rendering off the API thread into a background queue." },
      { id: "rp2", role: "assistant", workedLabel: "Worked for 8s", text: "Added async job dispatch with signed R2 download URLs." },
    ],
  },
  {
    id: "fix-chat-bg",
    title: "Webhook retry backoff",
    kind: "split",
    chatTabTitle: "Webhook retry backoff",
    modelId: "gpt-6.1-sol",
    reasoning: "High",
    browserTab: "localhost",
    diffTitle: "git diff",
    diffLines: PRIME_DIFF_LINES,
    messages: [
      { id: "fc1", role: "user", text: "Add exponential backoff with jitter for failed customer webhooks." },
      { id: "fc2", role: "assistant", workedLabel: "Worked for 5s", text: "Configured 6 retry tiers up to 12h with dead-letter inspection." },
    ],
  },
  {
    id: "settings-scan",
    title: "pricing-tiers",
    kind: "split",
    chatTabTitle: "Annual billing toggle",
    modelId: "gemini-4-flash",
    reasoning: "Low",
    browserTab: "localhost",
    diffTitle: "git diff",
    diffLines: GLASS_DIFF_LINES,
    messages: [
      { id: "ss1", role: "user", text: "Add annual billing toggle with tabular-nums price transitions." },
      { id: "ss2", role: "assistant", workedLabel: "Worked for 6s", text: "Updated plan cards with tabular numerals and zero width jitter." },
    ],
  },
  {
    id: "omnidensity",
    title: "Coupon expiry checks",
    kind: "split",
    chatTabTitle: "Coupon expiry checks",
    modelId: "deepseek-v4.1-flash",
    reasoning: "Medium",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: GLASS_DIFF_LINES,
    messages: [
      { id: "od1", role: "user", text: "Validate coupon expiry and redemption caps before checkout." },
      { id: "od2", role: "assistant", workedLabel: "Worked for 5s", text: "Added atomic redemption checks and inline error copy." },
    ],
  },
  {
    id: "design",
    title: "Design Tokens",
    kind: "split",
    chatTabTitle: "Audit modal dark contrast",
    browserTab: "localhost",
    diffTitle: "git diff",
    diffLines: GLASS_DIFF_LINES,
    messages: [
      { id: "ds1", role: "user", text: "Audit dark mode surface contrast across all modal menus." },
      { id: "ds2", role: "assistant", workedLabel: "Worked for 4s", text: "Verified all 24 foreground/surface pairs pass WCAG AA." },
    ],
  },
  {
    id: "screenshot-bot",
    title: "Fix Turborepo cache misses",
    kind: "split",
    chatTabTitle: "Fix Turborepo cache misses",
    modelId: "copilot-gpt-6.1-sol",
    reasoning: "Medium",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: PRIME_DIFF_LINES,
    messages: [
      { id: "sb1", role: "user", text: "Speed up Turborepo remote cache hits on PR branches." },
      { id: "sb2", role: "assistant", workedLabel: "Worked for 6s", text: "Normalized lockfile hash inputs; median CI dropped from 6m to 1m 45s." },
    ],
  },
  // Amber colored workspace (Staging deploy waiting on approval)
  {
    id: "liquid-glass",
    title: "eu-west staging",
    kind: "split",
    chatTabTitle: "Run eu-west DB migration",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: GLASS_DIFF_LINES,
    messages: [
      { id: "lg1", role: "user", text: "Run database migrations on eu-west staging and verify health checks." },
      {
        id: "lg2",
        role: "assistant",
        workedLabel: "Worked for 6s",
        text: "Dry-run migration plan is clean (1 additive index, 0 table locks). Ready to apply to eu-west staging.",
        steps: [
          { tool: "Read", detail: "migrations/0041_memberships_idx.sql", duration: "1.4s" },
          { tool: "Verify", detail: "Staging dry-run passed", duration: "4.6s" },
        ],
        permissionCard: {
          command: "bun run db:migrate --env staging-eu",
          reason: "Needs approval before modifying staging-eu database",
        },
      },
    ],
  },
];

export type DemoPresetId =
  | "workspace"
  | "chief"
  | "monet"
  | "newtab"
  | "model-picker"
  | "palette";
