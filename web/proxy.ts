import { type NextRequest, NextResponse } from "next/server";
import { localeMiddleware } from "./i18n/middleware";
import { preferredLocaleFromAcceptLanguage } from "./i18n/accept-language";
import { routing } from "./i18n/routing";
import { isAgentPageVariantPath } from "./app/lib/agent-page-paths";
import { isDocsPathname, isDocsZoneDeployment } from "./app/lib/docs-channel";
import { docsLinkFallback, fixedDocsLinkFallbackPaths } from "./app/lib/docs-link-fallbacks";
import { classicDocSlugs } from "./app/[locale]/components/docs-nav-items";
import { nextDocSections } from "./data/next-docs/sections";
import { nextEditionRoute, nextEditionLaunched } from "./app/lib/next-edition";
import {
  fallbackContentRequestForPathname,
  featureWorkflowContentLocales,
  featureWorkflowDocRequestForPathname,
  hasFallbackContent,
  managedPoliciesDocsLocales,
  cloudSecurityDocsLocales,
  remoteTmuxDocsLocales,
} from "./i18n/locale-availability";
import { buildAlternateLinkHeader } from "./i18n/seo";
import { requestOrigin, requestWithOrigin, responseWithInternalRewrite } from "./app/lib/request-origin";
import {
  DASHBOARD_RETURN_PATH_HEADER,
  dashboardReturnPathForRequest,
} from "./app/lib/dashboard-return-path";
import { localizedVaultPath, vaultSignInHref } from "./app/lib/vault-auth";
import { hasStackRefreshCookie } from "./app/lib/stack-session-cookies";
import {
  VM_REFLECTION_ALIAS_HEADER,
  VM_REFLECTION_ALIAS_VALUE,
} from "./services/coderouter/vmGuestEnv";

const localeSet = new Set<string>(routing.locales);

export default function middleware(incomingRequest: NextRequest) {
  const response = responseWithInternalRewrite(routeRequest(incomingRequest), incomingRequest);
  // The cmux NEXT copy of the site stays out of search results until it ships.
  const edition = nextEditionRoute(
    incomingRequest.nextUrl.pathname,
    routing.locales,
    routing.defaultLocale,
  );
  if (edition.kind !== "redirect" && edition.noindex) {
    response.headers.set("X-Robots-Tag", "noindex");
  }
  return response;
}

function routeRequest(incomingRequest: NextRequest) {
  const request = requestWithOrigin(incomingRequest);
  const dashboardReturnPath = dashboardReturnPathForRequest(
    request.nextUrl.pathname,
    request.nextUrl.search,
    routing.locales,
  );
  const host = request.headers.get("host") ?? "";
  const { pathname } = request.nextUrl;

  // A cmux Cloud machine dialing its reflection alias
  // (`https://reflection.cmux.internal/<path>`): the platform edge marks the
  // request with this header while injecting the machine's credential. Serve the
  // guest-facing reflection API; the header is a routing hint, never auth.
  if (request.headers.get(VM_REFLECTION_ALIAS_HEADER) === VM_REFLECTION_ALIAS_VALUE) {
    // A plain URL, not NextURL: NextURL re-applies the request's trailing slash
    // to an assigned pathname, and `/api/vm/reflection/peers/` would 308 to the
    // slash-less route — a redirect a `curl -s` inside a machine will not follow.
    const url = new URL(request.url);
    url.pathname = `/api/vm/reflection${pathname.replace(/\/+$/, "")}`;
    return NextResponse.rewrite(url);
  }

  let response = handleHostAndMachineRoutes(request, host, pathname);
  if (response) return response;

  response = handleNextEditionRoutes(request, pathname);
  if (response) return response;

  response = handlePageRoutes(request, pathname);
  if (response) return response;

  const featureWorkflowDocRequest =
    featureWorkflowDocRequestForPathname(pathname);
  const fallbackContentRequest = fallbackContentRequestForPathname(pathname);

  response = handleLocalizedContentRoutes(
    request,
    featureWorkflowDocRequest,
    fallbackContentRequest,
  );
  if (response) return response;

  response = handleLegalAndDocsRoutes(request, pathname);
  if (response) return response;

  response = localeMiddleware(request);
  if (
    request.headers.has("next-router-prefetch") ||
    request.headers.get("purpose") === "prefetch"
  ) {
    // A delayed prefetch for the previous locale must not overwrite a newer
    // explicit choice. The header also covers runtime/shell prefetch variants.
    // Keep next-intl's routing, but do not publish its cookie.
    // Rebuild the response so later cookie writes cannot resurrect that cookie
    // from NextResponse's internal cookie map.
    const headers = new Headers(response.headers);
    headers.delete("set-cookie");
    headers.delete("x-middleware-set-cookie");
    response = new NextResponse(response.body, {
      status: response.status,
      statusText: response.statusText,
      headers,
    });
  }
  if (featureWorkflowDocRequest) {
    setFeatureWorkflowDocLinkHeader(
      response,
      request,
      featureWorkflowDocRequest.path,
    );
  }
  if (fallbackContentRequest) {
    setFallbackContentLinkHeader(
      response,
      request,
      fallbackContentRequest.path,
      fallbackContentRequest.locales,
    );
  }

  return dashboardReturnPath
    ? dashboardResponse(request, response, dashboardReturnPath)
    : response;
}

