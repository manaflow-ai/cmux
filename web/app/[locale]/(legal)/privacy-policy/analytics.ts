import type { PrivacyPolicySection } from "./content";

// Section 6 of the privacy policy, "Analytics, crash reports, and IP
// addresses" (2026-12-06). English on every locale, like the cmux Cloud section;
// translations follow. Every sentence describes the code on the day of
// publication. Change it with the code it describes:
// - Site: web/app/lib/posthog-client.ts (PostHog off after a refusal, Global
//   Privacy Control or Do Not Track; no session recording) and
//   ./analytics-choice.tsx (the switch on this page).
// - macOS app: Sources/PostHogAnalytics.swift, Sources/AppDelegate.swift
//   (Sentry and PostHog start only while `app.sendAnonymousTelemetry` is on),
//   Sources/FeatureFlags.swift (opted-out launches use one shared id).
// - cmux CLI: CLI/CLISocketSentryTelemetry.swift and CLITelemetryConsent.
// - cmux NEXT (feat-cmux-next): docs/privacy.md, off until turned on.
// - cmux browser preview: manaflow-ai/cmux-browser
//   overlay/chrome/browser/cmux_term/cmux_telemetry.cc (on unless cmux.json or
//   CMUX_TELEMETRY_ENABLE=0 turns it off).
// - iPhone and iPad (current App Store & TestFlight app, com.cmux.app, #75213):
//   diagnostic and usage records sent through our server to Axiom, plus crash,
//   hang, and OOM reports to Sentry (always on for cmux team accounts and
//   TestFlight, opt-in via Share diagnostics on App Store; no PostHog or replays).
// - iPhone and iPad (cmux BETA earlier TestFlight app):
//   Packages/iOS/CmuxMobileAnalytics, CmuxMobileCrashReporting, and
//   web/app/api/analytics/events (the proxy does not forward the IP).
// Measured: PostHog project "Discard client IP data" was turned on at
// 2026-12-06T09:10Z (read back: anonymize_ips true); events ingested after it
// carry no $ip and still carry $geoip_country_code and city. Before that the
// IP was stored with each event. Sentry "Prevent storing of IP addresses" is
// off and Sentry derives country and city on every event. Daily totals:
// web/services/analytics/dailyRollup.ts (analytics_daily_rollups).
// Retention measured 2026-12-06 (policy section 8 in ./policy.ts): PostHog billing /api/billing/
// gives product analytics retention of 7 years on our plan and the project
// sets no shorter window; Sentry /customers/manaflow/ gives errors 90 days,
// spans 30 days (downsampled 396 days), logs 30 days; Axiom /v2/datasets gives
// 30 days to 365 days per dataset, and no limit on some (cmux-cloud.ts).

export const analyticsPrivacySectionId = "analytics";

const providerList = "[list of our service providers](https://cmux.com/cmux-cloud/subprocessors)";

