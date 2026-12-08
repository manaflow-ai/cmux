import type { PrivacyPolicySection } from "./content";

// The privacy policy, sections 1 to 16 (2026-12-06). Section 6 is in
// ./analytics.ts and section 17 (cmux Cloud) in ./cmux-cloud.ts.
// English on every locale; translations follow once the English text is final.
// Every sentence describes the product on the day of publication. Sources:
// - Company and address: web/app/lib/site-identity.ts (companyContact).
// - Cookies: dashboard sign-in cookies (stack-access, stack-refresh-*), the
//   NEXT_LOCALE language cookie, and the analytics cookie and local storage
//   (web/app/lib/posthog-client.ts). No advertising pixels on the Site.
// - Retention, measured 2026-12-06: analytics provider plan 7 years, no
//   project limit; error monitoring: errors and replays 90 days, traces 30 days
//   and a sampled set 396 days; log provider datasets 30, 95, or 365 days, some
//   with no limit; hang reports 90 days (web/services/hangReports/retention.ts);
//   daily totals: web/services/analytics/dailyRollup.ts.
// - Waitlist and contact forms: web/app/api/waitlist, web/app/api/support,
//   web/app/api/enterprise (no email or name to the analytics provider).
// - Feedback: web/app/api/feedback (cli_feedback_reports and the tracker).
// Product names stay generic for vendors (CLAUDE.md product rule); the
// provider list page names them.

export type PolicyPart = {
  readonly id: string;
  readonly section: PrivacyPolicySection;
};

const contact = "[founders@cmux.com](mailto:founders@cmux.com)";
const providerList = "[list of our service providers](https://cmux.com/cmux-cloud/subprocessors)";

export const privacyAtAGlance: PrivacyPolicySection = {
  heading: "Privacy at a glance",
  bullets: [
    "We do not sell your personal information, and we do not use it for advertising.",
    "Analytics and crash reports never include what you type in a terminal, terminal output, file contents, prompts, or agent replies.",
    "Our analytics provider uses your IP address to estimate your country, region, and city, and then discards it.",
    "You can turn analytics and crash reports off in each cmux app and on this page. cmux NEXT sends none until you turn them on.",
    `You can ask us for a copy of your data, or ask us to correct or delete it, at ${contact}. You can delete your account in the cmux app for iPhone and iPad.`,
    "In cmux Cloud, the content that your team puts in or creates is your team's. Section 17 explains how we handle it.",
  ],
};

