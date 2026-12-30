// The host reads each Settings section needs before it draws, as shared TanStack Query options.
// The section route's loader ensures them (router.ts), so a hover or keyboard focus on a sidebar
// link reads them ahead of the click, and the card that draws them (useQuery with the same
// options) finds them in the cache: no card mounts empty and fills in a frame later.
import { queryOptions, type QueryClient } from "@tanstack/react-query";
import { normalizeMachine } from "../cloud/model";
import {
  CloudOps,
  type CloudMachine,
  type CloudPlan,
  type CloudSnapshot,
  type MachineListResult,
  type SnapshotListResult,
} from "../cloud/ops";
import { categoryById, type CategoryCard } from "./categories";
import { PHASE1_CARDS, PHASE1_PAGES, type Phase1LeadWidget } from "./phase1Overhaul";
import { resolveSettingsLink } from "./settingsLinks";
import type {
  AgentsState,
  ChannelsState,
  DoctorReport,
  KeysState,
  SharesState,
  TailnetState,
  LibraryListing,
  LooksGallery,
  LookPreview,
  Checklist,
  ArchivedState,
  HelperAppsState,
  BillingSummary,
} from "./ops";
import { asGallery, asPreview } from "./looksGallery";
import { checklistFacts } from "./customizeProgress";
import { settingsKeys } from "./queries";
import { loadCards } from "./components/cardModules";
import type { SettingsStore } from "./store";
import { releasedCardNow } from "./releaseCards";

/** How long a section's host read counts as fresh: long enough that the read a hover started is
 * the one the click shows (no second read on mount), short enough that the next visit refreshes
 * it in the background (stale-while-revalidate: the cached value shows at once). */
export const SECTION_READ_FRESH_MS = 5_000;

type SectionAction = { id: string; title: string; enabled: boolean; hint?: string | null };

