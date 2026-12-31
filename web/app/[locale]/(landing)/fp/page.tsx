import type { Metadata } from "next";
import { useLocale, useTranslations } from "next-intl";
import { getTranslations } from "next-intl/server";
import { SiteHeader } from "@/app/[locale]/components/site-header";
import { loadPreviewBuild } from "./manifest-source";
import { PreviewBuild } from "./preview-build";

/**
 * cmux preview builds: pre-release downloads for macOS, Windows and Linux.
 * Deliberately unlisted: noindex, not in the sitemap, linked from no page.
 */
export async function generateMetadata({
  params,
}: {
  params: Promise<{ locale: string }>;
}): Promise<Metadata> {
  const { locale } = await params;
  const t = await getTranslations({ locale, namespace: "previewBuilds" });
  return {
    title: { absolute: t("title") },
    description: t("intro"),
    robots: { index: false, follow: false },
  };
}

// No Suspense boundary on purpose: the manifest read is cached ("use cache"),
// and awaiting it in the shell puts the tables in the first HTML, so the page
// works without JavaScript. A streamed boundary would leave a script-less
// visitor at its fallback.
async function LatestBuild({ locale }: { locale: string }) {
  const state = await loadPreviewBuild();
  return <PreviewBuild locale={locale} state={state} />;
}

export default function PreviewBuildsPage() {
  const t = useTranslations("previewBuilds");
  const locale = useLocale();
  return (
    <div className="min-h-screen">
      <SiteHeader section={t("title")} />
      <main className="w-full max-w-5xl mx-auto px-6 py-10">
        <h1 className="text-2xl font-semibold tracking-tight mb-3">{t("title")}</h1>
        <p className="text-[15px] text-muted mb-6 max-w-2xl" style={{ lineHeight: 1.5 }}>
          {t("intro")}
        </p>
        <LatestBuild locale={locale} />
      </main>
    </div>
  );
}
