#!/usr/bin/env bash
# nightly.yml: this job's steps call gh. A gh already on PATH is kept. Otherwise the job takes the pinned
# gh release from github.com/cli/cli, checked against its sha256 and unpacked into $RUNNER_TEMP: no
# Homebrew, apt or sudo, so a runner that lost gh does not wait on a package manager or drift to whatever
# version it serves. Only when that fails does the old route run: Homebrew on a Mac (/opt/homebrew/bin); on
# Linux the gh .deb from the distro or cli.github.com's apt repo, fetched with `apt-get download` and unpacked
# with `dpkg-deb -x` into $RUNNER_TEMP. The Linux route calls no sudo: an owned cmux-need-secret* runner's
# user has none by design (cmux tests/test_ci_owned_linux_secret_jobs_no_sudo.py). Fail loudly if none works.
set -uo pipefail
command -v gh >/dev/null && exit 0

# The pin: gh v2.105.0 (2026-11-17, adds `gh event listen`), sha256 from its gh_2.105.0_checksums.txt.
GH_PIN_VERSION=2.105.0
file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
pinned_gh() {
  local asset sum
  case "$(uname -s)/$(uname -m)" in
    Darwin/arm64) asset="gh_${GH_PIN_VERSION}_macOS_arm64.zip" sum=2a5d03103ae444927383b93d9ffd65579a26e2eb900ce1cf11f55258d5319ded ;;
    Darwin/x86_64) asset="gh_${GH_PIN_VERSION}_macOS_amd64.zip" sum=23602cbccbbdc6285a8520745b714cb927ce2ca621779373c2a20cd8e33fda66 ;;
    Linux/x86_64) asset="gh_${GH_PIN_VERSION}_linux_amd64.tar.gz" sum=79e7ab5db738c48777b696e374f8b428f0647debfb424f44d2f426370407fe2f ;;
    Linux/aarch64 | Linux/arm64) asset="gh_${GH_PIN_VERSION}_linux_arm64.tar.gz" sum=b1278c75107423d818f1937fd92cafc9e5e9b606631568f68d7fb816f5885a02 ;;
    *) return 1 ;;
  esac
  command -v curl >/dev/null 2>&1 || return 1
  # GH_PIN_URL and GH_PIN_SHA256 exist for the tests (tests/test_nightly_owned_minis_only.py).
  local url="${GH_PIN_URL:-https://github.com/cli/cli/releases/download/v${GH_PIN_VERSION}/$asset}"
  sum="${GH_PIN_SHA256:-$sum}"
  local dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/pinned-gh-$GH_PIN_VERSION"
  local prism_helper="$(dirname "$0")/../gh_cli_prism_cache.py"
  if [ -f "$prism_helper" ] && command -v python3 >/dev/null 2>&1; then
    if python3 -I "$prism_helper" restore --version "$GH_PIN_VERSION" --asset "$asset" --archive-sha256 "$sum" --bin-dir "$dir/bin" >/dev/null 2>&1         && "$dir/bin/gh" --version >/dev/null 2>&1; then
      [ -n "${GITHUB_PATH:-}" ] && echo "$dir/bin" >> "$GITHUB_PATH"
      echo "gh $GH_PIN_VERSION from Prism CAS ($asset) in $dir/bin"
      return 0
    fi
  fi
  rm -rf "$dir" && mkdir -p "$dir/unpacked" "$dir/bin" || return 1
  # With the job's token (GH_PIN_TOKEN from the step), through the API: the Macs get 403 on anonymous
  # release downloads (scripts/ci/github-release-download.sh; without it, curl as before).
  local fetch="$(dirname "$0")/../github-release-download.sh"
  { [ -f "$fetch" ] && GH_DOWNLOAD_TOKEN="${GH_PIN_TOKEN:-}" bash "$fetch" "$url" "$dir/$asset" \
      --connect-timeout 10 --max-time 120 --retry 3 --retry-all-errors; } ||
  { [ ! -f "$fetch" ] && curl -fsSL --connect-timeout 10 --max-time 120 --retry 3 --retry-all-errors -o "$dir/$asset" "$url"; } || {
    echo "::warning title=Pinned gh::could not download $url"; return 1; }
  local actual
  actual="$(file_sha256 "$dir/$asset")"
  if [ "$actual" != "$sum" ]; then
    echo "::warning title=Pinned gh::$asset has sha256 $actual, not the pinned $sum; not using it"
    rm -rf "$dir"
    return 1
  fi
  case "$asset" in
    *.zip) unzip -q "$dir/$asset" -d "$dir/unpacked" ;;
    *) tar -xzf "$dir/$asset" -C "$dir/unpacked" ;;
  esac || return 1
  local name="${asset%.zip}"
  mv "$dir/unpacked/${name%.tar.gz}/bin/gh" "$dir/bin/gh" && "$dir/bin/gh" --version >/dev/null 2>&1 || return 1
  if [ -f "$prism_helper" ] && command -v python3 >/dev/null 2>&1; then
    python3 -I "$prism_helper" store --version "$GH_PIN_VERSION" --asset "$asset" --archive-sha256 "$sum" --bin-dir "$dir/bin" >/dev/null 2>&1 || true
  fi
  [ -n "${GITHUB_PATH:-}" ] && echo "$dir/bin" >> "$GITHUB_PATH"
  echo "gh $GH_PIN_VERSION from the pinned, sha256-checked release ($asset) in $dir/bin"
}
pinned_gh && exit 0

