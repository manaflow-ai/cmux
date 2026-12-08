import type { Metadata } from "next";
import type { ReactNode } from "react";

import type { Locale } from "../../../../i18n/routing";
import { buildAlternates } from "../../../../i18n/seo";
import { AnalyticsChoice } from "./analytics-choice";
import { analyticsPrivacySection, analyticsPrivacySectionId } from "./analytics";
import { cmuxCloudPrivacySection } from "./cmux-cloud";
import {
  type PrivacyPolicySection,
  type PrivacyPolicySubsection,
  privacyPolicyForLocale,
} from "./content";
import {
  type PolicyPart,
  policyPartsAfterAnalytics,
  policyPartsBeforeAnalytics,
  privacyAtAGlance,
} from "./policy";

type PageProps = {
  readonly params: Promise<{ readonly locale: string }>;
};

export async function generateMetadata({ params }: PageProps): Promise<Metadata> {
  const { locale } = await params;
  const content = privacyPolicyForLocale(locale);
  return {
    title: content.metadataTitle,
    description: content.metadataDescription,
    alternates: buildAlternates(locale, "/privacy-policy"),
  };
}

// The policy body is English on every locale (the English text governs);
// each locale has its own title, date, and a line that says so.
const contents: readonly { readonly id: string; readonly heading: string }[] = [
  ...policyPartsBeforeAnalytics,
  { id: analyticsPrivacySectionId, section: analyticsPrivacySection },
  ...policyPartsAfterAnalytics,
  { id: "cmux-cloud", section: cmuxCloudPrivacySection },
].map((part) => ({ id: part.id, heading: part.section.heading ?? "" }));

export default async function PrivacyPolicyPage({ params }: PageProps) {
  const { locale } = await params;
  const content = privacyPolicyForLocale(locale);

  return (
    <>
      <h1>{content.title}</h1>
      <p>{lastUpdatedForLocale(locale)}</p>
      {locale === "en" ? null : <p>{content.englishNotice}</p>}
      <div lang="en">
      <section id="at-a-glance">
        <PolicySection section={privacyAtAGlance} />
      </section>
      <nav aria-label="Contents">
        <h2>Contents</h2>
        <ol>
          {contents.map((entry) => (
            <li key={entry.id}>
              <a href={`#${entry.id}`}>{entry.heading.replace(/^\d+\.\s*/, "")}</a>
            </li>
          ))}
        </ol>
      </nav>
      <PolicyParts parts={policyPartsBeforeAnalytics} />
      <section id={analyticsPrivacySectionId}>
        <PolicySection section={analyticsPrivacySection} />
        <AnalyticsChoice />
      </section>
      <PolicyParts parts={policyPartsAfterAnalytics} />
      <section id="cmux-cloud">
        <PolicySection section={cmuxCloudPrivacySection} />
      </section>
      </div>
    </>
  );
}

function PolicyParts({ parts }: { readonly parts: readonly PolicyPart[] }) {
  return parts.map((part) => (
    <section key={part.id} id={part.id}>
      <PolicySection section={part.section} />
    </section>
  ));
}

const lastUpdatedByLocale = {
  en: "Last updated: December 6, 2026",
  ja: "最終更新日: 2026 年 12 月 6 日",
  "zh-CN": "最后更新：2026 年 12 月 6 日",
  "zh-TW": "最後更新：2026 年 12 月 6 日",
  ko: "최종 업데이트: 2026년 12월 6일",
  de: "Zuletzt aktualisiert: 6. Dezember 2026",
  es: "Última actualización: 6 de diciembre de 2026",
  fr: "Dernière mise à jour : 6 décembre 2026",
  it: "Ultimo aggiornamento: 6 dicembre 2026",
  da: "Senest opdateret: 6. december 2026",
  pl: "Ostatnia aktualizacja: 6 grudnia 2026 r.",
  ru: "Последнее обновление: 6 декабря 2026 г.",
  bs: "Posljednje ažuriranje: 6. decembar 2026.",
  ar: "آخر تحديث: 6 ديسمبر 2026",
  no: "Sist oppdatert: 6. desember 2026",
  "pt-BR": "Última atualização: 6 de dezembro de 2026",
  th: "อัปเดตล่าสุด: 6 ธันวาคม 2026",
  tr: "Son güncelleme: 6 Aralık 2026",
  km: "បានធ្វើបច្ចុប្បន្នភាពចុងក្រោយ៖ 6 ធ្នូ 2026",
  uk: "Останнє оновлення: 6 грудня 2026 р.",
} satisfies Record<Locale, string>;

function lastUpdatedForLocale(locale: string): string {
  return lastUpdatedByLocale[locale as Locale] ?? lastUpdatedByLocale.en;
}

function PolicySection({ section }: { readonly section: PrivacyPolicySection }) {
  return (
    <>
      {section.heading ? <h2>{section.heading}</h2> : null}
      <PolicyBody content={section} />
      {section.subsections?.map((subsection, index) => (
        <PolicySubsection key={index} subsection={subsection} />
      ))}
    </>
  );
}

function PolicySubsection({
  subsection,
}: {
  readonly subsection: PrivacyPolicySubsection;
}) {
  return (
    <>
      <h3>{subsection.heading}</h3>
      <PolicyBody content={subsection} />
    </>
  );
}

function PolicyBody({
  content,
}: {
  readonly content: Pick<
    PrivacyPolicySection,
    "paragraphs" | "bullets" | "afterBullets"
  >;
}) {
  return (
    <>
      {content.paragraphs?.map((paragraph, index) => (
        <p key={`paragraph-${index}`}>{linkedText(paragraph)}</p>
      ))}
      {content.bullets?.length ? (
        <ul>
          {content.bullets.map((bullet, index) => (
            <li key={index}>{linkedText(bullet)}</li>
          ))}
        </ul>
      ) : null}
      {content.afterBullets?.map((paragraph, index) => (
        <p key={`after-${index}`}>{linkedText(paragraph)}</p>
      ))}
    </>
  );
}

// Markdown links and `inline code`, the only markup the policy text uses.
const markdownLinkPattern = /\[([^\]]+)]\((https?:\/\/[^)]+|mailto:[^)]+)\)|`([^`]+)`/g;

function linkedText(text: string): ReactNode[] {
  const nodes: ReactNode[] = [];
  let cursor = 0;
  for (const match of text.matchAll(markdownLinkPattern)) {
    const index = match.index ?? 0;
    if (index > cursor) nodes.push(text.slice(cursor, index));
    nodes.push(
      match[3] !== undefined ? (
        <code key={`${index}-code`}>{match[3]}</code>
      ) : (
        <a key={`${index}-${match[2]}`} href={match[2]}>
          {match[1]}
        </a>
      ),
    );
    cursor = index + match[0].length;
  }
  if (cursor < text.length) nodes.push(text.slice(cursor));
  return nodes;
}
