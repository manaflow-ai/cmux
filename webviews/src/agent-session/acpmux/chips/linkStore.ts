// What the host says about a reply's paths and links (`link.inspect`, decision D4): where each
// path is (inside the session's folders, outside, on the deny list, missing) and the favicon and
// title cmux already has for each URL. Requests from one render are batched into one call; the
// answers are kept for the page's life, except a site the host had nothing (or no icon) for: cmux
// learns a site's icon and title when a tab opens it, so such a link is asked again on its hover or
// focus (``askSiteAgain``) and on a render past ``SITE_RETRY_MS``, and a newer answer never takes away
// what an older one gave. Before, the first miss stayed for the page's life: a link written before
// its tab loaded kept the globe and no title, and the card said nothing (Leo, 2026-11-22: "if the
// previews dont show up, what's the point? likewise, why do the favicons keep turning into globes
// after stuff?"). The host never fetches anything for this.
import { utf8ExceedsBytes } from "../../../ui/utf8";
import { useMemo, useSyncExternalStore } from "react";
import { callChipHost } from "./host";
import { useTranscriptReadOnly } from "../conversation/readOnly";

export type PathPlace = "root" | "outside" | "denied" | "missing";
export type PathInfo = { place: PathPlace; folder: boolean };
export type SiteInfo = { icon?: string; title?: string };
export type ReplyPolicy = {
  outsideRoots: "confirm" | "text" | "open";
  supportsFileLine?: boolean;
  remoteImages: "click" | "never" | "always";
  /// Sites whose web images load without a click under `click` (the host's declared list,
  /// `AgentPaneSafeFetch.clickFreeImageHosts`); an older host names none.
  clickFreeImageHosts: readonly string[];
  /// Address prefixes whose web video and audio load without a click under `click`
  /// (`AgentPaneSafeFetch.clickFreeMediaSources`: a PR's media, a GitHub user attachment); the host
  /// checks each load again. An older host names none, and every web video waits for Load.
  clickFreeMediaSources?: readonly string[];
};

type Inspect = {
  paths?: Record<string, PathInfo>;
  sites?: Record<string, SiteInfo>;
  policy?: Partial<ReplyPolicy>;
};

const MAX_BATCH = 64;
const MAX_KEPT = 2000;
/// The host's limits for one `link.inspect` entry, in UTF-8 bytes (AgentPaneReplyRequest.swift
/// `maximumURL`, AgentPaneReplyPaths.swift `maximumLength`). It refuses the whole call when any
/// entry is past them, empty or holds a NUL, so such an entry is answered here, as one the host
/// has nothing for, and never sent: one oversized link would leave every other one unanswered.
const MAX_URL_BYTES = 2048;
const MAX_PATH_BYTES = 4096;
const sendable = (value: string, limit: number) =>
  value.length > 0 && !value.includes("\u0000") && !utf8ExceedsBytes(value, limit);

const paths = new Map<string, PathInfo | null>();
const sites = new Map<string, SiteInfo | null>();
/// When each site was last sent to the host (page clock, ms).
const siteAskedAt = new Map<string, number>();
/// A site with no icon is asked again on a render at most this often; a hover or focus asks sooner.
export const SITE_RETRY_MS = 30_000;
/// The least gap between two asks for one site, whatever asks.
const SITE_HOVER_RETRY_MS = 2_000;
const clock = () => (typeof performance !== "undefined" ? performance.now() : Date.now());
/// Paths sent to the host and not answered yet.
const asking = new Set<string>();
let policy: ReplyPolicy = { outsideRoots: "confirm", remoteImages: "click", clickFreeImageHosts: [] };
let queuedPaths: string[] = [];
let queuedUrls: string[] = [];
const queuedUrlSet = new Set<string>();
let scheduled = false;
let inFlight = false;
/// The policy is asked once, with the first chip or image (an empty inspect when there is none).
let policyAsked = false;
let notificationScheduled = false;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const EMPTY_STRING_SET: ReadonlySet<string> = new Set();

