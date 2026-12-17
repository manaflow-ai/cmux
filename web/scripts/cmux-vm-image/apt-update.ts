/**
 * One apt index update with the snapshot mirror outage fallback, for the base image's pgdg install
 * (bake.ts APT_UPDATE_COMMAND). Ubuntu pins read no index: they are fetched by content
 * (lock.ts aptDebFetchCommand), because the archive this falls back to drops superseded versions.
 *
 * `--error-on=any`: without it apt-get update exits 0 when an index fails to download (it warns
 * and keeps the old or no index), so a mirror outage surfaced later as a locked pin with no size,
 * or as "Unable to locate package" in the browser role's install (bake run 41990682146).
 *
 * The dated snapshot stays the source, for one bounded attempt (90 s). Any failure of it, an error or the
 * timeout, falls back at once: the public archive and security mirrors go into `sources` (the snapshot source
 * kept at `saved` for diagnosis) and one more update runs, bounded by a stall rather than a total: apt drops a
 * connection after 30 s with no bytes (Acquire::http::Timeout), and 300 s caps the whole. The exact pins that follow still decide whether
 * the archive has every locked version. A 20 s probe of the snapshot's InRelease goes first, so an unreachable
 * mirror falls back without the attempt. POSIX sh: the browser role's phases run under dash.
 *
 * Before (bake runs 41857345925, 42012003953): two attempts, 180 s then 30 s after a 5 s backoff. The mirror
 * answered the probe but its update hung, so every bake spent 226 to 230 s here before the archive answered in
 * about 10 s. A retry of a hung mirror never succeeded in those runs.
 *
 * Image roll 45961450781 (2026-11-27): the snapshot update hit its 90 s, and the archive fallback, then capped at
 * 60 s in total, was still downloading the 15 MB universe index (Get:27 of ~30) when it was killed. The graduated
 * step failed the bake on a link that was slow but moving. A stall bound tells a hang from a slow link; a total
 * cap does not.
 */
const ARCHIVE_SOURCES_BASE64 = "VHlwZXM6IGRlYgpVUklzOiBodHRwOi8vYXJjaGl2ZS51YnVudHUuY29tL3VidW50dS8KU3VpdGVzOiBub2JsZSBub2JsZS11cGRhdGVzIG5vYmxlLWJhY2twb3J0cwpDb21wb25lbnRzOiBtYWluIHJlc3RyaWN0ZWQgdW5pdmVyc2UgbXVsdGl2ZXJzZQpTaWduZWQtQnk6IC91c3Ivc2hhcmUva2V5cmluZ3MvdWJ1bnR1LWFyY2hpdmUta2V5cmluZy5ncGcKClR5cGVzOiBkZWIKVVJJczogaHR0cDovL3NlY3VyaXR5LnVidW50dS5jb20vdWJ1bnR1LwpTdWl0ZXM6IG5vYmxlLXNlY3VyaXR5CkNvbXBvbmVudHM6IG1haW4gcmVzdHJpY3RlZCB1bml2ZXJzZSBtdWx0aXZlcnNlClNpZ25lZC1CeTogL3Vzci9zaGFyZS9rZXlyaW5ncy91YnVudHUtYXJjaGl2ZS1rZXlyaW5nLmdwZwo=";

/**
 * `archiveOnly`: skip the dated snapshot and read the public archive at once (the archive branch below, with its
 * message). For an install that needs the base's current versions, which a snapshot older than the base lacks
 * (bake.ts installGraduated's fallback).
 */
export function aptUpdateCommand(options: { aptArgs?: string; log: string; sources: string; saved: string; archiveOnly?: boolean }): string {
  const aptGet = options.aptArgs ? `apt-get ${options.aptArgs}` : "apt-get";
  if (options.archiveOnly) {
    return [
      "apt_update_ok=0;",
      `echo 'apt-update: archive only; reading archive.ubuntu.com/security.ubuntu.com' > ${options.log};`,
      `cp ${options.sources} ${options.saved};`,
      `printf %s ${ARCHIVE_SOURCES_BASE64} | base64 -d > ${options.sources};`,
      `if timeout 300s ${aptGet} -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 update -q --error-on=any >>${options.log} 2>&1; then apt_update_ok=1; else echo "apt-update: archive update failed (exit $?)" >> ${options.log}; fi;`,
      `if [ "$apt_update_ok" -ne 1 ]; then tail -30 ${options.log}; exit 1; fi`,
    ].join(" ");
  }
  return [
    "apt_update_ok=0;",
    `probe_url="$(awk '/^URIs:/{u=$2} /^Suites:/{s=$2} END{sub(/\\/$/, "", u); print u "/dists/" s "/InRelease"}' ${options.sources})";`,
    `if curl -fsS -o /dev/null -r 0-0 -m 20 "$probe_url" >${options.log} 2>&1; then mirror_up=1; else mirror_up=0; echo "apt-update: probe $probe_url failed" >> ${options.log}; fi;`,
    `if [ "$mirror_up" -eq 1 ]; then if timeout 90s ${aptGet} update -q --error-on=any >${options.log} 2>&1; then apt_update_ok=1; else echo "apt-update: snapshot update failed (exit $?)" >> ${options.log}; fi; fi;`,
    "if [ \"$apt_update_ok\" -eq 0 ]; then",
    `  echo 'apt-update: snapshot mirror unavailable; falling back to archive.ubuntu.com/security.ubuntu.com' | tee -a ${options.log};`,
    `  cp ${options.sources} ${options.saved};`,
    `  printf %s ${ARCHIVE_SOURCES_BASE64} | base64 -d > ${options.sources};`,
    `  if timeout 300s ${aptGet} -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 update -q --error-on=any >>${options.log} 2>&1; then apt_update_ok=1; else echo "apt-update: archive update failed (exit $?)" >> ${options.log}; fi;`,
    "fi;",
    `if [ "$apt_update_ok" -ne 1 ]; then tail -30 ${options.log}; exit 1; fi`,
  ].join(" ");
}