/** The section's registry buttons (Reload Configuration, Import from Browser, ...). */
export function sectionActionsQuery(store: SettingsStore, section: string) {
  return queryOptions<SectionAction[]>({
    queryKey: [...settingsKeys.all, "section-actions", section],
    queryFn: () => store.sectionActions(section),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** Settings > Updates' channels for the picked `ring` (null: the host has no updater). */
export function channelsQuery(store: SettingsStore, ring: string | undefined) {
  return queryOptions<ChannelsState | null>({
    queryKey: [...settingsKeys.all, "channels", ring ?? null],
    queryFn: () => store.channelsState(ring),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** The Agents state's key; the card's live pushes and gestures write it. */
export const AGENTS_KEY = [...settingsKeys.all, "agents"] as const;

/** Settings > Agents' state (null: the host has no Agents part). */
export function agentsQuery(store: SettingsStore) {
  return queryOptions<AgentsState | null>({
    queryKey: AGENTS_KEY,
    queryFn: () => store.agentsState(),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** This Mac on Your Tailnet's key; each sign-in step writes its answer here. */
export const TAILNET_KEY = [...settingsKeys.all, "tailnet"] as const;

/** Settings > Server > This Mac on Your Tailnet: the node's snapshot (null: no tailnet here). */
export function tailnetQuery(store: SettingsStore) {
  return queryOptions<TailnetState | null>({
    queryKey: TAILNET_KEY,
    queryFn: () => store.tailnet("state"),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** The Shared Links list's key; a revoke refreshes it. */
export const SHARES_KEY = [...settingsKeys.all, "shares"] as const;

/** Settings > Privacy and Security > Shared Links: this Mac's chat shares (null: the host has none). */
export function sharesQuery(store: SettingsStore) {
  return queryOptions<SharesState | null>({
    queryKey: SHARES_KEY,
    queryFn: () => store.shares(),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

export const HELPER_APPS_KEY = [...settingsKeys.all, "helperApps"] as const;

/** Settings > Extensions > Helper Apps: the sample helper and the added ones (null: the host has none). */
export function helperAppsQuery(store: SettingsStore) {
  return queryOptions<HelperAppsState | null>({
    queryKey: HELPER_APPS_KEY,
    queryFn: () => store.helperApps(),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

export const ARCHIVED_KEY = [...settingsKeys.all, "archived"] as const;

/** Settings > Sidebar > Archived Workspaces: the archived rows (null: the host has none). */
export function archivedQuery(store: SettingsStore) {
  return queryOptions<ArchivedState | null>({
    queryKey: ARCHIVED_KEY,
    queryFn: () => store.archived(),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** Appearance > Customization Library's key; a change the card makes writes the library it answers here. */
export const LIBRARY_KEY = [...settingsKeys.all, "customize-library"] as const;

/** Appearance > Customization Library: everything the person applied, top first (null: no CLI). */
export function libraryQuery(store: SettingsStore) {
  return queryOptions<LibraryRead>({
    queryKey: LIBRARY_KEY,
    queryFn: () => store.customizeLibrary({ verb: "list" }),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

export const STANDUP_KEY = [...settingsKeys.all, "customize-standup"] as const;

/** Settings > Customize's PRs in My Build and Standup: one line per library entry, worded by the
 * CLI (null: the host cannot run it). Each library change answers it again. */
export function standupQuery(store: SettingsStore) {
  return queryOptions({
    queryKey: STANDUP_KEY,
    queryFn: () => store.customizeStandup(),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** Settings > General > Customize cmux: the checklist at settings revision `revision` with the
 * connections `has` (null: no CLI). A write moves the revision, so the progress follows it. */
/** The checklist's one key: the section read and the card share it whatever the revision and
 * connections are when each starts, so the card draws in the first screen; the card refreshes it
 * when either changes (CustomizeProgressCard). The read asks with the connections the store holds then. */
export const checklistKey = [...settingsKeys.all, "customize-checklist"] as const;

export function checklistQuery(store: SettingsStore) {
  return queryOptions<Checklist | null>({
    queryKey: checklistKey,
    queryFn: () => store.customizeChecklist(checklistFacts(store.getSnapshot())),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** The library as read, and the CLI's refusal of the read in its own words. */
export type LibraryRead = { library: LibraryListing | null; refusal: string | null };

/** Settings > Appearance > Looks' key; every change the card makes reads the gallery again here. */
export const LOOKS_KEY = [...settingsKeys.all, "looks"] as const;

/** The gallery as read: the catalog and the stack (null: no Looks part or no CLI, so no card), and
 * the CLI's refusal of the read in its own words. */
export type LooksRead = { gallery: LooksGallery | null; refusal: string | null };

/** Settings > Appearance > Looks: the catalog and every installed look, top first. The read is the
 * CLI's catalog and receipts only (no network), so the list draws at once. */
export function looksQuery(store: SettingsStore) {
  return queryOptions<LooksRead | null>({
    queryKey: LOOKS_KEY,
    queryFn: async () => {
      const outcome = await store.looks({ verb: "gallery" });
      if (!outcome) return null;
      if (outcome.kind === "value") return { gallery: asGallery(outcome.value), refusal: null };
      return { gallery: null, refusal: outcome.kind === "refusal" ? outcome.message : null };
    },
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** Loads one look's golden-sample image for a scheme (null: the repo has none, or no CLI). */
export type LookPreviewLoader = (id: string, scheme: "light" | "dark") => Promise<LookPreview | null>;

/** The store's loader: `cmux setup preview ID --scheme S`. */
export function storePreviewLoader(store: SettingsStore): LookPreviewLoader {
  return async (id, scheme) => {
    const outcome = await store.looks({ verb: "preview", id, scheme });
    return outcome?.kind === "value" ? asPreview(outcome.value) : null;
  };
}

/** One look's golden-sample image for `scheme`: each tile asks for its own once it is on screen.
 * The CLI fetches the one file and caches it a day, so a revisit answers from its cache; the page
 * keeps it for the session (a missing preview is null and is not asked again). */
export function lookPreviewQuery(load: LookPreviewLoader, id: string, scheme: "light" | "dark") {
  return queryOptions<LookPreview | null>({
    queryKey: [...LOOKS_KEY, "preview", id, scheme],
    queryFn: () => load(id, scheme),
    staleTime: Infinity,
    gcTime: Infinity,
  });
}

/** The customize doctor's key; each fix and dismiss answers it again. */
export const DOCTOR_KEY = [...settingsKeys.all, "customize-doctor"] as const;

/** Personalization > Customization Problems and the Settings notice: what `cmux customize doctor`
 * finds (null: the host cannot run it). */
export function doctorQuery(store: SettingsStore) {
  return queryOptions<DoctorReport | null>({
    queryKey: DOCTOR_KEY,
    queryFn: async () => (await store.customizeDoctor({ verb: "doctor" })).doctor,
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

/** The Keys list's key; an answer, a decline, a revoke and the host's `cmux.settings.keys.changed`
 * refresh it. */
export const KEYS_KEY = [...settingsKeys.all, "keys"] as const;

/** Settings > Keys: this Mac's keys and the requests waiting for the person (null: the host has none). */
export function keysQuery(store: SettingsStore) {
  return queryOptions<KeysState | null>({
    queryKey: KEYS_KEY,
    queryFn: () => store.keys(),
    staleTime: SECTION_READ_FRESH_MS,
    structuralSharing: true,
  });
}

export const CLOUD_BILLING_KEY = [...settingsKeys.all, "billing"] as const;
export const CLOUD_PLAN_KEY = [...settingsKeys.all, "cloud-section-plan"] as const;
export const CLOUD_MACHINES_KEY = [...settingsKeys.all, "cloud-section-machines"] as const;
export const CLOUD_SNAPSHOTS_KEY = [...settingsKeys.all, "cloud-section-snapshots"] as const;

export function cloudBillingQuery(store: SettingsStore) {
  return queryOptions<BillingSummary | null>({
    queryKey: CLOUD_BILLING_KEY,
    queryFn: async () => {
      const reply = await store.billingSummary();
      return reply.ok ? reply.value : null;
    },
    staleTime: 60_000,
    retry: false,
  });
}

export function cloudPlanQuery(store: SettingsStore) {
  return queryOptions<CloudPlan | null>({
    queryKey: CLOUD_PLAN_KEY,
    queryFn: async (): Promise<CloudPlan | null> => {
      try {
        return await store.cloudCalls.call<CloudPlan>(CloudOps.planGet, {});
      } catch {
        return null;
      }
    },
    staleTime: 30_000,
    retry: false,
  });
}

export function cloudMachinesQuery(store: SettingsStore) {
  return queryOptions<CloudMachine[] | null>({
    queryKey: CLOUD_MACHINES_KEY,
    queryFn: async (): Promise<CloudMachine[] | null> => {
      try {
        const all: CloudMachine[] = [];
        let cursor: string | null | undefined;
        for (let page = 0; page < 10; page += 1) {
          const reply: MachineListResult = await store.cloudCalls.call<MachineListResult>(
            CloudOps.machineList,
            cursor ? { cursor } : {},
          );
          for (const machine of reply.machines ?? []) all.push(normalizeMachine(machine));
          cursor = reply.next_cursor;
          if (!cursor) break;
        }
        return all;
      } catch {
        return null;
      }
    },
    staleTime: 15_000,
    retry: false,
  });
}

export function cloudSnapshotsQuery(store: SettingsStore) {
  return queryOptions<CloudSnapshot[]>({
    queryKey: CLOUD_SNAPSHOTS_KEY,
    queryFn: async (): Promise<CloudSnapshot[]> => {
      try {
        const reply = await store.cloudCalls.call<SnapshotListResult>(CloudOps.snapshotList, {});
        return reply.snapshots ?? [];
      } catch {
        return [];
      }
    },
    staleTime: 30_000,
    retry: false,
  });
}

/** The old CLI login anchors include bare names that the Settings link registry cannot resolve. */
export function modelConnectionFocus(focus: string | undefined | null): string | null {
  return focus === "claude-login" ||
    focus === "codex-login" ||
    focus === "gemini-login" ||
    focus === "antigravity-login"
    ? `models.connection.${focus}`
    : null;
}

/** The focused key's home, else the path's category, card, row or connection. */
export function routeSection(section: string | undefined, focus: string | undefined | null): string {
  if (modelConnectionFocus(focus)) return "models";
  return resolveSettingsLink(section, focus).section;
}

/** One read a section draws from: its query options, and whether a stale copy refreshes. */
export type SectionRead = {
  options: { queryKey: readonly unknown[] };
  revalidate: boolean;
  paintWhileLoading?: boolean;
};

/** Every read `section` draws from; empty for a section with only schema rows. */
export function sectionReads(store: SettingsStore, section: string): SectionRead[] {
  const category = categoryById(section);
  const phase1 = PHASE1_CARDS[category.id];
  // A card behind a closed release flag draws nothing, so its data is not read (releaseCards.ts).
  const cards = new Set<CategoryCard>();
  const lead = phase1 ? phase1.lead : category.lead;
  const trail = phase1 ? phase1.trail : category.trail;
  for (let i = 0; i < lead.length; i += 1) {
    const card = lead[i]!;
    if (releasedCardNow(card)) cards.add(card);
  }
  for (let i = 0; i < trail.length; i += 1) {
    const card = trail[i]!;
    if (releasedCardNow(card)) cards.add(card);
  }
  const actions = phase1 ? phase1.actions : category.actions;
  const reads: SectionRead[] = [];
  // The store's own keys (theme colors, accounts, harnesses) read through its query defaults and
  // stay fresh until the host pushes a change; the per-section host reads refresh when stale.
  for (const id of actions) reads.push({ options: sectionActionsQuery(store, id), revalidate: true });
  if (cards.has("themeStudio")) reads.push({ options: { queryKey: settingsKeys.themeColors }, revalidate: false });
  if (
    cards.has("accounts") ||
    cards.has("integrationsHub") ||
    cards.has("models") ||
    cards.has("cloudModels") ||
    category.id === "cloud"
  )
    reads.push({ options: { queryKey: settingsKeys.accounts }, revalidate: false });
  if (cards.has("harnesses") || cards.has("models") || cards.has("chiefs"))
    reads.push({
      options: { queryKey: settingsKeys.harnesses },
      revalidate: false,
      ...(cards.has("chiefs") ? { paintWhileLoading: true } : {}),
    });
  if (cards.has("models") || cards.has("cloudModels") || cards.has("integrationsHub") || cards.has("chiefs"))
    reads.push({
      options: { queryKey: settingsKeys.models },
      revalidate: false,
      paintWhileLoading: true,
    });
  if (category.id === "cloud") {
    const cmuxAccount = store.getSnapshot().accounts?.cmux;
    const signedIn = Boolean(cmuxAccount && !cmuxAccount.buttons.some((button) => button.id === "cmux.signIn"));
    if (signedIn) {
      reads.push({ options: cloudBillingQuery(store), revalidate: true, paintWhileLoading: true });
      reads.push({ options: cloudPlanQuery(store), revalidate: true, paintWhileLoading: true });
      reads.push({ options: cloudMachinesQuery(store), revalidate: true, paintWhileLoading: true });
      reads.push({ options: cloudSnapshotsQuery(store), revalidate: true, paintWhileLoading: true });
    }
  }
  if (cards.has("agentHarnesses")) reads.push({ options: agentsQuery(store), revalidate: true });
  if (cards.has("sharedLinks")) reads.push({ options: sharesQuery(store), revalidate: true });
  if (cards.has("helperApps")) reads.push({ options: helperAppsQuery(store), revalidate: true });
  if (cards.has("archivedWorkspaces") || category.id === "general")
    reads.push({ options: archivedQuery(store), revalidate: true, paintWhileLoading: category.id === "general" });
  if (cards.has("customizeLibrary") || cards.has("customizeChecklist"))
    reads.push({ options: libraryQuery(store), revalidate: true });
  if (cards.has("looksGallery")) reads.push({ options: looksQuery(store), revalidate: true });
  if (cards.has("customizeProgress")) {
    // The checklist's connection steps read the Accounts and Models parts the store keeps.
    reads.push({ options: { queryKey: settingsKeys.accounts }, revalidate: false });
    reads.push({ options: { queryKey: settingsKeys.models }, revalidate: false });
    reads.push({ options: checklistQuery(store), revalidate: true });
  }
  // Customization Problems draws above the library, in its slot.
  if (cards.has("customizeLibrary")) reads.push({ options: doctorQuery(store), revalidate: true });
  if (cards.has("keys")) reads.push({ options: keysQuery(store), revalidate: true });
  if (cards.has("tailnet")) reads.push({ options: tailnetQuery(store), revalidate: true });
  if (cards.has("channels")) {
    const ring = store.getSnapshot().rows.get("updates.channel")?.value;
    reads.push({ options: channelsQuery(store, typeof ring === "string" ? ring : undefined), revalidate: true });
  }
  return reads;
}

const LEAD_WIDGET_CARD: Readonly<Partial<Record<Phase1LeadWidget, CategoryCard>>> = {
  updateHero: "appUpdate",
  textSize: "textSize",
};

/** Every lazy card module `section` renders (lead, trail, and embedded Phase 1 lead widgets). */
export function sectionCards(section: string): CategoryCard[] {
  const category = categoryById(section);
  const phase1 = PHASE1_CARDS[category.id];
  const cards: CategoryCard[] = phase1 ? [...phase1.lead, ...phase1.trail] : [...category.lead, ...category.trail];
  for (const spec of PHASE1_PAGES[category.id] ?? []) {
    const widgetCard = spec.leadWidget ? LEAD_WIDGET_CARD[spec.leadWidget] : undefined;
    if (widgetCard && !cards.includes(widgetCard)) cards.push(widgetCard);
  }
  return cards;
}

/**
 * Ensures `section`'s cards' code is loaded and every read it draws from is in the cache: cached data answers at once (a stale
 * one refreshes in the background), a missing one is read. Never rejects: a failed read shows as
 * its card's own empty state, never as a route error.
 */
export async function ensureSection(queryClient: QueryClient, store: SettingsStore, section: string): Promise<void> {
  const reads = sectionReads(store, section);
  const pending: Promise<unknown>[] = [loadCards(sectionCards(section))];
  for (let i = 0; i < reads.length; i += 1) {
    const { options, revalidate, paintWhileLoading } = reads[i]!;
    const read = queryClient.ensureQueryData({ ...options, revalidateIfStale: revalidate }).catch(() => undefined);
    if (!paintWhileLoading) pending.push(read);
  }
  await Promise.all(pending);
}
