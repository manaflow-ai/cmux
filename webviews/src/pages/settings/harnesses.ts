// What Settings > Agents reads from the harnesses' health (cx-ny85): shared by the Harnesses card
// and the section list's badge, so the list does not load the card.
import type { HarnessRow, HarnessesState, ProviderAccount } from "./ops";
import { intl } from "../../ui/intl";

/** Rows the page can update with one click (outdated, no sudo needed, a channel the owner runs). */
export function updatable(state: HarnessesState | null | undefined): HarnessRow[] {
  const harnesses = state?.harnesses;
  if (!harnesses || harnesses.length === 0) return [];
  const jobs = state.jobs;
  let unsettled: Set<string> | undefined;
  if (jobs && jobs.length > 0) {
    for (let i = 0; i < jobs.length; i += 1) {
      const job = jobs[i]!;
      if (job.state === "exited") continue;
      if (!unsettled) unsettled = new Set();
      for (let j = 0; j < job.profiles.length; j += 1) unsettled.add(job.profiles[j]!);
    }
  }
  const out: HarnessRow[] = [];
  for (let i = 0; i < harnesses.length; i += 1) {
    const row = harnesses[i]!;
    if (offersUpdate(row) && !unsettled?.has(row.id)) out.push(row);
  }
  return out;
}

/** Whether a row shows Update: the owner refuses elevated plans and channels it cannot run. */
export function offersUpdate(row: HarnessRow): boolean {
  return !!row.outdated && !!row.update && !row.update.elevated && row.ownerUpdate === true;
}

/** A job still being created, running, or whose creation reply was lost blocks a second update;
 * any end observation (`exited`, even with an unknown outcome) settles it. */
export function updateUnsettled(state: HarnessesState | null | undefined, id: string): boolean {
  const jobs = state?.jobs;
  if (!jobs) return false;
  for (let i = 0; i < jobs.length; i += 1) {
    const job = jobs[i]!;
    if (job.state !== "exited" && job.profiles.includes(id)) return true;
  }
  return false;
}

/** Whether Settings > Agents wants a look: a harness is outdated, signed out or its sign-in expired. */
export function harnessesNeedAttention(state: HarnessesState | null | undefined): boolean {
  const harnesses = state?.harnesses;
  if (!harnesses) return false;
  for (let i = 0; i < harnesses.length; i += 1) {
    const row = harnesses[i]!;
    if (row.outdated || row.auth === "signedOut" || row.auth === "expired") return true;
  }
  return false;
}

/** The provider family whose accounts a harness row lists (`codex`, `claude`), or null. */
export function harnessFamily(row: HarnessRow): string | null {
  if (row.id === "codex") return "codex";
  if (row.id === "claude" || row.kind === "claude-stdio") return "claude";
  return null;
}

/** The ids of the rows that carry their family's accounts: the first row of each family. */
export function accountRows(state: HarnessesState | null | undefined): Map<string, string> {
  const rows = new Map<string, string>();
  const harnesses = state?.harnesses;
  if (!harnesses || harnesses.length === 0) return rows;
  const seenFamilies = new Set<string>();
  for (let i = 0; i < harnesses.length; i += 1) {
    const row = harnesses[i]!;
    const family = harnessFamily(row);
    if (family && !seenFamilies.has(family)) {
      seenFamilies.add(family);
      rows.set(row.id, family);
    }
  }
  return rows;
}

/** A family's accounts, the CLI's own login first; null when the daemon lists no accounts. */
export function accountsFor(state: HarnessesState | null | undefined, family: string): ProviderAccount[] | null {
  const accounts = state?.accounts;
  if (!accounts) return null;
  const builtin: ProviderAccount[] = [];
  const extra: ProviderAccount[] = [];
  for (let i = 0; i < accounts.length; i += 1) {
    const account = accounts[i]!;
    if (account.family !== family) continue;
    if (account.builtin) builtin.push(account);
    else extra.push(account);
  }
  for (let i = 0; i < extra.length; i += 1) builtin.push(extra[i]!);
  return builtin;
}

