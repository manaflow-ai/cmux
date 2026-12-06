import type { PrivacyPolicySection } from "./content";

// The "Analytics, crash reports, and IP addresses" section of the privacy
// policy (2026-12-05). English on every locale, like the cmux Cloud section;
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
// - iPhone and iPad: Packages/iOS/CmuxMobileAnalytics, CmuxMobileCrashReporting,
//   and web/app/api/analytics/events (the proxy does not forward the IP).
// Measured: PostHog project "Discard client IP data" was turned on at
// 2026-12-06T09:10Z (read back: anonymize_ips true); events ingested after it
// carry no $ip and still carry $geoip_country_code and city. Before that the
// IP was stored with each event. Sentry "Prevent storing of IP addresses" is
// off and Sentry derives country and city on every event. Daily totals:
// web/services/analytics/dailyRollup.ts (analytics_daily_rollups).
// Retention measured 2026-12-06 (section 7): PostHog billing /api/billing/
// gives product analytics retention of 7 years on our plan and the project
// sets no shorter window; Sentry /customers/manaflow/ gives errors 90 days,
// spans 30 days (downsampled 396 days), logs 30 days; Axiom /v2/datasets gives
// 30 days to 365 days per dataset, and no limit on some (cmux-cloud.ts).

export const analyticsPrivacySectionId = "analytics";