export const policyPartsBeforeAnalytics: readonly PolicyPart[] = [
  {
    id: "who-we-are",
    section: {
      heading: "1. Who we are and what this policy covers",
      paragraphs: [
        "Manaflow, Inc. (\"Manaflow\", \"we\", \"us\", or \"our\"), 18428 Vantage Pointe Dr, Rowland Heights, CA 91748-5142, United States, makes cmux. We are the controller of the personal information that this policy describes, except for content that we process for a team in cmux Cloud (section 17).",
        "This policy applies to our website at [cmux.com](https://cmux.com) and its dashboard (the \"Site\"); to the cmux apps for macOS, iPhone, and iPad, the cmux command-line tool, cmux NEXT, and the cmux browser preview for macOS, Windows, and Linux (the \"Apps\"); and to cmux Cloud. Together, these are the \"Service\".",
        "\"Personal information\" means information that identifies you or that can reasonably be linked to you or your device, such as your email address, an account or device identifier, or an IP address.",
        "Our [Terms of Service](https://cmux.com/terms-of-service) also apply when you use the Service. This policy is a notice. It does not ask for your consent unless it says so.",
      ],
    },
  },
  {
    id: "information-we-collect",
    section: {
      heading: "2. Information we collect",
      subsections: [
        {
          heading: "Information you give us",
          bullets: [
            "Account information. When you sign in, we receive your email address and an account identifier from your sign-in provider (Apple, Google, or GitHub) or from our email-code sign-in.",
            "Messages to us. When you email us, use the contact page or the Enterprise contact form, or send feedback from an App or with `cmux feedback`, we receive what you include, such as your name, email address, company, role, phone number, country, and message. Feedback sent with `cmux feedback` also includes the cmux version, your operating system and processor type, and the coding agent that sent it, if any.",
            "Waitlists. When you join the waitlist for a platform, we receive your email address and the platforms you choose.",
            "Payments. When you buy a plan on the Site, our payment processor collects your payment details. We receive your plan, subscription status, amounts and currency, and the processor's customer, subscription, and invoice identifiers, but not your full card number. When you subscribe in the iPhone and iPad App, Apple handles the payment and tells us your subscription status.",
            "Content that you send through the Service. When you view a workspace, send terminal input, attach photos, use speech transcription, or receive terminal notifications on your iPhone or iPad, that content passes between your devices and our service as needed to provide the feature.",
          ],
        },
        {
          heading: "Information we collect automatically",
          bullets: [
            "Usage and diagnostic information: analytics events, crash and error reports, and performance information, as section 6 describes.",
            "Device and connection information: operating-system and app versions, the device type, and, with every request that a browser or App sends to us, its IP address.",
            "Device pairing information: device, account, and pairing information needed to connect your signed-in devices.",
            "Notification tokens: an Apple Push Notification service device token, only after you turn on notifications on your iPhone or iPad.",
            "Update checks: the macOS App checks for updates and sends its version and your operating-system version to our update server. The iPhone and iPad App is updated through the App Store.",
            "Cookies and similar technologies, as section 7 describes.",
          ],
        },
        {
          heading: "Connections between your devices",
          paragraphs: [
            "cmux connects your iPhone or iPad to your Mac with Iroh, an encrypted device-to-device network. Our account service processes your Iroh EndpointID, device and app-instance identifiers, signed reachability records, relay selection, custom-relay address information, connection times, and credential-expiry information. Custom-relay secrets stay in secure storage on your device and are not sent to us.",
            "A relay can see the source and destination IP addresses, EndpointIDs, connection times, and traffic volume, but it cannot decrypt cmux session content. A direct connection between your devices shows each device's network address to the other device. If you set up a relay that another provider operates, that provider's privacy policy also applies.",
          ],
        },
        {
          heading: "Device permissions",
          paragraphs: [
            "The iPhone and iPad App uses the camera only to scan cmux pairing QR codes, the microphone and speech recognition only when you choose voice transcription, and your photo library only for the photos that you choose to attach. Your device asks for each permission, and you can withdraw it in your device settings.",
          ],
        },
        {
          heading: "Information from other sources",
          paragraphs: [
            "We receive information from your sign-in provider when you sign in, from Apple when you subscribe in the iPhone and iPad App, and from our payment processor when you buy a plan on the Site.",
          ],
        },
      ],
    },
  },
  {
    id: "how-we-use-information",
    section: {
      heading: "3. How we use information",
      bullets: [
        "To provide the Service: to create and secure your account, sign you in, pair and connect your devices, deliver notifications, transcribe speech when you ask, and process payments.",
        "To keep the Service secure: to detect and prevent abuse, fraud, and attacks, and to enforce our Terms.",
        "To fix and improve the Service: to find and fix crashes and errors, and to learn which features people use so that we can improve them.",
        "To communicate with you: to answer your messages and requests, to tell you when a platform that you joined a waitlist for is available, and to send messages about your account, payments, and the Service.",
        "To meet legal duties: to keep tax and accounting records and to respond to lawful requests.",
      ],
      afterBullets: [
        "We do not use personal information for advertising. We do not make decisions about you that are based only on automated processing and that have a legal or similarly significant effect on you.",
      ],
    },
  },
  {
    id: "legal-bases",
    section: {
      heading: "4. Legal bases (European Economic Area, United Kingdom, and Switzerland)",
      paragraphs: [
        "Where the law of the European Economic Area, the United Kingdom, or Switzerland applies, we rely on these legal bases:",
      ],
      bullets: [
        "Contract: to provide the Service that you ask for, including your account, sign-in, device pairing and connections, notifications, and payments.",
        "Legitimate interests: to keep the Service secure, to find and fix errors, to learn how the Service is used so that we can improve it, to check for updates, and to answer your messages and waitlist requests. We limit the information to what these purposes need, and you can object at any time (section 9).",
        "Legal obligations: for tax and accounting records and for lawful requests from authorities.",
        "Consent: for access to your camera, microphone, photos, and notifications, which your device asks you for. You can withdraw consent at any time in your device settings.",
      ],
    },
  },
  {
    id: "how-we-share-information",
    section: {
      heading: "5. How we share information",
      bullets: [
        `Service providers. Companies that run parts of the Service for us: hosting, network and security, database, sign-in, payment, email delivery, product analytics, error monitoring, logging, and team chat for our own staff. They may use the information only to provide their services to us. The ${providerList} names them.`,
        "Sign-in and platform providers. When you sign in with Apple, Google, or GitHub, or use Apple's notification, speech-recognition, or App Store services, those companies process the information that they need under their own privacy policies.",
        "Legal reasons. When we believe in good faith that the law requires it, or that it is necessary to protect the rights, safety, or security of our users, the public, or Manaflow.",
        "Business transfers. If Manaflow is part of a merger, acquisition, financing, or sale of assets, personal information can transfer as part of that transaction, and this policy continues to apply to it.",
        "With your consent or at your direction.",
      ],
      afterBullets: [
        "We do not sell personal information, we do not share it for cross-context behavioral advertising, and we do not give it to advertisers or data brokers.",
      ],
    },
  },
];

