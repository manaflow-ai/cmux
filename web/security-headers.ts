export const poweredByHeader = false;

export const securityHeaders = [
  { key: "Content-Security-Policy", value: "base-uri 'self'; object-src 'none'; frame-ancestors 'none'" },
  { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
  { key: "X-Content-Type-Options", value: "nosniff" },
  { key: "X-Frame-Options", value: "DENY" },
  { key: "Permissions-Policy", value: "camera=(), microphone=(), geolocation=(), payment=()" },
];

/**
 * cmux.com/next's live demo frames its agent chat (public/next/live/chat, the app's agent pane):
 * this site, and only this site, may frame those files. The rule comes after the every-route one,
 * so its two keys replace that rule's for these paths.
 */
export const sameSiteFrameHeaders = [
  { key: "Content-Security-Policy", value: "base-uri 'self'; object-src 'none'; frame-ancestors 'self'" },
  { key: "X-Frame-Options", value: "SAMEORIGIN" },
];

export const publicMarketingCacheHeaders = [
  {
    key: "Cache-Control",
    value: "public, s-maxage=86400, stale-while-revalidate=604800",
  },
];

const localePrefix =
  ":locale(ja|zh-CN|zh-TW|ko|de|es|fr|it|da|pl|ru|bs|ar|no|pt-BR|th|tr|km|uk)";

const publicMarketingSources = [
  `/${localePrefix}/docs/:path*`,
  `/${localePrefix}/blog/:path*`,
  `/${localePrefix}/agents/:path*`,
  `/${localePrefix}/guides`,
  `/${localePrefix}/compare/:path*`,
  `/${localePrefix}/best-terminal-for-mac`,
  `/${localePrefix}/built-on-ghostty`,
  `/${localePrefix}/community`,
  `/${localePrefix}/nightly`,
  `/${localePrefix}/assets`,
  `/${localePrefix}/wall-of-love`,
];

export const securityHeaderRules = [
  {
    source: "/:path*",
    headers: securityHeaders,
  },
  {
    source: "/next/live/chat/:path*",
    headers: sameSiteFrameHeaders,
  },
  {
    // A sign-in's landing page (app/connected/route.ts): after the every-route rule, so the
    // tab never sends a Referer, whatever the route handler's own headers end up merged with.
    source: "/connected",
    headers: [{ key: "Referrer-Policy", value: "no-referrer" }],
  },
  ...publicMarketingSources.map((source) => ({
    source,
    headers: publicMarketingCacheHeaders,
  })),
];
