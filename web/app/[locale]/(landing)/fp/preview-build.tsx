import { getTranslations } from "next-intl/server";
import { PlatformIcon } from "@/app/[locale]/components/platform-icons";
import {
  groupPreviewFiles,
  isKnownPreviewFile,
  isPreviewSystem,
  type PreviewFile,
  type PreviewManifest,
  type PreviewSystem,
} from "@/app/lib/preview-builds";
import type { PreviewBuildState } from "@/app/lib/preview-builds-source";
import { CopyHashButton } from "./copy-hash-button";
import { PrimaryDownload, type PrimaryDownloadFile } from "./primary-download";

type Translator = Awaited<ReturnType<typeof getTranslations>>;

const linkClass =
  "underline underline-offset-2 decoration-link-underline hover:decoration-foreground transition-colors";

/** Message keys of the kinds the page knows; a kind outside this map shows as written. */
const KIND_KEYS: Readonly<Record<string, string>> = {
  dmg: "dmg",
  setup: "setup",
  "portable-zip": "portableZip",
  deb: "deb",
  rpm: "rpm",
  "tar.gz": "tarGz",
};

function systemName(t: Translator, system: string): string {
  return isPreviewSystem(system) ? t(`systems.${system}`) : system;
}

function cpuName(t: Translator, file: Pick<PreviewFile, "system" | "arch">): string {
  if (file.system === "macos" && file.arch === "arm64") return t("cpu.appleSilicon");
  if (file.system === "macos" && file.arch === "x64") return t("cpu.intel");
  if (file.arch === "arm64") return t("cpu.arm64");
  if (file.arch === "x64") return t("cpu.x64");
  return file.arch;
}

function kindName(t: Translator, kind: string): string {
  const key = KIND_KEYS[kind];
  return key ? t(`kinds.${key}`) : kind;
}

function extension(name: string): string {
  return name.match(/\.(tar\.gz|[A-Za-z0-9]+)$/)?.[0] ?? "";
}

/** The shell command that installs or unpacks a Linux file; names are validated, so shell-safe. */
function linuxCommand(file: PreviewFile): string | null {
  if (file.kind === "deb") return `sudo apt install ./${file.name}`;
  if (file.kind === "rpm") return `sudo dnf install ./${file.name}`;
  if (file.kind === "tar.gz") return `tar -xzf ${file.name}`;
  return null;
}