export const analyticsPrivacySection: PrivacyPolicySection = {
  heading: "6. Analytics, crash reports, and IP addresses",
  paragraphs: [
    "This section explains the usage and diagnostic information that cmux collects, including from people who are not signed in, and how to turn it off. We use it only to fix and improve the Service and to keep it secure (sections 3 and 4).",
  ],
  subsections: [
    {
      heading: "IP addresses",
      bullets: [
        "Every request that your browser or an App sends to the Site or to our servers includes your IP address. Our hosting, network, and security providers use it to deliver the response, to limit abuse, and in request logs.",
        "Our product analytics provider receives the IP address of the browser or device that sends an analytics event, uses it to estimate your country, region, and city, and then discards it. Since December 6, 2026, it does not store the IP address with the event; events from before that date still include it.",
        "Our error monitoring provider receives the IP address of the device that sends a crash or error report, uses it to estimate your country and city, and can keep it with the report. Our Apps do not add your IP address or other personal details to reports themselves.",
        "The iPhone and iPad App sends diagnostic uploads through our own server, which uses the IP address only to limit abuse and does not store it with the records. The cmux BETA iPhone and iPad App sends analytics events through our server, which does not pass your IP address on.",
        "We do not use IP addresses to find your exact location or to learn who you are.",
      ],
    },
    {
      heading: "What each part of cmux sends",
      bullets: [
        "The Site: page views, the links and buttons that you click, and time on a page, for every visitor, signed in or not. A random identifier in a cookie and in local storage tells visits apart (section 7). After you sign in, these events are linked to your account identifier. The Site does not record your session.",
        "The cmux App for macOS: crash and error reports, and usage events (when the App is open and active, which features you use, when agent sessions start and end, and Cloud machine requests). These are on by default for everyone, signed in or not. Before sign-in, events use a random identifier for this installation; after sign-in, they are linked to your account identifier.",
        "The cmux command-line tool: crash and error reports, under the same setting as the macOS App.",
        "cmux NEXT, our preview App: no analytics, crash reports, or hang reports until you turn them on.",
        "The cmux browser preview: a random identifier for this installation, the App version, the operating system, and when the App starts and is active. This is on by default.",
        "The current cmux App for iPhone and iPad (App Store and TestFlight): diagnostic and usage records sent through our server to our telemetry store, containing only numbers, flags, and short fixed codes (never free text): connection uptime and link events (network type, route, transport, VPN/Low Data/relay flags, outcomes, latency, and error codes); performance histograms, streaming and transfer quality (freezes, dropped frames, bitrate, queue sizes, bytes transferred, timeouts), memory, thermal and low-power state, launch time, and free storage space (TestFlight only); feature-usage time and counts and launch sign-in/paired-Mac counts; and stability exit reasons and daily iOS MetricKit summaries. Each record carries the app version and build, device model, iOS version, a random per-install diagnostic code (kept until you delete the app), a random launch identifier, and the approximate data-center region; because the diagnostic code persists until uninstall, we treat these records as personal information linked to the installation. When signed in, uploads send your sign-in token so our server can verify the request and check whether the account belongs to the cmux team; non-team records store no account identifier, name, or email. The same app sends crash, app-hang, and out-of-memory reports (stack traces, app state, device model, iOS version, app release, hang durations, and recent fixed-code connection steps) to our error monitoring provider, with user, message, extra data, and request details stripped before upload and no screenshots, view hierarchy, network breadcrumbs, traces, logs, or session replays. Diagnostics are always on for cmux team accounts (which include the account identifier) and TestFlight builds, and off in App Store builds unless you turn on Share diagnostics. Copy Logs copies the last hour of app logs and the connectivity journal to your clipboard locally until you choose to share it. This app does not send product-analytics events or record session replays.",
        "The cmux BETA App for iPhone and iPad (an earlier TestFlight app): launch and session events, sign-in status, pairing attempts and results, connection recovery, workspace opens, counts of the bytes and lines of terminal input, and notification results, with crash and error reports. Before sign-in, events use a random identifier for this installation; after sign-in, our server adds your account identifier. These are on by default.",
        "Masked session replays (cmux BETA App for iPhone and iPad): for a small sample of sessions and for the moments before an error, a low-resolution recording of the App's own screens that shows their layout. All text, images, and web content are masked, and terminal, browser, streamed-screen, and camera views are always blocked out, on your device before upload, so their content never leaves your device.",
        "Payments: when you buy or change a plan, we record checkout, subscription, and invoice events with the plan, status, amount, currency, and the payment processor's identifiers, linked to your account.",
        "cmux Cloud model routes: we record model usage only as token counts, the model and provider category needed for pricing, a cost estimate, and a pseudonymous team identifier; not prompts, model output, names, or email addresses.",
        "With analytics and crash reports off, the macOS App still checks for updates and reads its feature settings from our server. These requests send the App version and, like every request, your IP address. They use one identifier shared by all such installations, not one for you.",
        "None of these send the text that you type in a terminal, terminal output, file contents, photos, speech transcripts, prompts, or agent replies. Before a crash report leaves your device, our Apps remove your user name from file paths, and remove email addresses, passwords, and access tokens.",
        `Our product analytics provider and our error monitoring provider are in the United States and process this information for us as our service providers. The ${providerList} names them.`,
      ],
    },
    {
      heading: "How to turn it off",
      bullets: [
        "The Site: use the switch at the end of this section, turn on Global Privacy Control or Do Not Track in your browser, or block cookies or tracking scripts. The switch applies to the browser where you use it. The Site also sends no analytics from a browser that chose \"No thanks\" in the analytics notice that the Site showed from November 24, 2026.",
        "The macOS App: turn off Settings > App > Send anonymous telemetry, or set `app.sendAnonymousTelemetry` to `false` in your cmux settings file. This stops analytics and crash reports from the App and its command-line tool from the next launch. Administrators can set the `DisableTelemetry` managed setting.",
        "The command-line tool: it follows the macOS App's setting. Setting the `DO_NOT_TRACK` environment variable to `1` also stops its reports.",
        "cmux NEXT: Settings > Privacy and Security > Send Crash Reports and Analytics. It is off until you turn it on.",
        "The cmux browser preview: set `app.sendAnonymousTelemetry` to `false` in your cmux settings file, or set the `CMUX_TELEMETRY_ENABLE` environment variable to `0`.",
        "The current cmux App for iPhone and iPad: in App Store builds, diagnostics are off until you turn on Settings > About > Help > Diagnostics > Share diagnostics. Turning it off stops collection and crash reporting and deletes unsent records (an earlier crash report already written to your device is not deleted, and is not sent while off). Diagnostics stay on for cmux team accounts and TestFlight builds.",
        "The cmux BETA App for iPhone and iPad: turn off Settings > Share Analytics and Crash Reports. This takes effect at once: it stops analytics, crash reports, and session replays, and deletes replay data that is waiting on the device.",
      ],
      afterBullets: [
        "Turning a control off stops new collection. Section 8 says how long we keep what we already collected, and section 9 how to ask us to delete it.",
      ],
    },
  ],
};