/**
 * The cmux NEXT copy of the site (app/lib/next-edition.ts): /next/<path> serves
 * the shared page at <path> until launch. After launch / serves cmux NEXT's home,
 * /classic serves classic cmux's, cmux NEXT's docs and pricing stay under /next,
 * and every other URL is unchanged.
 */
/**
 * Docs slugs only cmux NEXT has a page for: classic docs (and the fallbacks for links shipped
 * classic builds carry) keep every slug they serve today.
 */
const nextOnlyDocSlugs: ReadonlySet<string> = (() => {
  const classic = classicDocSlugs();
  return new Set(
    nextDocSections
      .flatMap((section) => section.slugs)
      .filter((slug) => !classic.has(slug) && !fixedDocsLinkFallbackPaths.includes(`/docs/${slug}`)),
  );
})();

function handleNextEditionRoutes(
  request: NextRequest,
  pathname: string,
): NextResponse | undefined {
  // A docs zone deployment serves the classic docs at its own /docs paths: it never takes the
  // main site's cmux NEXT routes.
  if (isDocsZoneDeployment()) return undefined;
  const edition = nextEditionRoute(
    pathname,
    routing.locales,
    routing.defaultLocale,
    nextEditionLaunched,
    nextOnlyDocSlugs,
  );
  if (edition.kind === "redirect") {
    // A plain URL: NextURL would put back the request's trailing slash.
    const url = new URL(request.url);
    url.pathname = edition.pathname;
    return NextResponse.redirect(url, edition.status ?? 308);
  }
  if (edition.kind === "rewrite") {
    // Let next-intl strip the default locale prefix and handle the locale cookie
    // before applying the edition rewrite on the canonical request.
    if (nextEditionLaunched && edition.locale === routing.defaultLocale) return undefined;
    const url = request.nextUrl.clone();
    url.pathname = edition.pathname;
    const requestHeaders = new Headers(request.headers);
    requestHeaders.set("x-next-intl-locale", edition.pathname.split("/")[1]);
    return NextResponse.rewrite(url, { request: { headers: requestHeaders } });
  }
  return undefined;
}

/**
 * Whether the public site hands this docs path to the release/nightly docs
 * origin. After cmux NEXT launches, a docs page only cmux NEXT has goes to
 * /next/docs (handleNextEditionRoutes) instead.
 */
function servesFromReleaseDocsZone(pathname: string): boolean {
  return (
    !isDocsZoneDeployment() &&
    isDocsPathname(pathname) &&
    nextEditionRoute(
      pathname,
      routing.locales,
      routing.defaultLocale,
      nextEditionLaunched,
      nextOnlyDocSlugs,
    ).kind === "pass"
  );
}