export const analyticsPrivacySection: PrivacyPolicySection = {
  heading: "Analytics, crash reports, and IP addresses",
  paragraphs: [
    "This section explains the usage and diagnostic data that cmux collects, including from people who are not signed in, who receives it, and how to turn it off. It covers the Site, the cmux apps for macOS, iPhone, and iPad, the cmux command-line tool, and the cmux browser preview for macOS, Windows, and Linux.",
  ],
  subsections: [
    {
      heading: "1. IP addresses",
      bullets: [
        "Every request that your browser or a cmux app sends to the Site or to our servers includes your IP address. Our hosting, network, and security providers use it to deliver the response, to limit abuse, and in request logs.",
        "PostHog, our product analytics provider, receives the IP address of the browser or Mac that sends an analytics event, uses it to estimate your country, region, and city, and then discards it: since December 6, 2026, PostHog does not store the IP address with the event. Events from before that date still have the IP address stored with them. We do not use IP addresses to find your exact location or to learn who you are.",
        "Sentry, our error monitoring provider, receives the IP address of the device that sends a crash or error report, uses it to estimate your country and city, and can keep it with the report. Our apps do not add your IP address or other personal details to reports themselves.",
        "The iPhone and iPad app sends analytics events through our own server, which does not pass your IP address on. PostHog sees our server's address instead.",
      ],
    },
    {
      heading: "2. What each part of cmux sends",
      bullets: [
        "The Site: page views, the links and buttons you click, and time on a page, sent to PostHog for every visitor, signed in or not. PostHog stores a random identifier in a cookie and in local storage to tell visits apart. After you sign in, these events are linked to your account identifier. The Site does not record your session.",
        "The cmux app for macOS: crash and error reports to Sentry, and usage events to PostHog (when the app is open and active, which features you use, when agent sessions start and end, and Cloud machine requests). These are on by default for everyone, signed in or not. Before sign-in, events use a random identifier for this installation; after sign-in, they are linked to your account identifier.",
        "The cmux command-line tool: crash and error reports to Sentry, under the same setting as the macOS app.",
        "cmux NEXT, our preview app: sends no analytics and no crash reports until you turn them on.",
        "The cmux browser preview: a random identifier for this installation, the app version, the operating system, and when the app starts and is active, sent to PostHog. This is on by default.",
        "The iPhone and iPad app: as described in \"Information collected through technology\" above. Analytics and crash reports are on by default.",
        "With analytics and crash reports off, the macOS app still checks for updates and reads its feature settings from our server. These requests send the app version and, like every request, your IP address. They use one identifier shared by all such installations, not one for you.",
        "None of these send the text you type in a terminal, terminal output, file contents, prompts, or agent replies. Before a crash report leaves your device, our apps remove your user name from file paths, and remove email addresses, passwords, and access tokens.",
      ],
    },
    {
      heading: "3. Who receives this data",
      paragraphs: [
        "PostHog, Inc. and Functional Software, Inc. (Sentry), both in the United States, process this data for us as our service providers (processors), under terms that let them use it only to provide their services to us. Our hosting, network, and security providers see IP addresses and request details as part of carrying the traffic. We do not give this data to advertisers or data brokers.",
      ],
    },
    {
      heading: "4. Why we collect it (legal bases)",
      paragraphs: [
        "In the European Economic Area, the United Kingdom, and Switzerland, we rely on our legitimate interests: to learn which parts of cmux people use so that we can improve them, to find and fix crashes and errors, and to keep the Service secure and prevent abuse. We limit the data to what these purposes need, we do not use it for advertising, and you can stop it at any time with the controls below. You can also object to this processing by contacting us.",
      ],
    },
    {
      heading: "5. Sale and sharing (California and other US states)",
      paragraphs: [
        "For these purposes we collect identifiers (IP address, random device and browser identifiers, and your account identifier after sign-in), internet or other electronic network activity (pages viewed and features used), device information, and approximate location derived from your IP address. We do not sell personal information, and we do not share it for cross-context behavioral advertising. We honor the Global Privacy Control signal: a browser that sends it, or a Do Not Track signal, gets no analytics on the Site. In the apps, use the settings below.",
      ],
    },
    {
      heading: "6. How to turn it off",
      bullets: [
        "The Site: use the switch at the end of this section, turn on Global Privacy Control or Do Not Track in your browser, or block tracking scripts. The switch applies to the browser where you use it.",
        "The macOS app: turn off Settings > App > Send anonymous telemetry, or set `app.sendAnonymousTelemetry` to `false` in your cmux settings file. This stops analytics and crash reports from the app and its command-line tool from the next launch. Administrators can set the `DisableTelemetry` managed setting.",
        "The command-line tool: it follows the macOS app's setting. Setting the `DO_NOT_TRACK` environment variable to `1` also stops its reports.",
        "cmux NEXT: Settings > Privacy and Security > Send Crash Reports and Analytics. It is off until you turn it on.",
        "The cmux browser preview: set `app.sendAnonymousTelemetry` to `false` in your cmux settings file, or set the `CMUX_TELEMETRY_ENABLE` environment variable to `0`.",
        "The iPhone and iPad app: turn off Settings > Share Analytics and Crash Reports. This takes effect at once.",
      ],
      afterBullets: [
        "Turning a control off stops new collection. To delete data we already collected, delete your account in the mobile app's account settings or contact [founders@cmux.com](mailto:founders@cmux.com).",
      ],
    },
    {
      heading: "7. How long we keep it",
      paragraphs: [
        "Analytics events, with the approximate location stored with them (and the IP address, for events from before December 6, 2026): we have set no time limit of our own. PostHog keeps them for up to 7 years, the retention period of our plan with them, unless we delete them earlier or you ask us to.",
        "Daily usage totals: every day we copy counts from PostHog into our own database: how many events and how many distinct users, by event, app version, operating system, and country. These totals contain no identifier, IP address, or other information about a person, so they are not personal data, and we keep them with no set time limit.",
        "Crash and error reports, and masked session replays from the iPhone and iPad app: up to 90 days at Sentry. Performance traces there: 30 days, and a sampled set for up to 13 months.",
        "Request logs: our hosting, network, and security providers keep their own request logs for their standard period. Copies that we send to our log provider are kept for 30 days to 1 year, depending on the log, and some logs have no set time limit there and are kept until we delete them (see \"Retention and deletion\" in the cmux Cloud section).",
      ],
    },
  ],
};