# Linux, no root: `apt-get download` writes the .deb to the current directory as any user, and `dpkg-deb -x`
# unpacks it anywhere. First the runner's own apt lists (the distro's gh); then cli.github.com's repo, read
# through a private sources list, lists and cache in $RUNNER_TEMP, so nothing under /etc or /var is written.
user_deb_gh() {
  command -v apt-get >/dev/null 2>&1 || return 1
  local dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/apt-gh"
  rm -rf "$dir" && mkdir -p "$dir/debs" "$dir/root" "$dir/parts" "$dir/lists/partial" "$dir/cache/archives/partial" ||
    return 1
  if ! (cd "$dir/debs" && apt-get download -q gh); then
    local keyring="$dir/githubcli-archive-keyring.gpg"
    local apt_opts=(-o "Dir::Etc::SourceList=$dir/sources.list" -o "Dir::Etc::SourceParts=$dir/parts"
      -o "Dir::State::Lists=$dir/lists" -o "Dir::Cache=$dir/cache" -o Debug::NoLocking=1)
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o "$keyring" &&
      echo "deb [arch=$(dpkg --print-architecture) signed-by=$keyring] https://cli.github.com/packages stable main" \
        > "$dir/sources.list" &&
      apt-get "${apt_opts[@]}" update -q &&
      (cd "$dir/debs" && apt-get "${apt_opts[@]}" download -q gh) || return 1
  fi
  local deb
  command -v dpkg-deb >/dev/null 2>&1 || return 1
  for deb in "$dir"/debs/gh_*.deb; do [ -f "$deb" ] && dpkg-deb -x "$deb" "$dir/root" || return 1; done
  "$dir/root/usr/bin/gh" --version >/dev/null 2>&1 || return 1
  export PATH="$dir/root/usr/bin:$PATH"
  [ -n "${GITHUB_PATH:-}" ] && echo "$dir/root/usr/bin" >> "$GITHUB_PATH"
  echo "gh from $(basename "$deb"), unpacked without root in $dir/root/usr/bin"
}

if [ "$(uname -s)" = Darwin ]; then
  brew=$(command -v brew || echo /opt/homebrew/bin/brew)
  HOMEBREW_NO_AUTO_UPDATE=1 "$brew" install gh
  if ! command -v gh >/dev/null && [ -x /opt/homebrew/bin/gh ] && [ -n "${GITHUB_PATH:-}" ]; then
    echo /opt/homebrew/bin >> "$GITHUB_PATH"
    exit 0
  fi
else
  user_deb_gh || echo "::warning title=apt gh::no gh .deb from the distro or cli.github.com could be unpacked"
fi
command -v gh >/dev/null && exit 0
echo "::error title=No GitHub CLI::gh is not on this runner and could not be installed; this job's gh calls would fail"
exit 1