function handleHostAndMachineRoutes(
  request: NextRequest,
  host: string,
  pathname: string,
): NextResponse | undefined {
  // 301 redirect cmux.dev (and www.cmux.dev) to cmux.com, preserving path and query
  if (host === "cmux.dev" || host === "www.cmux.dev") {
    const url = new URL(request.url);
    url.host = "cmux.com";
    url.protocol = "https:";
    return NextResponse.redirect(url.toString(), 301);
  }

  if (
    (host === "coderouter.dev" || host === "www.coderouter.dev") &&
    (pathname === "/" || pathname === "/en" || pathname === "/en/")
  ) {
    const url = request.nextUrl.clone();
    url.pathname = "/coderouter";
    return NextResponse.rewrite(url);
  }

  // OpenAI-compatible coderouter traffic is a machine endpoint, never a
  // localized page. Keep this explicit in addition to the matcher exclusion
  // so direct middleware tests and future matcher edits fail safely.
  if (pathname === "/v1/responses" || pathname === "/v1/codex/responses") {
    return NextResponse.next();
  }

  // coderouter has one hostname-independent landing page. In particular,
  // cmux.com/coderouter must not be rewritten to /<locale>/coderouter, because
  // the page deliberately lives outside the localized cmux site tree.
  if (isCoderouterLandingPath(pathname)) {
    return NextResponse.next();
  }

  if (isUnlocalizedAuthLandingPath(pathname)) {
    const requestHeaders = new Headers(request.headers);
    requestHeaders.set("x-next-intl-locale", preferredAppRouteLocale(request));
    return NextResponse.next({ request: { headers: requestHeaders } });
  }

  // cmux consumes this marker before navigation. If an ordinary browser
  // reaches the server, canonicalize the URL while preserving every public
  // query parameter.
  if (
    request.nextUrl.searchParams.get("cmux_open_in_browser") === "split-right"
  ) {
    const url = request.nextUrl.clone();
    url.searchParams.delete("cmux_open_in_browser");
    return NextResponse.redirect(url, 307);
  }

  // The public site only routes docs traffic to the release/nightly origins.
  // Locale handling belongs to those origins; rewriting it here first causes
  // the origin to normalize the path back through the router in a loop.
  if (servesFromReleaseDocsZone(pathname)) {
    // A docs link that shipped in What's New but has no page goes to the
    // nearest live page (docs-link-fallbacks.ts says why it never shadows one).
    const fallback = docsLinkFallback(pathname);
    if (fallback) {
      // A plain URL: NextURL would put back the request's trailing slash.
      const url = new URL(request.url);
      url.pathname = fallback;
      return NextResponse.redirect(url, 307);
    }
    return NextResponse.next();
  }

  // Temporary redirect: /changelog[/<version>] → /docs/changelog[/<version>],
  // preserving any locale prefix.
  const changelogMatch = pathname.match(
    /^(\/[a-z]{2}(?:-[A-Z]{2})?)?\/changelog(\/[^/]+)?\/?$/,
  );
  if (changelogMatch) {
    const url = request.nextUrl.clone();
    url.pathname = `${changelogMatch[1] ?? ""}/docs/changelog${changelogMatch[2] ?? ""}`;
    return NextResponse.redirect(url, 307);
  }
  return undefined;
}

function handlePageRoutes(
  request: NextRequest,
  pathname: string,
): NextResponse | undefined {
  return (
    handleAgentAndImageRoutes(request, pathname) ??
    handleBillingAndCloudRoutes(request, pathname) ??
    handleAssetRoutes(pathname)
  );
}

function handleAgentAndImageRoutes(
  request: NextRequest,
  pathname: string,
): NextResponse | undefined {
  if (isAgentPageVariantPath(pathname)) {
    const url = request.nextUrl.clone();
    url.pathname = "/agent-page-variant";
    url.searchParams.set("path", pathname);
    const requestHeaders = new Headers(request.headers);
    requestHeaders.set("x-cmux-agent-page-path", pathname);
    return NextResponse.rewrite(url, {
      request: { headers: requestHeaders },
    });
  }

  if (pathname === "/app-pricing" || pathname === "/app-pricing/") {
    return NextResponse.next();
  }

  // Social crawlers can retain metadata URLs after the page HTML changes.
  // Serve the hashed paths emitted by the former metadata-file route through
  // today's stable endpoint without exposing a redirect to the crawler.
  const legacyOpenGraphImagePath = legacyOpenGraphImageRewritePath(pathname);
  if (legacyOpenGraphImagePath) {
    const url = request.nextUrl.clone();
    url.pathname = legacyOpenGraphImagePath;
    url.search = "";
    return NextResponse.rewrite(url);
  }

  // This is a localized image endpoint, but the default-locale URL is
  // intentionally unprefixed to match the canonical social metadata URL.
  if (
    pathname === "/opengraph-image" ||
    pathname === "/opengraph-image/" ||
    pathname === "/browser-opengraph-image" ||
    pathname === "/browser-opengraph-image/"
  ) {
    return NextResponse.next();
  }

  return undefined;
}

