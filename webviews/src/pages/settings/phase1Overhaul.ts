// Phase 1 settings overhaul (Lucas + Austin): derived 1:1 from ./phase1Layout.json, the single
// source of truth shared live between the cmux Settings app (via Vite HMR) and the interactive
// Settings Lab (via dev-server/phase1LabHost.ts). Editing either surface updates both immediately.
import type { CategoryCard } from "./categories";
import rawLayout from "./phase1Layout.json";

export type Phase1LeadWidget = "updateHero" | "textSize" | "backgroundShelf";
export type Phase1CustomRowKey = "general.storage" | "general.resetAll" | "updates.changelog" | "keyboard.shortcuts";

export type Phase1ConditionalSpec = {
  parent: string;
  equals?: unknown;
  notEquals?: unknown;
};

export type Phase1LayoutRow = {
  key: string;
  title: string;
  summary: string;
};

export type Phase1LayoutSection = {
  id: string;
  title: string;
  leadWidget?: Phase1LeadWidget;
  rows: readonly Phase1LayoutRow[];
};

export type Phase1LayoutPage = {
  sections: readonly Phase1LayoutSection[];
  cut?: readonly string[];
};

export type Phase1LayoutDocument = {
  version: number;
  date?: string;
  sidebarOrder?: readonly { id: string; label: string; categories: readonly string[] }[];
  conditionals: Readonly<Record<string, Phase1ConditionalSpec>>;
  pages: Readonly<Record<string, Phase1LayoutPage>>;
};

export const PHASE1_LAYOUT = rawLayout as unknown as Phase1LayoutDocument;

export const PHASE1_CUSTOM_ROW_KEYS: ReadonlySet<string> = new Set<Phase1CustomRowKey>([
  "general.storage",
  "general.resetAll",
  "updates.changelog",
  "keyboard.shortcuts",
]);

export function isPhase1CustomRowKey(key: string): key is Phase1CustomRowKey {
  return PHASE1_CUSTOM_ROW_KEYS.has(key);
}

const customRowSections: Record<string, string> = {};
for (const [pageId, page] of Object.entries(PHASE1_LAYOUT.pages)) {
  for (const section of page.sections) {
    for (const row of section.rows) {
      if (isPhase1CustomRowKey(row.key)) {
        customRowSections[row.key] = pageId;
      }
    }
  }
}

export function phase1CustomRowSection(key: string): string | null {
  return customRowSections[key] ?? null;
}

export type Phase1SectionSpec = {
  id: string;
  title: string;
  leadWidget?: Phase1LeadWidget;
  rows: readonly string[];
};

const pagesMap: Record<string, readonly Phase1SectionSpec[]> = {};
const titlesMap: Record<string, string> = {};
const summariesMap: Record<string, string> = {};

for (const [pageId, page] of Object.entries(PHASE1_LAYOUT.pages)) {
  pagesMap[pageId] = page.sections.map((section) => ({
    id: section.id,
    title: section.title,
    leadWidget: section.leadWidget,
    rows: section.rows.map((row) => row.key),
  }));
  for (const section of page.sections) {
    for (const row of section.rows) {
      if (row.title) titlesMap[row.key] = row.title;
      if (row.summary) summariesMap[row.key] = row.summary;
    }
  }
}

const CHIEF_SUMMARIES: Readonly<Record<string, string>> = {
  "home.chiefBubbleStyle": "Choose iMessage or theme colors for Chief chat bubbles.",
  "home.feedInChief": "Include workspace activity updates inside Chief chat.",
  "home.bubbleColors.sent": "Background color for messages you send to the Chief.",
  "home.bubbleColors.sentText": "Text color for messages you send to the Chief.",
  "home.bubbleColors.received": "Background color for the Chief's reply bubbles.",
  "home.bubbleColors.receivedText": "Text color for the Chief's reply bubbles.",
  "chief.permissionMode": "Set what the Chief may run without asking for approval.",
  "chief.reactionsCanWake": "Let emoji reactions on messages trigger a Chief reply.",
  "chief.autoRouteSubagents": "Automatically pick the best agent for delegated tasks.",
};

for (const [key, summary] of Object.entries(CHIEF_SUMMARIES)) {
  if (!summariesMap[key]) summariesMap[key] = summary;
}

export const PHASE1_PAGES: Readonly<Record<string, readonly Phase1SectionSpec[]>> = pagesMap;
export const PHASE1_TITLES: Readonly<Record<string, string>> = titlesMap;
export const PHASE1_SUMMARIES: Readonly<Record<string, string>> = summariesMap;

export const PHASE1_CARDS: Readonly<
  Record<
    string,
    {
      lead: readonly CategoryCard[];
      trail: readonly CategoryCard[];
      actions: readonly string[];
      hideAppearanceBar?: boolean;
    }
  >
> = {
  general: { lead: [], trail: [], actions: [] },
  updates: { lead: [], trail: [], actions: [] },
  appearance: { lead: [], trail: [], actions: [], hideAppearanceBar: true },
  sidebar: { lead: [], trail: [], actions: [], hideAppearanceBar: true },
  tabs: { lead: [], trail: [], actions: [] },
  terminal: { lead: ["terminalInfo"], trail: ["ghosttyDiagnostics"], actions: [] },
  editor: { lead: [], trail: [], actions: [] },
  browser: { lead: [], trail: ["browserProfiles"], actions: [] },
  chat: { lead: [], trail: [], actions: [] },
  agents: {
    lead: [],
    trail: ["agentCustomization", "agentSkills", "agentTools", "worktreeSetup"],
    actions: [],
  },
  // Projects & Setup (Environments) folded into Cloud as its last card (Settings audit, Leo 2026-12-08: "ok agreed").
  cloud: { lead: ["cloudModels"], trail: ["cloudCompute", "cloudEnvironments"], actions: [] },
  computerUse: { lead: ["computerUse"], trail: [], actions: [] },
  models: { lead: ["models"], trail: [], actions: [] },
  mcpServers: { lead: ["mcpServers"], trail: [], actions: [] },
  accounts: { lead: ["accounts", "billing"], trail: [], actions: [] },
  notifications: { lead: [], trail: [], actions: [] },
  keyboard: { lead: [], trail: [], actions: ["keyboard"] },
  mobile: { lead: [], trail: ["mobile"], actions: [] },
  developer: { lead: ["developerTokens", "keys"], trail: ["advancedInfo", "advancedActions"], actions: [] },
  devices: { lead: ["devices"], trail: ["tailnet"], actions: [] },
  import: { lead: ["importSuggestions"], trail: [], actions: [] },
  privacy: { lead: [], trail: ["sharedLinks"], actions: [] },
};

const conditionalMap: Record<string, { parent: string; active: (value: unknown) => boolean }> = {};
for (const [key, spec] of Object.entries(PHASE1_LAYOUT.conditionals ?? {})) {
  conditionalMap[key] = {
    parent: spec.parent,
    active: (value: unknown) => {
      if (spec.notEquals !== undefined) {
        return value !== undefined && value !== null && value !== spec.notEquals;
      }
      if (spec.equals === true) return value !== false;
      if (spec.equals !== undefined) return value === spec.equals;
      return value !== false;
    },
  };
}

/** Dependent rows: always visible, dimmed and disabled while their parent setting is off. */
export const PHASE1_CONDITIONAL: Readonly<Record<string, { parent: string; active: (value: unknown) => boolean }>> =
  conditionalMap;