/** The account a provider row's "Authenticated · plan" line speaks for: the CLI's own login. */
export function primaryAccount(accounts: ProviderAccount[] | null): ProviderAccount | null {
  if (!accounts) return null;
  for (let i = 0; i < accounts.length; i += 1) {
    const account = accounts[i]!;
    if (account.builtin) return account;
  }
  return null;
}

// Each provider's plan ids, as its sign-in reports them, by the name the provider shows.
// ChatGPT: codex-rs PlanType (`chatgpt_plan_type`), named as Codex's `/status` names them.
// Claude: `subscriptionType`, `rateLimitTier`, `organizationType` and team seat tiers.
// Google (Antigravity, Gemini CLI): Code Assist tier ids. Copilot: `copilot_plan` and
// `access_type_sku`. Cursor: `membershipType`. Grok: `subscription_tier`. Kimi: `membership.level`.
const CHATGPT_PLANS: Record<string, string> = {
  free: "ChatGPT Free",
  go: "ChatGPT Go",
  plus: "ChatGPT Plus",
  prolite: "ChatGPT Pro 100",
  pro: "ChatGPT Pro 200",
  promax: "ChatGPT Pro 500",
  team: "ChatGPT Business",
  business: "ChatGPT Business",
  self_serve_business_prolite: "ChatGPT Business Premium",
  self_serve_business_usage_based: "ChatGPT Business",
  enterprise: "ChatGPT Enterprise",
  enterprise_cbp_usage_based: "ChatGPT Enterprise",
  enterprise_cbp_automation: "ChatGPT Enterprise",
  hc: "ChatGPT Enterprise",
  hc_consumption: "ChatGPT Enterprise",
  ent26: "ChatGPT Enterprise",
  law: "ChatGPT Enterprise",
  finserv: "ChatGPT Enterprise",
  edu: "ChatGPT Edu",
  education: "ChatGPT Edu",
  edu_plus: "ChatGPT Edu Plus",
  edu_pro: "ChatGPT Edu Pro",
  sci: "ChatGPT Academic Researchers",
  sci_plus: "ChatGPT Academic Researchers Plus",
};

const GOOGLE_PLANS: Record<string, string> = {
  "free-tier": "Gemini Code Assist Free",
  "legacy-tier": "Gemini Code Assist Legacy",
  "standard-tier": "Gemini Code Assist Standard",
  "g1-plus-tier": "Google AI Plus",
  "g1-pro-tier": "Google AI Pro",
  "g1-ultra-lite-tier": "Google AI Ultra",
  "g1-ultra-tier": "Google AI Ultra",
};

const PLAN_NAMES: Record<string, Record<string, string>> = {
  codex: CHATGPT_PLANS,
  chatgpt: CHATGPT_PLANS,
  claude: {
    free: "Claude Free",
    pro: "Claude Pro",
    claude_pro: "Claude Pro",
    default_claude_pro: "Claude Pro",
    max: "Claude Max",
    claude_max: "Claude Max",
    max_5x: "Claude Max",
    default_claude_max_5x: "Claude Max",
    ultra: "Claude Ultra",
    max_20x: "Claude Ultra",
    default_claude_max_20x: "Claude Ultra",
    default_claude_ultra: "Claude Ultra",
    team: "Claude Team",
    claude_team: "Claude Team",
    team_standard: "Claude Team Standard",
    team_tier_1: "Claude Team Premium",
    enterprise: "Claude Enterprise",
    claude_enterprise: "Claude Enterprise",
  },
  antigravity: GOOGLE_PLANS,
  gemini: GOOGLE_PLANS,
  copilot: {
    free_limited_copilot: "Copilot Free",
    free: "Copilot Free",
    free_educational_quota: "Copilot Student",
    individual_edu: "Copilot Student",
    individual: "Copilot Pro",
    individual_pro: "Copilot Pro+",
    individual_max: "Copilot Max",
    business: "Copilot Business",
    enterprise: "Copilot Enterprise",
  },
  cursor: {
    free: "Cursor Free",
    hobby: "Cursor Hobby",
    free_trial: "Cursor Pro Trial",
    pro: "Cursor Pro",
    pro_student: "Cursor Pro",
    pro_plus: "Cursor Pro+",
    ultra: "Cursor Ultra",
    team: "Cursor Teams",
    enterprise: "Cursor Enterprise",
    express: "Cursor Start",
  },
  grok: {
    supergrok: "SuperGrok",
    supergrok_heavy: "SuperGrok Heavy",
    x_premium_plus: "X Premium+",
  },
  kimi: {
    level_free: "Kimi Adagio",
    level_trial: "Kimi Andante",
    level_basic: "Kimi Moderato",
    level_intermediate: "Kimi Allegretto",
    level_advanced: "Kimi Allegro",
  },
};