function handleBillingAndCloudRoutes(
  request: NextRequest,
  pathname: string,
): NextResponse | undefined {

  if (pathname === "/app-pro-welcome" || pathname === "/app-pro-welcome/") {
    const requestHeaders = new Headers(request.headers);
    requestHeaders.set("x-next-intl-locale", preferredAppRouteLocale(request));
    return NextResponse.next({ request: { headers: requestHeaders } });
  }

  // The post-checkout success page uses the dashboard shell while keeping its
  // stable Stripe return URL. Rewrite it into the localized dashboard tree so
  // the browser stays on /billing/success and receives the normal sidebar,
  // theme, and account providers.
  if (pathname === "/billing/success" || pathname === "/billing/success/") {
    const locale = preferredAppRouteLocale(request);
    const url = request.nextUrl.clone();
    url.pathname = `/${locale}/dashboard/billing/success`;
    const requestHeaders = new Headers(request.headers);
    requestHeaders.set("x-next-intl-locale", locale);
    return NextResponse.rewrite(url, {
      request: { headers: requestHeaders },
    });
  }

  // Founder purchases can be completed before a Stack account exists. Keep
  // the recovery URL stable in emails and payment-link follow-up while
  // rendering the localized public page.
  if (pathname === "/billing/recover" || pathname === "/billing/recover/") {
    const locale = preferredAppRouteLocale(request);
    const url = request.nextUrl.clone();
    url.pathname = `/${locale}/billing/recover`;
    const requestHeaders = new Headers(request.headers);
    requestHeaders.set("x-next-intl-locale", locale);
    return NextResponse.rewrite(url, {
      request: { headers: requestHeaders },
    });
  }

  // Other post-checkout pages still live outside the [locale] tree, like
  // /app-pricing. Without this bypass next-intl rewrites them into /<locale>/
  // billing/... which has no route and 404s through the pass-through layout.
  if (pathname === "/billing" || pathname.startsWith("/billing/")) {
    return NextResponse.next();
  }

  // Stripe returns cmux Cloud users to one fixed, status-qualified URL.
  // Keep it outside the localized route tree so every Checkout and portal
  // session can share the same production URL.
  if (pathname === "/cloud/billing" || pathname === "/cloud/billing/") {
    return NextResponse.next();
  }

  // Protected VM domains hand users back to one fixed CMUX origin. Keep the
  // opaque auth transaction URL stable while still selecting localized copy.
  if (pathname === "/cloud/access" || pathname === "/cloud/access/") {
    const requestHeaders = new Headers(request.headers);
    requestHeaders.set("x-next-intl-locale", preferredAppRouteLocale(request));
    return NextResponse.next({ request: { headers: requestHeaders } });
  }

  return undefined;
}

function handleAssetRoutes(pathname: string): NextResponse | undefined {
  // Machine desktop wrapper panes: the URL lives inside long-lived app panes,
  // so it must never be rewritten into the locale tree.
  if (pathname.startsWith("/vm/desktop/")) {
    return NextResponse.next();
  }

  const isChangelogVersionPath =
    /^(?:\/[a-z]{2}(?:-[A-Z]{2})?)?\/docs\/changelog\/[^/]+\/?$/.test(pathname);
  if (pathname.includes(".") && !isChangelogVersionPath) {
    return NextResponse.next();
  }
  return undefined;
}