export const policyPartsAfterAnalytics: readonly PolicyPart[] = [
  {
    id: "cookies",
    section: {
      heading: "7. Cookies and similar technologies",
      bullets: [
        "Necessary: the Site uses cookies to keep you signed in to the dashboard and to remember your language. The Site does not work correctly without them.",
        "Analytics: our product analytics provider stores a random identifier in a cookie and in local storage to tell visits apart (section 6). You can turn this off with the switch in section 6, with Global Privacy Control or Do Not Track, or by blocking cookies in your browser.",
        "We do not use advertising cookies, and we do not let advertising networks place cookies or tracking pixels on the Site.",
      ],
    },
  },
  {
    id: "retention",
    section: {
      heading: "8. How long we keep information",
      bullets: [
        "Account information: while your account is active. When your account deletion finishes, we delete it or make it anonymous, except where security, legal, tax, billing, or fraud-prevention duties require us to keep it.",
        "Device and pairing information: until you unpair the device, sign out and delete local data, or delete your account, or until we remove stale pairing information. Notification tokens: only while notifications are on; we remove a token when you turn notifications off, sign out, or delete your account, or when Apple reports that the token is no longer valid.",
        "Analytics events, with the approximate location stored with them: we have set no time limit of our own. Our analytics provider keeps them for up to 7 years, the retention period of our plan, unless we delete them earlier or you ask us to. Events from before December 6, 2026 also include the IP address of the device that sent them.",
        "Daily usage totals: we copy daily counts from our analytics provider into our own database: how many events and how many distinct users, by event, app version, operating system, and country. They contain no identifier, IP address, or other information about a person, and we keep them with no set time limit.",
        "Crash and error reports, and masked session replays from the cmux BETA App for iPhone and iPad: up to 90 days. Performance traces: 30 days, and a sampled set for up to 13 months.",
        `iPhone and iPad diagnostic and usage records: kept only as long as needed to monitor and improve reliability and performance. Contact ${contact} with your diagnostic code (shown in Settings > About > Help > Diagnostics) to ask about or delete records tied to your installation.`,
        "Hang reports that you choose to send from cmux NEXT: 90 days.",
        "Logs: request, error, and trace logs at our log provider are kept for 30 days to 1 year, depending on the log; some logs have no set time limit and are kept until we delete them. Our hosting, network, and security providers keep their own request logs for their standard period.",
        "Messages, feedback, and waitlist sign-ups: as long as we need them to answer you, to improve cmux, or to tell you when a platform is available. We have set no fixed time limit; you can ask us to delete them.",
        "Payment records: for as long as tax, accounting, and other legal duties require.",
      ],
      afterBullets: [
        "Section 17 gives the retention periods for cmux Cloud. Some deletions at our providers finish later than ours.",
      ],
    },
  },
  {
    id: "your-rights",
    section: {
      heading: "9. Your rights and choices",
      paragraphs: [
        `Depending on where you live, the law can give you the right to access your personal information, to receive a copy that you can move to another service, to have it corrected or deleted, to restrict how we process it, and to object to processing that we base on our legitimate interests. Where we rely on your consent, you can withdraw it at any time. To use these rights, contact ${contact}.`,
        "We answer within one month, or within 45 days where US state law applies, and we tell you if we need more time. We can ask for information that proves who you are. A person that you authorize in writing can make a request for you. We do not treat you differently because you used a right. If we refuse a request, you can appeal by a reply to our answer; we answer an appeal within 45 days. If we refuse the appeal, you can complain to the attorney general of your state. You can also complain to the data protection authority where you live, where you work, or where you think that the law was broken.",
      ],
      bullets: [
        "Analytics and crash reports: turn them off in each App and on this page, as section 6 describes.",
        "Notifications and device permissions: turn them off in your device settings.",
        `Delete your account: in the iPhone and iPad App, open account settings and delete your account, or contact ${contact}. This deletes or makes anonymous the account, device, pairing, notification, billing, and cloud information that we hold, deletes your analytics profile, and asks our analytics provider to delete the website and app analytics events and recordings linked to your account.`,
        "Waitlists and messages: ask us to delete your waitlist sign-up or your messages at any time.",
      ],
    },
  },
  {
    id: "us-state-privacy",
    section: {
      heading: "10. US state privacy notice",
      paragraphs: [
        "In the last 12 months we collected these categories of personal information: identifiers (such as name, email address, IP address, and account and device identifiers); commercial information (plans, subscriptions, and payments); internet or other electronic network activity (pages viewed, features used, and crash and error reports); approximate location derived from IP addresses; and professional information that you give us in the Enterprise contact form (company and role). We collect them from you, from your devices, from your sign-in provider, from Apple, and from our payment processor, for the purposes in section 3. We disclose them for business purposes only to the categories of recipients in section 5, and we keep them as section 8 says.",
        "We do not sell personal information and do not share it for cross-context behavioral advertising, and we did not do so in the last 12 months. We have no knowledge that we sold or shared personal information of people under 16. We treat a Global Privacy Control signal as a request to opt out of sale and sharing in the browser that sends it, and the Site then sends no analytics from that browser. Section 9 explains your rights and how to use them; for cmux Cloud, section 17 also applies.",
      ],
    },
  },
  {
    id: "security",
    section: {
      heading: "11. Security",
      paragraphs: [
        "We encrypt information in transit between your devices, the Site, and our servers, and connections between your devices are end-to-end encrypted. Our database provider encrypts stored data. We limit access to personal information to the people and systems that need it. No method of transmission or storage is completely secure, so we cannot guarantee security. If we learn of a breach that affects your personal information, we will notify you and the authorities as the law requires.",
      ],
    },
  },
  {
    id: "international-transfers",
    section: {
      heading: "12. International transfers",
      paragraphs: [
        `We are in the United States. We and our service providers process personal information in the United States and in other countries, whose data protection laws can be different from the laws where you live. When you use the Service from outside the United States, you send your information to us in the United States. When we transfer personal information from the European Economic Area, the United Kingdom, or Switzerland to a service provider in another country, we use a transfer mechanism that the law recognizes, such as the Standard Contractual Clauses of the European Commission. You can ask us for more information at ${contact}.`,
      ],
    },
  },
  {
    id: "children",
    section: {
      heading: "13. Children",
      paragraphs: [
        `The Service is not directed to children under 13, or under the higher minimum age that the law of your country sets, and we do not knowingly collect their personal information. cmux Cloud is only for people who are 18 or older. If you believe that we collected information from a child, contact ${contact} and we will delete it.`,
      ],
    },
  },
  {
    id: "other-websites",
    section: {
      heading: "14. Links to other websites",
      paragraphs: [
        "The Service can link to websites and services that other companies operate. Their own privacy policies apply to them, and we are not responsible for their practices.",
      ],
    },
  },
  {
    id: "changes",
    section: {
      heading: "15. Changes to this policy",
      paragraphs: [
        "We can change this policy. We post every change on this page with a new \"Last updated\" date. Before a material change takes effect, we tell you on the Site, in the Apps, or by email, and the change takes effect 30 days after that notice.",
      ],
    },
  },
  {
    id: "contact",
    section: {
      heading: "16. Contact us",
      paragraphs: [
        `For questions about this policy or your personal information, contact ${contact}, or write to Manaflow, Inc., 18428 Vantage Pointe Dr, Rowland Heights, CA 91748-5142, United States.`,
      ],
    },
  },
];