function FileTable({
  t,
  files,
  labelledBy,
  megabytes,
}: {
  t: Translator;
  files: readonly PreviewFile[];
  labelledBy: string;
  megabytes: (bytes: number) => string;
}) {
  const head = "px-3 py-2 font-medium";
  const cell = "px-3 py-2";
  return (
    <div className="mt-3 overflow-x-auto rounded-xl border border-border">
      <table aria-labelledby={labelledBy} className="w-full text-left text-sm">
        <thead className="bg-code-bg text-muted">
          <tr>
            <th scope="col" className={head}>{t("table.file")}</th>
            <th scope="col" className={head}>{t("table.cpu")}</th>
            <th scope="col" className={head}>{t("table.kind")}</th>
            <th scope="col" className={head}>{t("table.size")}</th>
            <th scope="col" className={head}>{t("table.sha256")}</th>
            <th scope="col" className={head}>{t("table.signed")}</th>
          </tr>
        </thead>
        <tbody>
          {files.map((file) => (
            <tr key={file.name} className="border-t border-border align-top" data-preview-file={file.name}>
              <th scope="row" className={`${cell} font-normal`}>
                <a href={file.url} className={`${linkClass} break-all`}>
                  {file.name}
                </a>
              </th>
              <td className={`${cell} whitespace-nowrap`}>{cpuName(t, file)}</td>
              <td className={cell}>{kindName(t, file.kind)}</td>
              <td className={`${cell} whitespace-nowrap tabular-nums`}>
                {t("table.sizeValue", { size: megabytes(file.size) })}
              </td>
              <td className={`${cell} min-w-[14rem]`}>
                <div className="flex items-start gap-1">
                  <code className="break-all font-mono text-xs leading-5">{file.sha256}</code>
                  <CopyHashButton
                    value={file.sha256}
                    label={t("copySha", { name: file.name })}
                    copiedLabel={t("copied")}
                  />
                </div>
              </td>
              <td className={cell}>{file.signed ? t("table.yes") : t("table.no")}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

const noteClass = "text-[15px] text-muted";

function InstallNotes({ t, system, files }: { t: Translator; system: PreviewSystem; files: readonly PreviewFile[] }) {
  if (system === "macos") {
    return (
      <>
        <p className={noteClass}>{t("install.macos")}</p>
        <p className={noteClass}>{t("install.macosReplaces")}</p>
      </>
    );
  }
  if (system === "windows") {
    return (
      <>
        <p className={noteClass}>{t("install.windows")}</p>
        {files.some((file) => !file.signed) && <p className={noteClass}>{t("install.windowsUnsigned")}</p>}
      </>
    );
  }
  const commands = files.map(linuxCommand).filter((command): command is string => command !== null);
  return (
    <>
      <p className={noteClass}>{t("install.linux")}</p>
      <pre className="overflow-x-auto rounded-xl border border-border bg-code-bg px-4 py-3 text-[13px] text-foreground">
        <code>{commands.join("\n")}</code>
      </pre>
      <p className={noteClass}>{t("install.linuxCage")}</p>
    </>
  );
}

function BuildDetails({ t, manifest, locale }: { t: Translator; manifest: PreviewManifest; locale: string }) {
  const date = new Intl.DateTimeFormat(locale, {
    dateStyle: "medium",
    timeStyle: "short",
    timeZone: "UTC",
  }).format(new Date(manifest.date));
  return (
    <p className="text-sm text-muted">
      {t.rich("buildLine", {
        version: manifest.version,
        build: manifest.build,
        date,
        commit: manifest.commit.slice(0, 7),
        time: (chunks) => <time dateTime={manifest.date}>{chunks}</time>,
        code: (chunks) => <code className="font-mono">{chunks}</code>,
      })}
    </p>
  );
}

/** The newest preview build, or a plain "no build" note with no link when there is none. */
export async function PreviewBuild({ locale, state }: { locale: string; state: PreviewBuildState }) {
  const t = await getTranslations({ locale, namespace: "previewBuilds" });
  const { manifest } = state;
  if (!manifest) {
    return (
      <p role="status" className="text-[15px] font-medium" data-preview-state="unavailable">
        {t("unavailable")}
      </p>
    );
  }

  const groups = groupPreviewFiles(manifest.files);
  const number = new Intl.NumberFormat(locale, { minimumFractionDigits: 1, maximumFractionDigits: 1 });
  const megabytes = (bytes: number) => number.format(bytes / 1_000_000);
  const downloads: PrimaryDownloadFile[] = manifest.files.filter(isKnownPreviewFile).map((file) => ({
    system: file.system,
    arch: file.arch,
    kind: file.kind,
    url: file.url,
    label: t("downloadButton", {
      system: systemName(t, file.system),
      cpu: cpuName(t, file),
      extension: extension(file.name),
    }),
    detail: t("downloadDetail", { name: file.name, size: megabytes(file.size) }),
  }));

  return (
    <div data-preview-state="available">
      <BuildDetails t={t} manifest={manifest} locale={locale} />
      <PrimaryDownload downloads={downloads} pickBelow={t("pickBelow")} />

      {groups.systems.map(({ system, files }) => (
        <section key={system} className="mt-12" aria-labelledby={`fp-${system}`}>
          <h2 id={`fp-${system}`} className="flex items-center gap-2 text-lg font-semibold tracking-tight">
            <PlatformIcon name={system} size={18} />
            {systemName(t, system)}
          </h2>
          <FileTable t={t} files={files} labelledBy={`fp-${system}`} megabytes={megabytes} />
          <h3 className="mt-6 mb-2 text-sm font-medium">{t("install.title")}</h3>
          <div className="space-y-2" style={{ lineHeight: 1.5 }}>
            <InstallNotes t={t} system={system} files={files} />
          </div>
        </section>
      ))}

      {groups.other.length > 0 && (
        <section className="mt-12" aria-labelledby="fp-other">
          <h2 id="fp-other" className="text-lg font-semibold tracking-tight">
            {t("otherFiles")}
          </h2>
          <FileTable t={t} files={groups.other} labelledBy="fp-other" megabytes={megabytes} />
        </section>
      )}

      {manifest.notes && (
        <section className="mt-12" aria-labelledby="fp-notes">
          <h2 id="fp-notes" className="text-lg font-semibold tracking-tight">
            {t("notesTitle")}
          </h2>
          <p className={`${noteClass} mt-2 whitespace-pre-line`}>{manifest.notes}</p>
        </section>
      )}
    </div>
  );
}