function handleLocalizedContentRoutes(
  request: NextRequest,
  featureWorkflowDocRequest: ReturnType<
    typeof featureWorkflowDocRequestForPathname
  >,
  fallbackContentRequest: ReturnType<typeof fallbackContentRequestForPathname>,
): NextResponse | undefined {
  if (featureWorkflowDocRequest && !featureWorkflowDocRequest.locale) {
    const url = request.nextUrl.clone();
    url.pathname = `/en${featureWorkflowDocRequest.path}`;
    const response = NextResponse.rewrite(url);
    setFeatureWorkflowDocLinkHeader(
      response,
      request,
      featureWorkflowDocRequest.path,
    );
    return response;
  }

  if (fallbackContentRequest && !fallbackContentRequest.locale) {
    const preferredLocale = preferredFallbackContentLocale(
      request,
      fallbackContentRequest.locales,
    );
    const url = request.nextUrl.clone();
    url.pathname = `/${preferredLocale}${fallbackContentRequest.path}`;
    const response =
      preferredLocale === "en"
        ? NextResponse.rewrite(url)
        : NextResponse.redirect(url, 307);
    setFallbackContentLinkHeader(
      response,
      request,
      fallbackContentRequest.path,
      fallbackContentRequest.locales,
    );
    return response;
  }
  if (
    fallbackContentRequest?.locale &&
    !hasFallbackContent(
      fallbackContentRequest.locale,
      fallbackContentRequest.locales,
    )
  ) {
    const url = request.nextUrl.clone();
    url.pathname = fallbackContentRequest.path;
    return NextResponse.redirect(url, 301);
  }
  return undefined;
}

function handleLegalAndDocsRoutes(
  request: NextRequest,
  pathname: string,
): NextResponse | undefined {
  // The remaining legal pages are English-only. Redirect
  // /<locale>/legal-page to /legal-page, and skip next-intl for /legal-page so
  // locale detection can't redirect back. The privacy policy has complete
  // localized content and follows the normal next-intl path.
  const englishOnlyPages = new Set([
    "/company-information",
    "/terms-of-service",
    "/eula",
    "/cmux-cloud/subprocessors",
    "/cmux-cloud/dpa",
  ]);
  if (englishOnlyPages.has(pathname)) {
    const url = request.nextUrl.clone();
    url.pathname = `/en${pathname}`;
    return NextResponse.rewrite(url);
  }
  const secondSlash = pathname.indexOf("/", 1);
  if (secondSlash !== -1) {
    const rest = pathname.slice(secondSlash);
    if (englishOnlyPages.has(rest)) {
      const url = request.nextUrl.clone();
      url.pathname = rest;
      return NextResponse.redirect(url, 301);
    }
  }

  // Base docs are English-only. Keep the canonical URL unprefixed and bypass
  // locale detection so browser language preferences cannot select a 404.
  const baseDocsMatch = pathname.match(
    /^\/([a-z]{2}(?:-[A-Z]{2})?)\/docs\/base\/?$/,
  );
  if (baseDocsMatch && baseDocsMatch[1] !== "en") {
    const url = request.nextUrl.clone();
    url.pathname = "/docs/base";
    return NextResponse.redirect(url, 301);
  }
  if (pathname === "/docs/base" || pathname === "/docs/base/") {
    const url = request.nextUrl.clone();
    url.pathname = "/en/docs/base";
    return NextResponse.rewrite(url);
  }

  const remoteTmuxMatch = pathname.match(
    /^\/([a-z]{2}(?:-[A-Z]{2})?)\/docs\/remote-tmux\/?$/,
  );
  if (
    remoteTmuxMatch &&
    !remoteTmuxDocsLocales.includes(
      remoteTmuxMatch[1] as (typeof remoteTmuxDocsLocales)[number],
    )
  ) {
    const url = request.nextUrl.clone();
    url.pathname = "/docs/remote-tmux";
    return NextResponse.redirect(url, 301);
  }
  if (pathname === "/docs/remote-tmux" || pathname === "/docs/remote-tmux/") {
    const url = request.nextUrl.clone();
    url.pathname = "/en/docs/remote-tmux";
    return NextResponse.rewrite(url);
  }

  const managedPoliciesMatch = pathname.match(
    /^\/([a-z]{2}(?:-[A-Z]{2})?)\/docs\/managed-policies\/?$/,
  );
  if (
    managedPoliciesMatch &&
    !managedPoliciesDocsLocales.includes(
      managedPoliciesMatch[1] as (typeof managedPoliciesDocsLocales)[number],
    )
  ) {
    const url = request.nextUrl.clone();
    url.pathname = "/docs/managed-policies";
    return NextResponse.redirect(url, 301);
  }
  if (
    pathname === "/docs/managed-policies" ||
    pathname === "/docs/managed-policies/"
  ) {
    const url = request.nextUrl.clone();
    url.pathname = "/en/docs/managed-policies";
    return NextResponse.rewrite(url);
  }

  const cloudSecurityMatch = pathname.match(
    /^\/([a-z]{2}(?:-[A-Z]{2})?)\/docs\/cloud-security\/?$/,
  );
  if (
    cloudSecurityMatch &&
    !cloudSecurityDocsLocales.includes(
      cloudSecurityMatch[1] as (typeof cloudSecurityDocsLocales)[number],
    )
  ) {
    const url = request.nextUrl.clone();
    url.pathname = "/docs/cloud-security";
    return NextResponse.redirect(url, 301);
  }
  if (pathname === "/docs/cloud-security" || pathname === "/docs/cloud-security/") {
    const url = request.nextUrl.clone();
    url.pathname = "/en/docs/cloud-security";
    return NextResponse.rewrite(url);
  }
  return handleEnglishOnlyDocsRoute(request, pathname, "/docs/main-thread");
}

