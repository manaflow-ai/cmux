"use client";

import posthog from "posthog-js";

/** The site's public PostHog project key (it is in every page's bundle). */
export const POSTHOG_PROJECT_KEY = "phc_opOVu7oFzR9wD3I6ZahFGOV2h3mqGpl5EHyQvmHciDP";
/** The first-party PostHog proxy. */
export const POSTHOG_API_HOST = "https://r.cmux.com";

// From 2026-11-24 until this notice was removed, the Site asked before running
// analytics and stored the answer under this key. PostHog runs for every
// visitor, except in a browser that answered "No thanks" then: that refusal
// stays honored, so PostHog is never initialized there (no request, no
// storage, no identity lookup).
const EARLIER_REFUSAL_KEY = "cmux.analytics-consent";

function readEarlierRefusal(): boolean {
  if (typeof window === "undefined") return false;
  try {
    return window.localStorage.getItem(EARLIER_REFUSAL_KEY) === "denied";
  } catch {
    return false;
  }
}

/** This browser refused analytics in the earlier notice: PostHog stays off. */
export const analyticsRefusedEarlier = readEarlierRefusal();

type PrivacySignalSource = {
  readonly globalPrivacyControl?: unknown;
  readonly doNotTrack?: unknown;
  readonly msDoNotTrack?: unknown;
} | null | undefined;

/**
 * The browser asks not to be tracked: Global Privacy Control, or Do Not Track
 * in any of the places browsers have put it. The privacy policy promises that
 * such a browser gets no website analytics.
 */
export function browserSendsPrivacySignal(
  navigatorLike: PrivacySignalSource,
  windowLike: PrivacySignalSource,
): boolean {
  if (navigatorLike?.globalPrivacyControl === true) return true;
  return [navigatorLike?.doNotTrack, navigatorLike?.msDoNotTrack, windowLike?.doNotTrack]
    .some((value) => value === "1" || value === "yes");
}

function readPrivacySignal(): boolean {
  if (typeof window === "undefined") return false;
  try {
    const navigatorLike = typeof navigator === "undefined" ? undefined : navigator;
    return browserSendsPrivacySignal(
      navigatorLike as PrivacySignalSource,
      window as unknown as PrivacySignalSource,
    );
  } catch {
    return false;
  }
}

/**
 * Website analytics are off in this browser: an earlier refusal, or a Global
 * Privacy Control or Do Not Track signal. PostHog is never initialized then
 * (no request, no storage, no identity lookup).
 */
export const analyticsDisabled = analyticsRefusedEarlier || readPrivacySignal();

if (typeof window !== "undefined" && !analyticsDisabled) {
  posthog.init(POSTHOG_PROJECT_KEY, {
    api_host: POSTHOG_API_HOST,
    ui_host: "https://us.posthog.com",
    person_profiles: "identified_only",
    capture_pageview: false,
    capture_pageleave: true,
    advanced_disable_feature_flags: true,
    // The default target inserts before the first `body > script`, which is a
    // React-owned JSON-LD tag in the locale layout. When this module loads
    // before hydration, that insertion fails hydration for the whole page.
    external_scripts_inject_target: "head",
    // The route tracker opens this gate only after resolving the current
    // server-authenticated identity.
    before_send: () => null,
  });
}

let openAnalyticsGate: () => void = () => {};
const analyticsGate = new Promise<void>((resolve) => {
  openAnalyticsGate = resolve;
});

/**
 * Resolves once the route tracker buffers captures instead of the initial
 * `before_send` dropping them. Captures sent before this are discarded. It
 * never resolves in a browser where analytics are disabled.
 */
export function whenAnalyticsCaptureBuffered(): Promise<void> {
  return analyticsGate;
}

/** Called by the route tracker after it installs its capture buffer. */
export function markAnalyticsCaptureBuffered() {
  openAnalyticsGate();
}

export { posthog };