function flushNotifications() {
  notificationScheduled = false;
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

function changed() {
  if (!listeners.size || notificationScheduled) return;
  notificationScheduled = true;
  queueMicrotask(flushNotifications);
}

function scheduleFlush() {
  if (scheduled) return;
  scheduled = true;
  queueMicrotask(flush);
}

function flush() {
  scheduled = false;
  if (inFlight) return;
  const first = !policyAsked;
  if (!first && !queuedPaths.length && !queuedUrls.length) return;
  policyAsked = true;
  const batchPaths = queuedPaths.splice(0, MAX_BATCH);
  const batchUrls = queuedUrls.splice(0, MAX_BATCH);
  for (const url of batchUrls) queuedUrlSet.delete(url);
  inFlight = true;
  void callChipHost("link.inspect", { paths: batchPaths, urls: batchUrls })
    .then((reply) => {
      const value = (reply ?? {}) as Inspect;
      for (const path of batchPaths) {
        paths.set(path, value.paths?.[path] ?? null);
        asking.delete(path);
      }
      for (let i = 0; i < batchUrls.length; i += 1) {
        const url = batchUrls[i]!;
        const answer = value.sites?.[url];
        const kept = sites.get(url);
        // A newer answer never takes away an icon or title an older one gave.
        if (!answer) {
          if (!kept) sites.set(url, null);
        } else if (!kept) {
          sites.set(url, answer);
        } else {
          const nextIcon = answer.icon !== undefined ? answer.icon : kept.icon;
          const nextTitle = answer.title !== undefined ? answer.title : kept.title;
          if (nextIcon !== kept.icon || nextTitle !== kept.title) {
            const merged: SiteInfo = {};
            if (nextIcon !== undefined) merged.icon = nextIcon;
            if (nextTitle !== undefined) merged.title = nextTitle;
            sites.set(url, merged);
          }
        }
      }
      if (value.policy) policy = { ...policy, ...value.policy };
    })
    .finally(() => {
      inFlight = false;
      changed();
      if (queuedPaths.length || queuedUrls.length) {
        scheduleFlush();
      }
    });
}

function ask(path?: string, url?: string) {
  if (paths.size + sites.size > MAX_KEPT) {
    paths.clear();
    asking.clear();
    sites.clear();
    siteAskedAt.clear();
    // Hooks that read a forgotten key re-render and ask for it again.
    changed();
  }
  if (path !== undefined && !paths.has(path)) {
    paths.set(path, null);
    if (sendable(path, MAX_PATH_BYTES)) {
      asking.add(path);
      queuedPaths.push(path);
    }
  }
  if (url !== undefined && !sites.has(url)) {
    sites.set(url, null);
    queueSite(url);
  } else if (url !== undefined) {
    retrySite(url, SITE_RETRY_MS);
  }
  if (!scheduled && (!policyAsked || queuedPaths.length || queuedUrls.length)) {
    scheduleFlush();
  }
}

function queueSite(url: string) {
  if (!sendable(url, MAX_URL_BYTES) || queuedUrlSet.has(url)) return;
  siteAskedAt.set(url, clock());
  queuedUrlSet.add(url);
  queuedUrls.push(url);
}

/// Queues `url` again when the host had no icon for it and its last ask is older than `after`.
function retrySite(url: string, after: number) {
  if (sites.get(url)?.icon) return;
  const asked = siteAskedAt.get(url);
  if (asked !== undefined && clock() - asked < after) return;
  queueSite(url);
}

/// A link's hover or focus: a site the host had no icon for is asked again (a tab may have opened
/// it since), at most every ``SITE_HOVER_RETRY_MS``.
export function askSiteAgain(url: string | undefined): void {
  if (!url || !sites.has(url)) return;
  retrySite(url, SITE_HOVER_RETRY_MS);
  if (!scheduled && queuedUrls.length) scheduleFlush();
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

const getPolicy = (): ReplyPolicy => policy;

/// Each hook reads the store through its snapshots, never beside them: the React Compiler caches a
/// plain read of these maps by its arguments, so a host answer that only notified the listeners never
/// reached the image (a local image stayed its alt text).
const useStore = <T>(read: () => T): T => useSyncExternalStore(subscribe, read, read);

/// The host's answer for `path` (undefined while it is asked, or when the host had none), whether
/// the host has answered, and the policy.
export function usePathInfo(path: string): { info: PathInfo | undefined; answered: boolean; policy: ReplyPolicy } {
  // Read only (a guest), the owner's host is never asked; the path stays unanswered.
  const readOnly = useTranscriptReadOnly();
  if (!readOnly) ask(path);
  const info = useStore(() => paths.get(path) ?? undefined);
  const answered = useStore(() => !readOnly && !asking.has(path));
  return { info, answered, policy: useStore(getPolicy) };
}

/// Which of `list` the host says are gone (a file the agent made, then deleted): asked as a path chip
/// asks (one batched `link.inspect`), and the same set while the answer is the same.
export function useMissingPaths(list: readonly string[]): ReadonlySet<string> {
  const readOnly = useTranscriptReadOnly();
  if (!readOnly) {
    for (let i = 0; i < list.length; i += 1) ask(list[i]!);
  }
  const key = useStore(() => {
    let out = "";
    for (let i = 0; i < list.length; i += 1) {
      const path = list[i]!;
      if (paths.get(path)?.place === "missing") {
        out = out.length === 0 ? path : `${out}\u0000${path}`;
      }
    }
    return out;
  });
  return useMemo(() => (key ? new Set(key.split("\u0000")) : EMPTY_STRING_SET), [key]);
}

/// What cmux already has for `url` (nothing while it is asked, or when it has nothing).
export function useSiteInfo(url: string | undefined): SiteInfo | undefined {
  const readOnly = useTranscriptReadOnly();
  if (url && !readOnly) ask(undefined, url);
  return useStore(() => (url ? (sites.get(url) ?? undefined) : undefined));
}

/// `agentPane.images.remote` and `agentPane.links.outsideRoots` as the host last said.
export function useReplyPolicy(): ReplyPolicy {
  const readOnly = useTranscriptReadOnly();
  if (!readOnly) ask();
  return useStore(getPolicy);
}

/// Tests start from nothing.
export function resetLinkStore(): void {
  paths.clear();
  asking.clear();
  sites.clear();
  siteAskedAt.clear();
  queuedPaths = [];
  queuedUrls = [];
  queuedUrlSet.clear();
  scheduled = false;
  policy = { outsideRoots: "confirm", remoteImages: "click", clickFreeImageHosts: [] };
  policyAsked = false;
  changed();
}

/** Gallery host fixtures can prime the same cache the native inspect call would fill. */
export function seedLinkStore(seed: {
  paths?: Record<string, PathInfo>;
  sites?: Record<string, SiteInfo>;
  policy?: Partial<ReplyPolicy>;
}): void {
  if (seed.paths) {
    for (const path in seed.paths) {
      if (Object.hasOwn(seed.paths, path)) paths.set(path, seed.paths[path]!);
    }
  }
  if (seed.sites) {
    for (const url in seed.sites) {
      if (Object.hasOwn(seed.sites, url)) sites.set(url, seed.sites[url]!);
    }
  }
  if (seed.policy) policy = { ...policy, ...seed.policy };
  policyAsked = true;
  changed();
}