/**
 * An English-only docs page: keep its canonical URL unprefixed and bypass
 * locale detection, so a browser language preference cannot select a 404.
 */
function handleEnglishOnlyDocsRoute(
  request: NextRequest,
  pathname: string,
  docsPath: string,
): NextResponse | undefined {
  const bare = pathname.replace(/\/$/, "");
  if (bare === docsPath) {
    const url = request.nextUrl.clone();
    url.pathname = `/en${docsPath}`;
    return NextResponse.rewrite(url);
  }
  const prefixed = bare.match(/^\/([a-z]{2}(?:-[A-Z]{2})?)(\/docs\/.+)$/);
  if (prefixed && prefixed[2] === docsPath && prefixed[1] !== "en") {
    const url = request.nextUrl.clone();
    url.pathname = docsPath;
    return NextResponse.redirect(url, 301);
  }
  return undefined;
}

/**
 * A visitor with no Stack session cookie cannot be signed in. Redirect at the
 * edge so a cold dashboard entry never renders the shell for them, and so the
 * server components only meet sessions worth verifying. Otherwise forward the
 * destination for the server-side sign-in redirect.
 */
function dashboardResponse(
  request: NextRequest,
  response: NextResponse,
  dashboardReturnPath: string,
): NextResponse {
  if (!hasStackSessionCookie(request)) {
    const url = request.nextUrl.clone();
    const target = vaultSignInHref(
      localizedVaultPath(requestPathLocale(request), dashboardReturnPath),
    );
    url.pathname = target.slice(0, target.indexOf("?"));
    url.search = target.slice(target.indexOf("?"));
    return NextResponse.redirect(url, 307);
  }
  setRequestHeaderOverride(
    response,
    DASHBOARD_RETURN_PATH_HEADER,
    dashboardReturnPath,
  );
  return response;
}

/** The locale already in the path, else the visitor's preferred locale. */
function requestPathLocale(
  request: NextRequest,
): (typeof routing.locales)[number] {
  const [, first] = request.nextUrl.pathname.split("/");
  if (first && localeSet.has(first)) {
    return first as (typeof routing.locales)[number];
  }
  return preferredAppRouteLocale(request);
}

function hasStackSessionCookie(request: NextRequest): boolean {
  const projectId = process.env.NEXT_PUBLIC_STACK_PROJECT_ID?.trim();
  // Without Stack the dashboard redirects home on the server instead.
  if (!projectId) return true;
  return hasStackRefreshCookie(request.cookies.getAll(), projectId);
}

/**
 * Add a request header to the response's standard middleware override list.
 * This preserves the original request body, which matters for any future
 * dashboard server action or form POST.
 */
