import { useTranslations } from "next-intl";
import { auditedDocsMetadata } from "../audited-docs-metadata";
import { DocsSchema } from "../docs-schema";
import { DocsLink as Link } from "@/app/[locale]/components/docs-link";
import { CodeBlock } from "@/app/[locale]/components/code-block";
import { Callout } from "@/app/[locale]/components/callout";
import { CLASSIC_RELEASE_TAG, macDownloadUrl } from "@/app/lib/download";
import { DownloadButton } from "@/app/[locale]/components/download-button";
import { DocsHeading } from "@/app/[locale]/components/docs-heading";

export async function generateMetadata({ params }: { params: Promise<{ locale: string }> }) {
  const { locale } = await params;
  return auditedDocsMetadata({
    locale,
    pageKey: "gettingStarted",
    path: "/docs/getting-started",
  });
}

export default function GettingStartedPage() {
  const t = useTranslations("docs.gettingStarted");

  return (
    <>
      <DocsSchema namespace="docs.gettingStarted" path="/docs/getting-started" />
      <DocsHeading level={1} id="title">{t("title")}</DocsHeading>
      <p>{t("intro")}</p>

      <DocsHeading level={2} id="install">{t("install")}</DocsHeading>

      <DocsHeading level={3} id="dmg-recommended">{t("dmgRecommended")}</DocsHeading>
      <div className="my-4">
        <DownloadButton />
      </div>
      <p>{t("dmgDesc")}</p>
      <Callout type="note">
        <p>
          {t.rich("classicRollback", {
            version: CLASSIC_RELEASE_TAG,
            download: (chunks) => (
              <a className="underline" href={macDownloadUrl("universal", "classic")}>{chunks}</a>
            ),
            strong: (chunks) => <strong>{chunks}</strong>,
          })}
        </p>
      </Callout>

      <DocsHeading level={3} id="homebrew">{t("homebrew")}</DocsHeading>
      <CodeBlock lang="bash">{`brew tap manaflow-ai/cmux
brew install --cask cmux`}</CodeBlock>
      <p>{t("updateLater")}</p>
      <CodeBlock lang="bash">{`brew upgrade --cask cmux`}</CodeBlock>

      <Callout>
        {t.rich("firstLaunchCallout", {
          strong: (chunks) => <strong>{chunks}</strong>,
        })}
      </Callout>

      <DocsHeading level={2} id="verify-title">{t("verifyTitle")}</DocsHeading>
      <p>{t("verifyDesc")}</p>
      <ul>
        <li>{t("verifyItem1")}</li>
        <li>{t("verifyItem2")}</li>
        <li>{t("verifyItem3")}</li>
      </ul>

      <DocsHeading level={2} id="cli-setup">{t("cliSetup")}</DocsHeading>
      <p>
        {t.rich("cliDesc", {
          strong: (chunks) => <strong>{chunks}</strong>,
        })}
      </p>
      <p>{t("cliManual")}</p>
      <CodeBlock lang="bash">{`sudo ln -sf "/Applications/cmux.app/Contents/Resources/bin/cmux" /usr/local/bin/cmux`}</CodeBlock>
      <p>{t("cliThen")}</p>
      <CodeBlock lang="bash">{`cmux list-workspaces
cmux notify --title "Build Complete" --body "Your build finished"`}</CodeBlock>

      <DocsHeading level={2} id="default-terminal">{t("defaultTerminal")}</DocsHeading>
      <p>
        {t.rich("defaultTerminalDesc", {
          strong: (chunks) => <strong>{chunks}</strong>,
        })}
      </p>

      <DocsHeading level={2} id="auto-updates">{t("autoUpdates")}</DocsHeading>
      <p>{t("autoUpdatesDesc")}</p>

      <DocsHeading level={2} id="session-restore">{t("sessionRestore")}</DocsHeading>
      <p>{t("sessionRestoreDesc")}</p>
      <Callout>{t("sessionCallout")}</Callout>
      <p>
        {t.rich("sessionRestoreLink", {
          link: (chunks) => <Link href="/docs/session-restore">{chunks}</Link>,
        })}
      </p>

      <DocsHeading level={2} id="requirements">{t("requirements")}</DocsHeading>
      <ul>
        <li>{t("reqItem1")}</li>
        <li>{t("reqItem2")}</li>
      </ul>
    </>
  );
}