/** The product word before a plan name the map does not know ("ChatGPT" for Codex). */
const PLAN_BRANDS: Record<string, string> = {
  codex: "ChatGPT",
  chatgpt: "ChatGPT",
  claude: "Claude",
  copilot: "Copilot",
  cursor: "Cursor",
  kimi: "Kimi",
};

/**
 * A plan as its product names it (`plus` from a Codex token is "ChatGPT Plus", `g1-pro-tier` is
 * "Google AI Pro"). A plan id the map does not know still reads as a name: its words capitalized,
 * after the product's own word ("some_new_plan" from Codex is "ChatGPT Some New Plan"). Text that
 * is already a name (it has a space or a capital) is kept as given.
 */
const UNIFIED_PREFIX_RE = /^unified_/;
const WS_RE = /\s/;
const UPPER_RE = /[A-Z]/;
const LOWER_RE = /[a-z]/;
const PLAN_PREFIX_RE = /^(?:claude|level)_/;
const PLAN_SEP_RE = /[_\-\s]+/;

export function planName(family: string, plan: string | null | undefined): string | null {
  const raw = plan?.trim();
  if (!raw) return null;
  const id = raw.toLowerCase().replace(UNIFIED_PREFIX_RE, "");
  const known = PLAN_NAMES[family]?.[id];
  if (known) return known;
  if (WS_RE.test(raw) || (UPPER_RE.test(raw) && LOWER_RE.test(raw))) return raw;
  const rawWords = id.replace(PLAN_PREFIX_RE, "").split(PLAN_SEP_RE);
  const words: string[] = [];
  const brand = PLAN_BRANDS[family];
  let checkedBrand = false;
  for (const word of rawWords) {
    if (!word) continue;
    if (!checkedBrand) {
      checkedBrand = true;
      if (brand && word !== brand.toLowerCase()) words.push(brand);
    }
    words.push(word[0]!.toUpperCase() + word.slice(1));
  }
  if (!checkedBrand && brand) words.push(brand);
  return words.join(" ");
}

/** When acpmux last checked any harness (ms since the epoch), or null. */
export function newestCheck(state: HarnessesState | null | undefined): number | null {
  const harnesses = state?.harnesses;
  if (!harnesses) return null;
  let newest: number | null = null;
  for (let i = 0; i < harnesses.length; i += 1) {
    const checkedAt = harnesses[i]!.checkedAt;
    if (typeof checkedAt === "number" && (newest === null || checkedAt > newest)) newest = checkedAt;
  }
  return newest;
}

const RELATIVE_TIME_OPTS: Intl.RelativeTimeFormatOptions = { numeric: "always", style: "short" };

/** How long ago `then` was, in the page's locale ("5 min. ago"); null under a minute. */
export function agoText(then: number, now: number, locale: string): string | null {
  const minutes = Math.floor((now - then) / 60_000);
  if (minutes < 1) return null;
  const format = intl.RelativeTimeFormat(locale, RELATIVE_TIME_OPTS);
  if (minutes < 60) return format.format(-minutes, "minute");
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return format.format(-hours, "hour");
  return format.format(-Math.floor(hours / 24), "day");
}