function setRequestHeaderOverride(
  response: NextResponse,
  name: string,
  value: string,
): void {
  const overrideHeaders = new Set(
    (response.headers.get("x-middleware-override-headers") ?? "")
      .split(",")
      .map((header) => header.trim())
      .filter(Boolean),
  );
  overrideHeaders.add(name);
  response.headers.set(
    "x-middleware-override-headers",
    [...overrideHeaders].join(","),
  );
  response.headers.set(`x-middleware-request-${name}`, value);
}

function setFallbackContentLinkHeader(
  response: NextResponse,
  request: NextRequest,
  path: string,
  availableLocales: readonly (typeof routing.locales)[number][],
) {
  response.headers.set(
    "Link",
    buildAlternateLinkHeader(requestOrigin(request), path, availableLocales),
  );
}

function preferredFallbackContentLocale(
  request: NextRequest,
  availableLocales: readonly (typeof routing.locales)[number][],
): (typeof routing.locales)[number] {
  const cookieLocale = request.cookies.get("NEXT_LOCALE")?.value;
  if (cookieLocale && hasFallbackContent(cookieLocale, availableLocales)) {
    return cookieLocale as (typeof routing.locales)[number];
  }
  if (
    cookieLocale &&
    routing.locales.some((locale) => locale === cookieLocale)
  ) {
    return "en";
  }

  return preferredLocaleFromAcceptLanguage(
    request.headers.get("accept-language") ?? "",
    availableLocales,
    availableLocales[0] ?? routing.defaultLocale,
  );
}

function preferredAppRouteLocale(
  request: NextRequest,
): (typeof routing.locales)[number] {
  const cookieLocale = request.cookies.get("NEXT_LOCALE")?.value;
  if (
    cookieLocale &&
    routing.locales.some((locale) => locale === cookieLocale)
  ) {
    return cookieLocale as (typeof routing.locales)[number];
  }
  return preferredLocaleFromAcceptLanguage(
    request.headers.get("accept-language") ?? "",
    routing.locales,
    routing.defaultLocale,
  );
}

function setFeatureWorkflowDocLinkHeader(
  response: NextResponse,
  request: NextRequest,
  path: string,
) {
  response.headers.set(
    "Link",
    buildAlternateLinkHeader(
      requestOrigin(request),
      path,
      featureWorkflowContentLocales,
    ),
  );
}

function legacyOpenGraphImageRewritePath(pathname: string): string | undefined {
  const segments = pathname.split("/").filter(Boolean);
  let locale = routing.defaultLocale;
  let imageSegment: string;

  if (segments.length === 1) {
    imageSegment = segments[0];
  } else if (segments.length === 2 && localeSet.has(segments[0])) {
    locale = segments[0] as (typeof routing.locales)[number];
    imageSegment = segments[1];
  } else {
    return undefined;
  }

  if (
    !imageSegment.startsWith("opengraph-image-") ||
    imageSegment.length === "opengraph-image-".length
  ) {
    return undefined;
  }

  return locale === routing.defaultLocale
    ? "/opengraph-image"
    : `/${locale}/opengraph-image`;
}

// Fixed auth landing URLs that serve their own page in the request's
// preferred locale instead of a /<locale>/ rewrite. /auth/callback is the link
// target shipped iOS and macOS apps put in the email sign-in message; a locale
// rewrite made it a 404.
const unlocalizedAuthLandingPaths = new Set([
  "/coderouter/auth/complete",
  "/coderouter/auth/complete/",
  "/auth/callback",
  "/auth/callback/",
]);

function isUnlocalizedAuthLandingPath(pathname: string): boolean {
  return unlocalizedAuthLandingPaths.has(pathname);
}

/** coderouter's one hostname-independent landing page (see the note in `middleware`). */
function isCoderouterLandingPath(pathname: string): boolean {
  return pathname === "/coderouter" || pathname === "/coderouter/";
}

export const config = {
  matcher: [
    // `.well-known` (the iOS app's AASA file) must not get a locale redirect.
    "/((?!api|v1|_next|_vercel|agent-page-variant|authorize|handler|\\.well-known).*)",
  ],
};
