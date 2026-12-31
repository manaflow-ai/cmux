#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELOAD_ORIGINAL_ARGS=("$@")
# shellcheck source=scripts/lib/mobile-attach.sh
source "$SCRIPT_DIR/lib/mobile-attach.sh"
# shellcheck source=scripts/lib/dev-secrets.sh
source "$SCRIPT_DIR/lib/dev-secrets.sh"
# shellcheck source=scripts/lib/stop-app-instances.sh
source "$SCRIPT_DIR/lib/stop-app-instances.sh"
# shellcheck source=lib/cmux-dev-shim-install
source "$SCRIPT_DIR/lib/cmux-dev-shim-install"
# shellcheck source=scripts/lib/swiftpm-seed.sh
source "$SCRIPT_DIR/lib/swiftpm-seed.sh"
# shellcheck source=scripts/lib/dev-sign-identity.sh
source "$SCRIPT_DIR/lib/dev-sign-identity.sh"
# shellcheck source=scripts/lib/reload-log-path.sh
source "$SCRIPT_DIR/lib/reload-log-path.sh"

APP_NAME="cmux DEV"
BUNDLE_ID="com.cmuxterm.app.debug"
BASE_APP_NAME="cmux DEV"
# The configuration xcodebuild builds and the app it produces (Release: cmux.app).
BUILD_CONFIGURATION="Debug"
# --config bench: Release optimization with the debug control surface compiled in (BENCH_HOOKS=1).
BENCH_HOOKS=0
# 1 when the last configuration flag was --release (the fleet's `cmux-ci build cmux --release`), not --config: a dogfood
# tag then builds bench (scripts/cmux-next/cmux-next.dogfood.conf).
RELEASE_FLAG=0
PRODUCT_APP_NAME="$BASE_APP_NAME"
DERIVED_DATA=""
NAME_SET=0
BUNDLE_SET=0
DERIVED_SET=0
# 1: build only this Mac's architecture, 0: the configuration's own (Release is universal); empty until the
# flags and environment are read (--native-arch, CMUX_RELOAD_NATIVE_ARCH, a fleet measurement step).
NATIVE_ARCH=""
TAG=""
LAUNCH=0
NO_LIVE_CODE=0
BUILD_ONLY=0
RAW=0
# 1: a tagged Debug --launch loads its web UI from this checkout's dev server (--no-live-web: 0).
LIVE_WEB="${CMUX_RELOAD_LIVE_WEB:-1}"
LIVE_WEB_URL=""
KEEP_APP=""
CMUX_DEBUG_LOG=""
CMUX_DEV_PORT=""
CMUX_DEV_PORT_END=""
CMUX_DEV_PORT_RANGE=""
CMUX_DEV_ORIGIN=""
CMUX_DEV_API_BASE_URL_VALUE=""
CMUX_AUTH_WWW_ORIGIN_VALUE=""
CMUX_WWW_ORIGIN_VALUE=""
PROD_AUTH=0
AUTH_CREDENTIALS_FILE=""
AUTH_PROFILE=""
AUTH_EXPECTED_ACCOUNT=""
CLI_PATH=""
NO_GLOBAL_CLI_LINKS="${CMUX_RELOAD_NO_GLOBAL_CLI_LINKS:-0}"
# A fleet CI step (the worker sets CI_SHARED_CACHE_DIR) shares /tmp with other GUI accounts on the Mac: the global CLI
# links and last-* pointers there are one account's, so the next account's step died on "Permission denied" (scale
# fixture). Such a step publishes none unless CMUX_RELOAD_NO_GLOBAL_CLI_LINKS=0 says so.
if [[ -z "${CMUX_RELOAD_NO_GLOBAL_CLI_LINKS:-}" && -n "${CI_SHARED_CACHE_DIR:-${CMUX_CI_CACHE_DIR:-}}" ]]; then
  NO_GLOBAL_CLI_LINKS=1
fi
# Matches CmuxStateDirectory (non-TCC ~/.local/state/cmux) where the app/CLI now
# read the last-socket-path markers (https://github.com/manaflow-ai/cmux/issues/5146).
# Resolve the real account home via getpwuid (the same syscall
# homeDirectoryForCurrentUser uses) rather than $HOME, which a shell can override.
# perl ships with macOS and returns the full home path even when it contains spaces;
# `dscl ... | awk` mis-parses such paths because dscl wraps a value with spaces onto
# a second line. `|| true` keeps the lookup from aborting the script under
# `set -euo pipefail`; an empty result falls back to $HOME.
_cmux_account_home="$(perl -e 'print((getpwuid($<))[7])' 2>/dev/null || true)"
LAST_SOCKET_PATH_DIR="${_cmux_account_home:-$HOME}/.local/state/cmux"
LEGACY_SOCKET_PATH_DIR="${_cmux_account_home:-$HOME}/Library/Application Support/cmux"
SWIFT_FRONTEND_WORKAROUND=0
XCODEBUILD_STARTED=0
XCODEBUILD_OUTPUT_VALID=0
XCODEBUILD_CLEANED_OUTPUTS=0
CAN_PUBLISH_RELOAD_STATE=1
RELOAD_PUBLICATION_SKIP_REASON=""

reload_cleanup_tag_state_with_lock() {
  local socket_path="$1"
  local slug="$2"
  local marker_path="$3"
  local legacy_marker_path="$4"
  local tmp_marker="$5"
  local pointer_path="$6"
  local publish_socket_path="${7:-}"
  local publish_cli_path="${8:-}"
  local lock_path="${socket_path}.lock"
  perl -MFcntl=:DEFAULT -MFcntl=:flock -MSocket -MIO::Select -MFile::Basename=dirname -MFile::Temp=tempfile -MErrno=EEXIST,ECONNREFUSED,ENOENT,EAGAIN,EWOULDBLOCK,EINPROGRESS,EALREADY,EISCONN -e '
    my ($socket_path, $lock_path, $slug, @discovery_paths) = @ARGV;
    my ($publish_socket_path, $publish_cli_path) = ("", "");
    if (@discovery_paths >= 6) {
      $publish_cli_path = pop @discovery_paths;
      $publish_socket_path = pop @discovery_paths;
    }
    my $pointer_path = pop @discovery_paths;
    my $pointer_lock_path = "${pointer_path}.lock";
    my $created_lock = 0;
    my $fh;

    sub current_path_matches_handle {
      my ($path, $before) = @_;
      my @after = lstat($path);
      return @after && $before->[0] == $after[0] && $before->[1] == $after[1];
    }

    sub unlink_created_lock {
      my ($path, $handle_stat, $created) = @_;
      unlink($path) if $created && current_path_matches_handle($path, $handle_stat);
    }

    sub read_owned_discovery_file {
      my ($path) = @_;
      sysopen(my $read_fh, $path, O_RDONLY | O_NOFOLLOW) or return;
      my @identity = stat($read_fh);
      unless (@identity && (($identity[2] & 0170000) == 0100000)
          && $identity[4] == $< && $identity[3] == 1
          && $identity[7] >= 0 && $identity[7] <= 4096) {
        close($read_fh);
        return;
      }
      my $value = "";
      my $count = sysread($read_fh, $value, 4097);
      close($read_fh);
      return unless defined($count) && $count <= 4096;
      $value =~ s/^\s+|\s+$//g;
      return (\@identity, $value);
    }

    sub clear_matching_discovery_file {
      my ($path, $expected, $is_suffix) = @_;
      my ($before, $value) = read_owned_discovery_file($path);
      return 1 unless $before;
      my $matches = $is_suffix
        ? length($value) >= length($expected) && substr($value, -length($expected)) eq $expected
        : $value eq $expected;
      return 1 unless $matches;

      my ($after, $current) = read_owned_discovery_file($path);
      return 0 unless $after && $before->[0] == $after->[0] && $before->[1] == $after->[1];
      my $still_matches = $is_suffix
        ? length($current) >= length($expected) && substr($current, -length($expected)) eq $expected
        : $current eq $expected;
      return 0 unless $still_matches;
      return unlink($path) || $! == ENOENT;
    }

    sub socket_is_live_or_unknown {
      my ($path) = @_;
      return 0 unless -S $path;
      socket(my $probe, PF_UNIX, SOCK_STREAM, 0) or return 1;
      my $flags = fcntl($probe, F_GETFL, 0);
      return 1 unless defined($flags) && fcntl($probe, F_SETFL, $flags | O_NONBLOCK);
      if (connect($probe, sockaddr_un($path))) {
        close($probe);
        return 1;
      }
      my $connect_error = 0 + $!;
      unless ($connect_error == EINPROGRESS || $connect_error == EALREADY
          || $connect_error == EAGAIN || $connect_error == EWOULDBLOCK) {
        close($probe);
        return ($connect_error == ECONNREFUSED || $connect_error == ENOENT) ? 0 : 1;
      }
      my $selector = IO::Select->new($probe);
      my @ready = $selector->can_write(2);
      unless (@ready) {
        close($probe);
        return 1;
      }
      my $error_bytes = getsockopt($probe, SOL_SOCKET, SO_ERROR);
      unless (defined($error_bytes)) {
        close($probe);
        return 1;
      }
      my $socket_error = unpack("i", $error_bytes);
      close($probe);
      return 1 if $socket_error == 0 || $socket_error == EISCONN;
      return 0 if $socket_error == ECONNREFUSED || $socket_error == ENOENT;
      return 1;
    }

    sub write_discovery_file {
      my ($path, $value) = @_;
      return 0 unless defined($value) && length($value) <= 4095 && $value !~ /[\r\n\0]/;
      my $directory = dirname($path);
      return 0 unless -d $directory;
      my @target = lstat($path);
      if (@target) {
        return 0 unless (($target[2] & 0170000) == 0100000)
            && $target[4] == $< && $target[3] == 1;
      } elsif ($! != ENOENT) {
        return 0;
      }
      my ($temporary_fh, $temporary_path) = eval {
        tempfile(".cmux-discovery.XXXXXX", DIR => $directory, UNLINK => 0)
      };
      return 0 unless $temporary_fh && $temporary_path;
      my $ok = print {$temporary_fh} $value, "\n";
      $ok = 0 unless close($temporary_fh);
      unless ($ok && rename($temporary_path, $path)) {
        unlink($temporary_path);
        return 0;
      }
      return 1;
    }

    sub acquire_owned_file_lock {
      my ($path) = @_;
      my $lock_fh;
      for (1 .. 3) {
        if (sysopen($lock_fh, $path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0600)) {
          last;
        }
        return unless $! == EEXIST;
        if (sysopen($lock_fh, $path, O_RDWR | O_NOFOLLOW)) {
          last;
        }
        return unless $! == ENOENT;
      }
      return unless $lock_fh;

      my @handle_identity = stat($lock_fh);
      unless (@handle_identity && (($handle_identity[2] & 0170000) == 0100000)
          && $handle_identity[4] == $< && $handle_identity[3] == 1) {
        close($lock_fh);
        return;
      }
      my $locked = eval {
        local $SIG{ALRM} = sub { die "pointer lock timeout\n" };
        alarm 10;
        my $result = flock($lock_fh, LOCK_EX);
        alarm 0;
        $result;
      };
      alarm 0;
      unless ($locked) {
        close($lock_fh);
        return;
      }

      my @path_identity = lstat($path);
      unless (@path_identity && $path_identity[0] == $handle_identity[0]
          && $path_identity[1] == $handle_identity[1]) {
        flock($lock_fh, LOCK_UN);
        close($lock_fh);
        return;
      }
      return $lock_fh;
    }

    # Claim the lock inode before unlinking anything. If a replacement listener
    # follows the same protocol, either it owns this lock or we do; there is no
    # unlocked unlink window between the liveness check and cleanup.
    if (sysopen($fh, $lock_path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0600)) {
      $created_lock = 1;
    } elsif ($! == EEXIST && sysopen($fh, $lock_path, O_RDWR | O_NOFOLLOW)) {
      $created_lock = 0;
    } else {
      exit 1;
    }

    my @lock_stat = stat($fh);
    unless (@lock_stat && (($lock_stat[2] & 0170000) == 0100000)
        && $lock_stat[4] == $< && $lock_stat[3] == 1
        && flock($fh, LOCK_EX | LOCK_NB)) {
      close($fh);
      unlink($lock_path) if $created_lock;
      exit 1;
    }

    # The non-blocking probe has a bounded poll deadline. A timeout or any
    # indeterminate result protects the path; only ECONNREFUSED/ENOENT prove
    # that the listener is stale. Age and inode timestamps are never consulted.
    if (socket_is_live_or_unknown($socket_path)) {
      unlink_created_lock($lock_path, \@lock_stat, $created_lock);
      flock($fh, LOCK_UN);
      close($fh);
      exit 1;
    }

    # Remove only a current-user socket inode. A regular file, symlink, or
    # foreign-owned node is protected even when no listener answers.
    my @socket_stat = lstat($socket_path);
    if (@socket_stat) {
      unless (($socket_stat[2] & 0170000) == 0140000 && $socket_stat[4] == $<
          && $socket_stat[3] == 1) {
        unlink_created_lock($lock_path, \@lock_stat, $created_lock);
        flock($fh, LOCK_UN);
        close($fh);
        exit 1;
      }
      my @current_socket_stat = lstat($socket_path);
      if (@current_socket_stat && $current_socket_stat[0] == $socket_stat[0]
          && $current_socket_stat[1] == $socket_stat[1]) {
        unlink($socket_path) or do {
          flock($fh, LOCK_UN);
          close($fh);
          exit 1;
        };
      }
    }

    # Marker cleanup and (for a successful tagged reload) marker publication
    # stay inside the same lock ownership window. A replacement listener cannot
    # publish new state until every conditional removal and write has finished.
    if (length($publish_socket_path)) {
      unless (write_discovery_file($discovery_paths[0], $publish_socket_path)
          && write_discovery_file($discovery_paths[2], $publish_socket_path)
          && clear_matching_discovery_file($discovery_paths[1], $socket_path, 0)) {
        flock($fh, LOCK_UN);
        close($fh);
        exit 1;
      }
    } else {
      for my $marker (@discovery_paths) {
        unless (clear_matching_discovery_file($marker, $socket_path, 0)) {
          flock($fh, LOCK_UN);
          close($fh);
          exit 1;
        }
      }
    }
    # The pointer is global across tags, so its own persistent lock must cover
    # the final ownership check and unlink. A per-tag socket lock alone cannot
    # exclude another tag publishing a replacement pointer.
    my $pointer_lock_fh = acquire_owned_file_lock($pointer_lock_path);
    unless ($pointer_lock_fh) {
      flock($fh, LOCK_UN);
      close($fh);
      exit 1;
    }
    my $cli_suffix = "/cmux DEV ${slug}.app/Contents/Resources/bin/cmux";
    my $pointer_ok = length($publish_cli_path)
      ? write_discovery_file($pointer_path, $publish_cli_path)
      : clear_matching_discovery_file($pointer_path, $cli_suffix, 1);
    unless ($pointer_ok) {
      flock($pointer_lock_fh, LOCK_UN);
      close($pointer_lock_fh);
      flock($fh, LOCK_UN);
      close($fh);
      exit 1;
    }
    flock($pointer_lock_fh, LOCK_UN);
    close($pointer_lock_fh);

    # Do not unlink a lock pathname that was replaced while we held the old
    # inode. This also handles a listener that intentionally recreated its lock.
    my @current_lock_stat = lstat($lock_path);
    if (@current_lock_stat && $current_lock_stat[0] == $lock_stat[0]
        && $current_lock_stat[1] == $lock_stat[1]) {
      unlink($lock_path) or do {
        flock($fh, LOCK_UN);
        close($fh);
        exit 1;
      };
    }
    flock($fh, LOCK_UN);
    close($fh);
    exit 0;
  ' "$socket_path" "$lock_path" "$slug" "$marker_path" "$legacy_marker_path" "$tmp_marker" "$pointer_path" "$publish_socket_path" "$publish_cli_path" >/dev/null 2>&1
}

derive_socket_marker_names() {
  local bundle_id="${1:-}"
  local tag_slug="${2:-}"
  local variant_slug=""

  # Keep this table in lockstep with SocketPathMarkerFiles.variant. In
  # particular, an identifier that is not one of the known cmux flavors is
  # stable (rather than an implicitly-tagged dev build), and an empty suffix
  # uses the unscoped nightly/rc/staging/dev marker name.
  bundle_id="$(printf '%s' "$bundle_id" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  CMUX_RELOAD_MARKER_NAME="last-socket-path"
  CMUX_RELOAD_TMP_MARKER="/tmp/cmux-last-socket-path"
  case "$bundle_id" in
    com.cmuxterm.app.nightly)
      CMUX_RELOAD_MARKER_NAME="nightly-last-socket-path"
      CMUX_RELOAD_TMP_MARKER="/tmp/cmux-nightly-last-socket-path"
      ;;
    com.cmuxterm.app.nightly.*)
      variant_slug="$(sanitize_path "${bundle_id#com.cmuxterm.app.nightly.}")"
      if [[ -n "$variant_slug" ]]; then
        CMUX_RELOAD_MARKER_NAME="nightly-${variant_slug}-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-nightly-${variant_slug}-last-socket-path"
      else
        CMUX_RELOAD_MARKER_NAME="nightly-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-nightly-last-socket-path"
      fi
      ;;
    com.cmuxterm.app.rc)
      CMUX_RELOAD_MARKER_NAME="rc-last-socket-path"
      CMUX_RELOAD_TMP_MARKER="/tmp/cmux-rc-last-socket-path"
      ;;
    com.cmuxterm.app.rc.*)
      variant_slug="$(sanitize_path "${bundle_id#com.cmuxterm.app.rc.}")"
      if [[ -n "$variant_slug" ]]; then
        CMUX_RELOAD_MARKER_NAME="rc-${variant_slug}-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-rc-${variant_slug}-last-socket-path"
      else
        CMUX_RELOAD_MARKER_NAME="rc-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-rc-last-socket-path"
      fi
      ;;
    com.cmuxterm.app.staging)
      CMUX_RELOAD_MARKER_NAME="staging-last-socket-path"
      CMUX_RELOAD_TMP_MARKER="/tmp/cmux-staging-last-socket-path"
      ;;
    com.cmuxterm.app.staging.*)
      variant_slug="$(sanitize_path "${bundle_id#com.cmuxterm.app.staging.}")"
      if [[ -n "$variant_slug" ]]; then
        CMUX_RELOAD_MARKER_NAME="staging-${variant_slug}-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-staging-${variant_slug}-last-socket-path"
      else
        CMUX_RELOAD_MARKER_NAME="staging-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-staging-last-socket-path"
      fi
      ;;
    com.cmuxterm.app.debug)
      variant_slug="$(sanitize_path "$tag_slug")"
      if [[ -n "$variant_slug" ]]; then
        CMUX_RELOAD_MARKER_NAME="dev-${variant_slug}-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-dev-${variant_slug}-last-socket-path"
      else
        CMUX_RELOAD_MARKER_NAME="dev-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-dev-last-socket-path"
      fi
      ;;
    com.cmuxterm.app.debug.*)
      variant_slug="$(sanitize_path "${bundle_id#com.cmuxterm.app.debug.}")"
      if [[ -n "$variant_slug" ]]; then
        CMUX_RELOAD_MARKER_NAME="dev-${variant_slug}-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-dev-${variant_slug}-last-socket-path"
      else
        CMUX_RELOAD_MARKER_NAME="dev-last-socket-path"
        CMUX_RELOAD_TMP_MARKER="/tmp/cmux-dev-last-socket-path"
      fi
      ;;
  esac
}

cleanup_stale_tag_state() {
  local slug="$1"
  local socket_path="${2:-/tmp/cmux-debug-${slug}.sock}"
  local publish_socket_path="${3:-}"
  local publish_cli_path="${4:-}"
  derive_socket_marker_names "${BUNDLE_ID:-}" "$slug"
  local marker_name="$CMUX_RELOAD_MARKER_NAME"
  local tmp_marker="$CMUX_RELOAD_TMP_MARKER"
  local marker_path="${LAST_SOCKET_PATH_DIR}/${marker_name}"
  local legacy_marker_path="${LEGACY_SOCKET_PATH_DIR}/${marker_name}"

  # The Perl transaction performs the liveness probe after acquiring the tag
  # lock, so validation, stale-node removal, and publication share one owner.
  local pointer_path="/tmp/cmux-last-cli-path"
  if [[ -n "$publish_socket_path" ]]; then
    mkdir -p "$LAST_SOCKET_PATH_DIR" || return 1
  fi
  reload_cleanup_tag_state_with_lock \
    "$socket_path" \
    "$slug" \
    "$marker_path" \
    "$legacy_marker_path" \
    "$tmp_marker" \
    "$pointer_path" \
    "$publish_socket_path" \
    "$publish_cli_path"
}

cleanup_stale_cli_pointer_target() {
  local pointer_path="/tmp/cmux-last-cli-path"
  [[ -f "$pointer_path" && ! -L "$pointer_path" ]] || return 0
  local cli_path=""
  cli_path="$(LC_ALL=C /usr/bin/head -c 4097 "$pointer_path" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
  (( ${#cli_path} <= 4096 )) || return 0
  [[ -n "$cli_path" ]] || return 0
  local bundle_path=""
  case "$cli_path" in
    */Contents/Resources/bin/cmux)
      bundle_path="${cli_path%/Contents/Resources/bin/cmux}"
      ;;
    *)
      return 0
      ;;
  esac
  local app_name="${bundle_path##*/}"
  app_name="${app_name%.app}"
  [[ "$app_name" == "cmux DEV "* ]] || return 0
  local slug="${app_name#cmux DEV }"
  [[ "$slug" =~ ^[A-Za-z0-9_-]+$ ]] || return 0
  local socket_path=""
  if [[ -x /usr/libexec/PlistBuddy && -f "$bundle_path/Contents/Info.plist" ]]; then
    socket_path="$(/usr/libexec/PlistBuddy -c 'Print :LSEnvironment:CMUX_SOCKET_PATH' "$bundle_path/Contents/Info.plist" 2>/dev/null || true)"
  fi
  socket_path="$(printf '%s' "$socket_path" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  cleanup_stale_tag_state "$slug" "${socket_path:-/tmp/cmux-debug-${slug}.sock}"
}

wait_for_tag_socket_lock_release() {
  local socket_path="$1"
  local lock_path="${socket_path}.lock"
  if ! command -v perl >/dev/null 2>&1; then
    RELOAD_PUBLICATION_SKIP_REASON="socket lock wait unavailable because perl was not found"
    return 1
  fi

  local wait_status=0
  if perl -MFcntl=:DEFAULT -MFcntl=:flock -MErrno=ENOENT -e '
    my ($lock_path) = @ARGV;
    sysopen(my $fh, $lock_path, O_RDWR | O_NOFOLLOW) or exit($! == ENOENT ? 0 : 4);
    my @before = stat($fh);
    exit 3 unless @before && (($before[2] & 0170000) == 0100000)
        && $before[4] == $< && $before[3] == 1;
    $SIG{ALRM} = sub { exit 2 };
    alarm 10;
    flock($fh, LOCK_EX) or exit 4;
    alarm 0;
    my @after = lstat($lock_path);
    # A clean app stop unlinks the lock pathname before releasing this inode.
    # Absence therefore proves teardown completed; a different inode means a
    # replacement instance claimed the tag and must block publication.
    exit 3 if !@after && $! != ENOENT;
    exit 3 if @after && ($before[0] != $after[0] || $before[1] != $after[1]);
    flock($fh, LOCK_UN);
    close($fh);
    exit 0;
  ' "$lock_path" >/dev/null 2>&1; then
    return 0
  else
    wait_status=$?
  fi

  case "$wait_status" in
    2) RELOAD_PUBLICATION_SKIP_REASON="timed out waiting for the previous tag socket lock to be released" ;;
    3) RELOAD_PUBLICATION_SKIP_REASON="tag socket lock identity changed while waiting for teardown" ;;
    *) RELOAD_PUBLICATION_SKIP_REASON="could not acquire the previous tag socket lock (status ${wait_status})" ;;
  esac
  return 1
}

should_skip_ghostty_cli_helper_zig_build() {
  [[ "${CMUX_SKIP_ZIG_BUILD:-}" == "1" ]]
}

select_cmux_shim_target() {
  local app_cli_dir="/Applications/cmux.app/Contents/Resources/bin"
  local marker="cmux dev shim (managed by scripts/reload.sh)"
  local target=""
  local path_entry=""
  local candidate=""

  IFS=':' read -r -a path_entries < <(printf '%s\n' "${PATH:-}")
  for path_entry in "${path_entries[@]}"; do
    [[ -z "$path_entry" ]] && continue
    # PATH may contain a literal ~/ prefix; expand that spelling deliberately.
    # shellcheck disable=SC2088
    if [[ "$path_entry" == "~/"* ]]; then
      path_entry="$HOME/${path_entry:2}"
    fi
    if [[ "$path_entry" == "$app_cli_dir" ]]; then
      break
    fi
    [[ -d "$path_entry" && -w "$path_entry" ]] || continue
    candidate="$path_entry/cmux"
    if [[ ! -e "$candidate" ]]; then
      target="$candidate"
      break
    fi
    if [[ -f "$candidate" ]] && grep -q "$marker" "$candidate" 2>/dev/null; then
      target="$candidate"
      break
    fi
  done

  if [[ -n "$target" ]]; then
    echo "$target"
    return 0
  fi

  # Fallback for PATH layouts where app CLI isn't listed or no earlier entries were writable.
  for path_entry in /opt/homebrew/bin /usr/local/bin "$HOME/.local/bin" "$HOME/bin"; do
    [[ -d "$path_entry" && -w "$path_entry" ]] || continue
    candidate="$path_entry/cmux"
    if [[ ! -e "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
    if [[ -f "$candidate" ]] && grep -q "$marker" "$candidate" 2>/dev/null; then
      echo "$candidate"
      return 0
    fi
  done

  return 1
}

publish_reload_cli_links() {
  local cli_path="$1"
  if [[ ! -x "$cli_path" ]]; then
    return 0
  fi
  if [[ "$NO_GLOBAL_CLI_LINKS" == "1" ]]; then
    return 0
  fi

  ln -sfn "$cli_path" /tmp/cmux-cli || true

  # Stable shim that always follows the last reload-selected dev CLI.
  DEV_CLI_SHIM="$HOME/.local/bin/cmux-dev"
  write_dev_cli_shim "$DEV_CLI_SHIM" "/Applications/cmux.app/Contents/Resources/bin/cmux"

  CMUX_SHIM_TARGET="$(select_cmux_shim_target || true)"
  if [[ -n "${CMUX_SHIM_TARGET:-}" ]]; then
    write_dev_cli_shim "$CMUX_SHIM_TARGET" "/Applications/cmux.app/Contents/Resources/bin/cmux"
  fi
}

publish_reload_cli_path() {
  local cli_path="$1"
  if [[ ! -x "$cli_path" ]]; then
    return 0
  fi
  if [[ "$NO_GLOBAL_CLI_LINKS" == "1" ]]; then
    return 0
  fi

  # Legacy pointer (plans/cmux-next/version-skew.md step 7). The app writes
  # ~/Library/Application Support/cmux-next/last-app-cli at launch (an older
  # build: cmux/last-app-cli), and the dev shim and cleanup-dev-builds.sh
  # read that first. This writer stays for one
  # release only because readers outside this repo still read /tmp: the
  # cmuxterm-hq Tag Opener, local-build-guards and keep-devs.sh, plus app
  # builds older than the app pointer. Remove it once those read last-app-cli.
  reload_write_cli_pointer "/tmp/cmux-last-cli-path" "$cli_path" || return 1
  publish_reload_cli_links "$cli_path"
}

reload_write_cli_pointer() {
  local target="$1"
  local value="$2"

  # The exiting app and every tag reload use this same persistent lock. The
  # pointer rename stays atomic for lock-free readers, while writers/removers
  # cannot invalidate one another between ownership validation and mutation.
  perl -MFcntl=:DEFAULT -MFcntl=:flock -MFile::Basename=dirname -MFile::Temp=tempfile -MErrno=EEXIST,ENOENT -e '
    my ($target, $value) = @ARGV;
    exit 1 if !length($value) || length($value) > 4095 || $value =~ /[\r\n\0]/;
    my $lock_path = "${target}.lock";
    my $lock_fh;
    for (1 .. 3) {
      if (sysopen($lock_fh, $lock_path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0600)) {
        last;
      }
      exit 1 unless $! == EEXIST;
      if (sysopen($lock_fh, $lock_path, O_RDWR | O_NOFOLLOW)) {
        last;
      }
      exit 1 unless $! == ENOENT;
    }
    exit 1 unless $lock_fh;

    my @handle_identity = stat($lock_fh);
    exit 1 unless @handle_identity && (($handle_identity[2] & 0170000) == 0100000)
        && $handle_identity[4] == $< && $handle_identity[3] == 1;
    local $SIG{ALRM} = sub { exit 1 };
    alarm 10;
    flock($lock_fh, LOCK_EX) or exit 1;
    alarm 0;
    my @path_identity = lstat($lock_path);
    exit 1 unless @path_identity && $path_identity[0] == $handle_identity[0]
        && $path_identity[1] == $handle_identity[1];

    my @target_identity = lstat($target);
    if (@target_identity) {
      exit 1 unless (($target_identity[2] & 0170000) == 0100000)
          && $target_identity[4] == $< && $target_identity[3] == 1;
    } else {
      exit 1 unless $! == ENOENT;
    }

    my $directory = dirname($target);
    my ($temporary_fh, $temporary_path) = tempfile(
      ".cmux-discovery.XXXXXX",
      DIR => $directory,
      UNLINK => 0,
    );
    my $ok = print {$temporary_fh} $value, "\n";
    $ok = 0 unless close($temporary_fh);
    unless ($ok && rename($temporary_path, $target)) {
      unlink($temporary_path);
      exit 1;
    }
    flock($lock_fh, LOCK_UN);
    close($lock_fh);
  ' "$target" "$value" >/dev/null 2>&1
}

reload_write_discovery_file() {
  local target="$1"
  local value="$2"
  local directory=""
  directory="$(dirname "$target")" || return 1
  local temporary=""

  # Discovery files are current-user state. Refuse symlinked or foreign-owned
  # targets, and publish through an atomic same-directory rename so an exiting
  # app can never mistake a partially-written replacement for its own marker.
  [[ ! -L "$target" ]] || return 1
  if [[ -e "$target" ]]; then
    local owner=""
    owner="$(stat -c '%u' "$target" 2>/dev/null || stat -f '%u' "$target" 2>/dev/null || echo -1)"
    [[ "$owner" == "$(id -u)" ]] || return 1
  fi
  mkdir -p "$directory" || return 1
  temporary="$(mktemp "$directory/.cmux-discovery.XXXXXX")" || return 1
  if ! (umask 077; printf '%s\n' "$value" > "$temporary"); then
    rm -f -- "$temporary"
    return 1
  fi
  if ! mv -f -- "$temporary" "$target"; then
    rm -f -- "$temporary"
    return 1
  fi
}

usage() {
  cat <<'EOF'
Usage: ./scripts/reload.sh --tag <name> [options]

A web or daemon change needs no build: `cmux app try .` copies your NIGHTLY and
swaps your code into the copy. An agent's reload of such a tree runs that instead
and says so (--raw, or CMUX_RAW=1, builds anyway).

Options:
  --tag <name>           Required. Short tag for parallel builds (e.g., feature-xyz-lol).
                         Sets app name, bundle id, and derived data path unless overridden.
                         After a successful build, terminates any running app with this tag
                         so macOS launches the freshly-built binary on cmd-click or --launch.
  --launch               Launch the app after building. Without this flag, the script
                         builds and prints the app path but does not open it.
  --no-live-web          Launch on the bundled web UI. By default a tagged Debug
                         --launch starts this checkout's webviews dev server in the
                         background while it builds (scripts/cmux-next/dev-live-web.sh,
                         one per checkout) and launches the app pointed at it
                         (CMUX_NEXT_PAGES_DEV_URL, CMUX_NEXT_AGENT_PANE_DEV_URL):
                         a save under webviews/src/ shows in the running app in
                         about a second, no rebuild. Off in fleet steps and CI;
                         CMUX_RELOAD_LIVE_WEB=0 turns it off too.
  --build-only           Build and validate a tagged app without replacing or
                         stopping the running tagged app, daemon, or tag state.
                         Cannot be combined with --launch.
  --keep-app <path>      With --build-only: keep the tagged bundle at <path> instead of
                         deleting it, its LSEnvironment pointing at the tag's installed path
                         (CMUX_RELOAD_INSTALLED_APP, default this derived data's), so it can
                         replace the running tagged app later (live mode,
                         scripts/live-code/live-mode.py). Prints it as the App path.
  --direct-backend       Use the tag's shared GCP dev web stack (scripts/dev-backend.sh,
                         direct Tailscale transport). cmux-next builds default to local
                         backend mode without it, and Cloud is then unavailable.
  --prod-auth            Point this tagged Debug build at production Stack auth
                         and cmux APIs; cmux NEXT launches on the production Cloud
                         (CMUX_NEXT_CLOUD_ENV=prod), where your cmux.com account signs in.
                         Without it, tagged builds use the shared dev backend, which
                         needs a cmuxterm-hq checkout. Outside one, set
                         CMUX_DEV_BACKEND_MODE=local to use http://localhost:<port>.
  --release              Build the Release configuration (optimized, no DEBUG) of
                         this tagged app, for dogfooding real performance. The
                         debug.* socket commands are compiled out, except for a
                         tag that scripts/cmux-next/cmux-next.dogfood.conf names
                         (release_bench_tags, chrome-parity-*): that tag builds
                         --config bench. The last configuration flag counts.
  --config <debug|release|bench>
                         debug (default) and release as above. bench: the Release
                         configuration (-O, whole module, the shipped flags) plus
                         -DCMUX_BENCH_HOOKS -DCMUX_BLOCKING_CHECKS (no DEBUG), so the debug.* socket commands
                         the benches and the STRESS builder drive exist in an
                         optimized app. Never for a shipped product:
                         scripts/cmux-next/check-no-bench-hooks.sh refuses such an
                         app in the release and nightly pipelines.
  --credentials-file <path>
                         Bake only the path to a current-user-owned 0600 auth file.
                         The credential values never enter argv, Info.plist, or
                         the long-lived Mac process environment.
  --auth-profile <personal|agent>
                         Select one identity class and replace any stale tagged
                         session on launch. Without --credentials-file, resolve
                         the selected profile from the standard secret files.
  --expected-account <email>
                         Fail before building unless the selected profile/file
                         resolves to this normalized account.
  --name <app name>      Override app display/bundle name.
  --bundle-id <id>       Override bundle identifier.
  --derived-data <path>  Override derived data path.
                         Defaults to CMUX_DERIVED_DATA when set (an absolute
                         path to a DerivedData kept warm for this checkout and
                         shared by its tags), else in a fleet measurement step
                         (CMUX_CI_STEP_CLASS=exclusive) .build/DerivedData/cmux-measure
                         in this checkout, else one directory per tag.
  --native-arch          Build only this Mac's architecture (ARCHS=$(uname -m),
                         ONLY_ACTIVE_ARCH=YES), the app and its bundled helpers,
                         instead of Release's universal arm64 + x86_64. For an app
                         that only runs here: benches and local Release dogfood.
                         The default in any fleet step (CMUX_CI_STEP_CLASS set); CMUX_RELOAD_NATIVE_ARCH=1
                         turns it on, CMUX_RELOAD_NATIVE_ARCH=0 off. Shipped builds
                         never use reload.sh, so they stay universal.
  --no-global-cli-links  Do not update /tmp/cmux-cli, /tmp/cmux-last-cli-path,
                         or PATH cmux-dev shims. Useful for isolated dogfood.
  --swift-frontend-workaround
                         Work around Swift arm64 frontend spins for this reload
                         only by disabling batch mode, debug symbol emission,
                         and AArch64 GlobalISel. Also enabled by
                         CMUX_SWIFT_FRONTEND_WORKAROUND=1.
  --swift-disable-global-isel
                         Alias for --swift-frontend-workaround.
  -h, --help             Show this help.
EOF
}

sanitize_bundle() {
  cmux_attach__bundle_seg "$1"
}

sanitize_path() {
  cmux_attach__slug_raw "$1"
}

is_valid_port() {
  local port="${1:-}"
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  local numeric=$((10#$port))
  (( numeric >= 1 && numeric <= 65535 ))
}

is_positive_integer() {
  local value="${1:-}"
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  local numeric=$((10#$value))
  (( numeric > 0 ))
}

choose_cmux_dev_port() {
  if is_valid_port "${CMUX_PORT:-}"; then
    echo "$CMUX_PORT"
    return 0
  fi
  if is_valid_port "${PORT:-}"; then
    echo "$PORT"
    return 0
  fi
  echo "3777"
}

choose_cmux_dev_port_range() {
  if is_positive_integer "${CMUX_PORT_RANGE:-}"; then
    echo "$CMUX_PORT_RANGE"
    return 0
  fi
  echo "1"
}

choose_cmux_dev_port_end() {
  local start="$1"
  local range="$2"
  if is_valid_port "${CMUX_PORT_END:-}"; then
    echo "$CMUX_PORT_END"
    return 0
  fi
  local start_num=$((10#$start))
  local range_num=$((10#$range))
  local end=$((start_num + range_num - 1))
  if (( end > 65535 )); then
    end="$start_num"
  fi
  echo "$end"
}

# The tagged app's Info.plist edits are queued (plist_edit) and written by one process (plist_edits_apply,
# scripts/lib/plist-edit.py), not one PlistBuddy run per key: about 50 of them ran after every tagged build
# (cmux#77567 measured ~15 s of post-build work). Each op is the PlistBuddy command it replaces.
PLIST_EDITS=()
plist_edit() {
  PLIST_EDITS+=("$@")
}

plist_edits_apply() {
  local plist="$1"
  (( ${#PLIST_EDITS[@]} > 0 )) || return 0
  python3 -I "$SCRIPT_DIR/lib/plist-edit.py" "$plist" "${PLIST_EDITS[@]}" || return 1
  PLIST_EDITS=()
}

# Set :LSEnvironment:KEY, else Add it as a string (queued; the plist argument is the one plist_edits_apply writes).
set_plist_env() {
  plist_edit set-string "LSEnvironment:$2" "$3"
}

# Set the tag's auth callback scheme when the second URL type has one (queued).
set_plist_url_scheme() {
  plist_edit set-if-present "CFBundleURLTypes:1:CFBundleURLSchemes:0" "$2"
}

# Seconds since the epoch with a fraction, for the post-build timing line.
reload_clock() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    printf '%s\n' "${EPOCHREALTIME/,/.}"
  else
    /usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f\n", time'
  fi
}

# "LABEL S.S s" since START, for the post-build timing line.
reload_since() {
  /usr/bin/awk -v a="$2" -v b="$(reload_clock)" -v l="$1" 'BEGIN { printf "%s %.1f s", l, b - a }'
}

# Prints the selected Xcode's version ("26.3"), or nothing when xcodebuild cannot say.
selected_xcode_version() {
  xcodebuild -version 2>/dev/null | awk 'NR == 1 && $1 == "Xcode" { print $2 }' || true
}

# Whether this reload skips the app's separate Swift module emission, given the
# selected Xcode's version. Live code keeps the integrated driver so Xcode logs
# the frontend commands the patch compiler reuses. For other reloads,
# CMUX_RELOAD_APP_EMIT_MODULE=1 emits the module and 0 skips it. Unset, the module
# is skipped except on Xcode 26.2 and 26.3, where the module merge fails on
# SwiftUI views with opaque return types.
reload_skips_app_module_emission() {
  local xcode_version="${1:-}"
  [[ "${CMUX_LIVE_CODE_BUILD:-0}" != "1" ]] || return 1
  case "${CMUX_RELOAD_APP_EMIT_MODULE:-}" in
    1) return 1 ;;
    0) return 0 ;;
  esac
  case "$xcode_version" in
    26.2|26.2.*|26.3|26.3.*) return 1 ;;
  esac
  return 0
}

# The fleet compile cache's xcodebuild settings for this build, one per line, or nothing
# (reload_compilation_cache_settings HELPER DERIVED_DATA). A Mac of the CI fleet carries the
# fleet-cas node; a dev build there (a warm slot's live-code push) reads and writes the CAS that
# CI's and nightly's builds fill, so its package modules replay what those compiled. HELPER is
# scripts/ci/fleet-compilation-cache.sh, CI's own settings (prefix maps of this checkout and its
# DerivedData, one file per cached Swift job, the node's CAS, plugin and service); this adds the
# switch. The app targets stay off, as in CI: under the cache a body-only edit recompiled every
# app file (compile-app-host-test-product.sh). A Mac without the node (a developer's) builds as
# before. CMUX_RELOAD_COMPILATION_CACHE=0 turns it off.
reload_compilation_cache_settings() {
  [[ "${CMUX_RELOAD_COMPILATION_CACHE:-1}" != 0 ]] || return 0
  local said
  said="$(CMUX_FLEET_CAS_DERIVED_DATA="${2:-}" bash "$1" 2>/dev/null)" || return 0
  [[ "$said" == *COMPILATION_CACHE_REMOTE_SERVICE_PATH=/* ]] || return 0
  # shellcheck disable=SC2016 # Xcode expands $(TARGET_NAME), not the shell
  printf '%s\n' "$said" \
    'COMPILATION_CACHE_ENABLE_CACHING=$(CMUX_RELOAD_COMPILATION_CACHE_$(TARGET_NAME):default=YES)' \
    CMUX_RELOAD_COMPILATION_CACHE_cmux=NO CMUX_RELOAD_COMPILATION_CACHE_CmuxNextApp=NO
}

tagged_derived_data_path() {
  local slug="$1"
  echo "$HOME/Library/Developer/Xcode/DerivedData/cmux-${slug}"
}

# A fleet measurement step (cmux-ci run --class exclusive, the scripts/measure/ entries) builds a tagged app
# only to run it on this Mac. Its HOME is per step (work/steps/<id>/home), so the per-tag DerivedData was a
# cold build every time, and Release built x86_64 too, a slice the bench never runs: chat-open.sh at
# 599d6c5d ran into its 1800 s bound inside that build (step b128e339), split-spring.sh at 5d5ab41c sat
# in it past 30 min (step 24ab613d).
reload_is_measurement_step() {
  [[ "${CMUX_CI_STEP_CLASS:-}" == exclusive || -n "${CMUX_MEASURE_PHASE:-}" ]]
}

# Any fleet step (cmux-ci run, either class) builds an app only to run it on this Mac, so it builds this Mac's
# architecture alone. A light step built universal: launch-tti at b2db2d59 (step 8775fd97, --class light) failed
# its Release link of CmuxNextApp for x86_64 after 2074 s, on the CCmuxAppFFI xcframework that has no x86_64 slice.
# CMUX_RELOAD_NATIVE_ARCH=0 still asks one for universal.
reload_is_fleet_step() {
  [[ -n "${CMUX_CI_STEP_CLASS:-}" ]]
}

# A measurement step's DerivedData sits in the checkout's .build, which the build worker keeps between
# steps when the step runs in a warm checkout of its own (cmuxterm-hq build-fleet/cmd/worker/step_warm.go:
# one checkout path per slot, cleaned with `git clean -ffdx -e .build`). Xcode keys DerivedData by the
# sources' absolute paths, so only a checkout that keeps its path keeps the build warm. A cold checkout
# removes it with the step, as the per-step HOME did. After a finished build reload.sh writes the
# commit to .build/.cmux-ci-built-ref, the worker's sign that the build in .build completed
# (warmBuildOutcome); a build cut short leaves none, and the worker drops that .build.
measurement_derived_data_path() {
  echo "$(cd "$SCRIPT_DIR/.." && pwd -P)/.build/DerivedData/cmux-measure"
}

# The command that builds: xcodebuild. CI builds also go through the diagnostics wrapper so a transient Xcode
# build-service crash gets the one retry that the log explicitly requests. A measurement step's kept DerivedData
# can hold a module of the app FFI that is older than its header, and that build fails with exit 65 ("has been
# modified since the module file ... was built"), so its xcodebuild runs through stale-module-second-build.sh:
# after that failure it clears the folder's build state and builds one more time. The helper runs inside the
# xcodebuild lock and wraps the diagnostics command, so either retry still owns the same slot. A warm DEV slot
# (scripts/cmux-next/loop.py) keeps its DerivedData too, ~/Library/Caches/cmux-warm/slot-S/dd-live or dd-debug, and
# its build takes the same retry: without it a stale module left the slot unhealthy until a person cleared it
# (two warm slots, 2026-12-16).
reload_derived_data_is_warm_slot() {
  [[ -n "$DERIVED_DATA" && -n "${HOME:-}" ]] || return 1
  local slot_dir="${DERIVED_DATA%/*}"
  [[ "${slot_dir%/*}" == "$HOME/Library/Caches/cmux-warm" && "${slot_dir##*/}" == slot-?* ]] || return 1
  [[ "${DERIVED_DATA##*/}" == dd-live || "${DERIVED_DATA##*/}" == dd-debug ]]
}

set_xcodebuild_command() {
  local build_command=(xcodebuild)
  if [[ -n "${CI:-}${GITHUB_ACTIONS:-}" ]]; then
    build_command=("$SCRIPT_DIR/ci/run-xcodebuild-with-diagnostics.sh" -- xcodebuild)
  fi
  XCODEBUILD_COMMAND=("${build_command[@]}")
  if { reload_is_measurement_step && [[ "$DERIVED_DATA" == "$(measurement_derived_data_path)" ]]; } \
      || reload_derived_data_is_warm_slot; then
    XCODEBUILD_COMMAND=("$SCRIPT_DIR/cmux-next/stale-module-second-build.sh" "$DERIVED_DATA" "$RELOAD_LOG" "${build_command[@]}")
  fi
}

# A tag only changes the bundle id, names, socket and state files. None of those
# are compiler inputs, so a new tag built into a DerivedData that is already warm
# for this checkout recompiles nothing, while a fresh per-tag DerivedData is a full
# cold build. CMUX_DERIVED_DATA lets whatever owns the checkout (a pool of reused
# worktrees, a fleet lease) name that warm directory once, so callers do not have
# to pass --derived-data on every reload. It must be absolute, and only one build
# may use it at a time; that is the owner's lock to hold, not this script's.
resolve_tagged_derived_data() {
  # Precedence: --derived-data, then CMUX_DERIVED_DATA, then a measurement step's warm one, then one
  # directory per tag.
  local slug="$1" explicit_set="${2:-0}" explicit_path="${3:-}"
  if [[ "$explicit_set" -eq 1 ]]; then
    echo "$explicit_path"
    return 0
  fi
  if [[ -n "${CMUX_DERIVED_DATA:-}" ]]; then
    if [[ "$CMUX_DERIVED_DATA" != /* ]]; then
      echo "error: CMUX_DERIVED_DATA must be an absolute path, got '$CMUX_DERIVED_DATA'" >&2
      return 1
    fi
    echo "$CMUX_DERIVED_DATA"
    return 0
  fi
  if reload_is_measurement_step; then
    measurement_derived_data_path
    return 0
  fi
  tagged_derived_data_path "$slug"
}

remove_app_bundle_output() {
  local path="${1:-}"
  if [[ -z "$path" || ! -e "$path" ]]; then
    return 0
  fi
  if [[ -z "${BUILD_PRODUCTS_DEBUG_DIR:-}" ]]; then
    echo "warning: refusing to remove app output without a build products directory: $path" >&2
    return 0
  fi
  case "$path" in
    "$BUILD_PRODUCTS_DEBUG_DIR"/*.app)
      rm -rf "$path"
      ;;
    *)
      echo "warning: refusing to remove unexpected app output: $path" >&2
      ;;
  esac
}

cleanup_incomplete_xcodebuild_outputs() {
  if [[ "$XCODEBUILD_CLEANED_OUTPUTS" -eq 1 ]]; then
    return 0
  fi
  XCODEBUILD_CLEANED_OUTPUTS=1
  remove_app_bundle_output "${XCODEBUILD_SOURCE_APP_PATH:-}"
  # A normal reload replaces the tagged bundle, so a stale one must not survive a
  # failed build. Build-only never writes it, and a running tagged app executes
  # from it, so leave it alone.
  if [[ "${BUILD_ONLY:-0}" -ne 1 ]]; then
    remove_app_bundle_output "${XCODEBUILD_TAG_APP_PATH:-}"
  fi
  remove_app_bundle_output "${TAG_APP_STAGING_PATH:-}"
}

validate_app_bundle() {
  local app_path="$1"
  local executable_name="$2"
  local executable_path="$app_path/Contents/MacOS/$executable_name"
  local info_plist="$app_path/Contents/Info.plist"

  if [[ ! -d "$app_path" ]]; then
    echo "error: app bundle not found after xcodebuild: $app_path" >&2
    return 1
  fi
  if [[ ! -f "$info_plist" ]]; then
    echo "error: app Info.plist not found after xcodebuild: $info_plist" >&2
    return 1
  fi
  if [[ ! -x "$executable_path" ]]; then
    echo "error: app executable not found after xcodebuild: $executable_path" >&2
    return 1
  fi
  # The three checks read the bundle and change nothing, so they run side by side; each one's output is
  # printed whole, in this order, once all are done.
  local out_dir bundle_pid="" bench_pid="" version_pid="" bundle_rc=0 bench_rc=0 version_rc=0
  out_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-app-checks.XXXXXX")" || return 1
  # Every BUNDLED first-party app package (and its native server binary)
  # must be where the daemon loads it (cx-t2rz, cx-0uo1).
  if [[ -x "$SCRIPT_DIR/cmux-next/check-app-bundle.sh" ]]; then
    "$SCRIPT_DIR/cmux-next/check-app-bundle.sh" "$app_path" >"$out_dir/bundle" 2>&1 &
    bundle_pid=$!
  fi
  # A bench build must carry the bench marker (the flags reached the app's modules); any other build
  # must not (scripts/cmux-next/check-no-bench-hooks.sh, also run by the release and nightly pipelines).
  if [[ -x "$SCRIPT_DIR/cmux-next/check-no-bench-hooks.sh" ]]; then
    if [[ "$BENCH_HOOKS" -eq 1 ]]; then
      "$SCRIPT_DIR/cmux-next/check-no-bench-hooks.sh" --expect "$app_path" >"$out_dir/bench" 2>&1 &
    else
      "$SCRIPT_DIR/cmux-next/check-no-bench-hooks.sh" "$app_path" >"$out_dir/bench" 2>&1 &
    fi
    bench_pid=$!
  fi
  # Every version surface (app, bundled CLIs) says the cmux-next version. A dev
  # build warns only: a branch may bundle its base tree's cmux-tui (tree
  # fallback) until its own tree publishes. nightly.yml fails on it.
  if [[ -x "$SCRIPT_DIR/cmux-next/check-version-surfaces.sh" ]]; then
    "$SCRIPT_DIR/cmux-next/check-version-surfaces.sh" "$app_path" >"$out_dir/version" 2>&1 &
    version_pid=$!
  fi
  [[ -z "$bundle_pid" ]] || wait "$bundle_pid" || bundle_rc=$?
  [[ -z "$bench_pid" ]] || wait "$bench_pid" || bench_rc=$?
  [[ -z "$version_pid" ]] || wait "$version_pid" || version_rc=$?
  local name
  for name in bundle bench version; do
    [[ -f "$out_dir/$name" ]] && cat "$out_dir/$name" >&2
  done
  rm -rf "$out_dir"
  (( bundle_rc == 0 && bench_rc == 0 )) || return 1
  if (( version_rc != 0 )); then
    echo "warning: the built app's version surfaces disagree (see above)" >&2
  fi
}

# Points the old `/tmp/cmux-<tag>` path at this build's DerivedData (a convenience for scripts that still read it).
# Best effort: on a Mac shared by several accounts (fleet minis: cmux and cmuxci-gui-0N), /tmp is sticky and the
# link may be another account's, so it can be neither removed nor replaced. That must not fail a reload whose build
# already succeeded (scale-fixture step 3bfccc5e on cmux27, 2026-12-03: `rm: /tmp/cmux-split-spring: Permission
# denied` after BUILD SUCCEEDED); the warning says why the link is stale.
link_tmp_compat_derived_data() {
  local target="$1" link="$2"
  if ! rm -rf "$link" 2>/dev/null || ! ln -s "$target" "$link" 2>/dev/null; then
    echo "==> warning: could not point $link at $target (another account's?); left as is" >&2
  fi
  return 0
}

# Prints the rm -rf targets that hold a tag's build, each escaped for a shell. A DerivedData
# that is not the tag's own may hold other tags, so only the tag's app is removed from it.
tag_build_cleanup_paths() {
  local tag="$1" derived="${2:-}"
  local own="" link="/tmp/cmux-${tag}"
  own="$(tagged_derived_data_path "$tag")"
  if [[ -z "$derived" && -L "$link" ]]; then
    derived="$(readlink "$link" 2>/dev/null || true)"
  fi
  if [[ -n "$derived" && "$derived" != "$own" && "$derived" != "$link" ]]; then
    printf '%q ' "${derived%/}/Build/Products/Debug/cmux DEV ${tag}.app" "${derived%/}/Build/Products/Release/cmux DEV ${tag}.app"
    [[ -d "$own" ]] || return 0
  fi
  printf '%q ' "$own"
}

# Prints the commands that remove one tag's build and state. They are meant to be pasted
# into a shell, and a DerivedData, symlink target, or HOME can hold any character, so every
# argument is escaped with %q instead of being wrapped in quotes.
print_tag_cleanup_commands() {
  local tag="$1" derived="${2:-}"
  local own="" link="/tmp/cmux-${tag}" root="" config="" bin=""
  # Quit the app through its own quit path (scripts/lib/stop-app-instances.sh): exact
  # PIDs from LaunchServices and the tag's executable, SIGTERM as a requested quit, never a
  # pattern kill (no pkill or killall, coordinator rule c).
  printf '  bash -c %q _ %q %q %q\n' 'source "$1" && cmux_stop_app_instances "$2" "$3"' \
    "$SCRIPT_DIR/lib/stop-app-instances.sh" "com.cmuxterm.app.debug.$(sanitize_bundle "$tag")" \
    "cmux DEV ${tag}.app/Contents/MacOS/cmux DEV"
  # The app's detached cmux-tui owner (session cmux-app-<tag>) outlives the app and would
  # keep running from the deleted bundle: stop the owner through the bundle's own binary
  # before the rm. Never --end-terminals here: a pasted command cannot check that no
  # terminal runs a job, so the terminal hosts keep running.
  own="$(tagged_derived_data_path "$tag")"
  if [[ -z "$derived" && -L "$link" ]]; then
    derived="$(readlink "$link" 2>/dev/null || true)"
  fi
  local -a roots=()
  [[ -z "$derived" || "$derived" == "$link" || "${derived%/}" == "$own" ]] || roots+=("${derived%/}")
  roots+=("$own")
  for root in ${roots[@]+"${roots[@]}"}; do
    for config in Debug Release; do
      bin="${root}/Build/Products/${config}/cmux DEV ${tag}.app/Contents/Resources/bin/cmux-tui"
      printf '  [ -x %q ] && %q --session %q server stop\n' "$bin" "$bin" "cmux-app-${tag}"
    done
  done
  printf '  rm -rf %s%q %q\n' "$(tag_build_cleanup_paths "$tag" "$derived")" "/tmp/cmux-${tag}" "/tmp/cmux-debug-${tag}.sock"
  printf '  rm -f %q\n' "/tmp/cmux-debug-${tag}.log"
  printf '  rm -f %q\n' "$HOME/Library/Application Support/cmux/cmuxd-dev-${tag}.sock"
}

print_tag_cleanup_reminder() {
  local current_slug="$1"
  local current_derived="${2:-}"
  local path=""
  local tag=""
  local seen=" "
  local -a stale_tags=()

  while IFS= read -r -d '' path; do
    if [[ "$path" == /tmp/cmux-* ]]; then
      tag="${path#/tmp/cmux-}"
    elif [[ "$path" == "$HOME/Library/Developer/Xcode/DerivedData/cmux-"* ]]; then
      tag="${path#"$HOME"/Library/Developer/Xcode/DerivedData/cmux-}"
    else
      continue
    fi
    if [[ "$tag" == "$current_slug" ]]; then
      continue
    fi
    # Anyone can create a name under /tmp. Only a tag slug names a build of ours.
    if [[ ! "$tag" =~ ^[A-Za-z0-9_-]+$ ]]; then
      continue
    fi
    # Only surface stale debug tag builds.
    if [[ ! -d "$path/Build/Products/Debug" && ! -d "$path/Build/Products/Release" ]]; then
      continue
    fi
    if [[ "$seen" == *" $tag "* ]]; then
      continue
    fi
    seen="${seen}${tag} "
    stale_tags+=("$tag")
  done < <(
    # The trailing slash makes find descend when /tmp is itself a symlink.
    find /tmp/ -maxdepth 1 -name 'cmux-*' -print0 2>/dev/null
    find "$HOME/Library/Developer/Xcode/DerivedData" -maxdepth 1 -type d -name 'cmux-*' -print0 2>/dev/null
  )

  echo
  echo "Tag cleanup status:"
  echo "  current tag: ${current_slug} (keep this running until you verify)"
  if [[ "${#stale_tags[@]}" -eq 0 ]]; then
    echo "  stale tags: none"
    echo "  stale cleanup: not needed"
  else
    echo "  stale tags:"
    for tag in ${stale_tags[@]+"${stale_tags[@]}"}; do
      echo "    - ${tag}"
    done
    echo "Cleanup stale tags only:"
    for tag in ${stale_tags[@]+"${stale_tags[@]}"}; do
      print_tag_cleanup_commands "$tag"
    done
  fi
  echo "After you verify current tag, cleanup command:"
  print_tag_cleanup_commands "$current_slug" "$current_derived"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      TAG="${2:-}"
      if [[ -z "$TAG" ]]; then
        echo "error: --tag requires a value" >&2
        exit 1
      fi
      shift 2
      ;;
    --name)
      APP_NAME="${2:-}"
      if [[ -z "$APP_NAME" ]]; then
        echo "error: --name requires a value" >&2
        exit 1
      fi
      NAME_SET=1
      shift 2
      ;;
    --bundle-id)
      BUNDLE_ID="${2:-}"
      if [[ -z "$BUNDLE_ID" ]]; then
        echo "error: --bundle-id requires a value" >&2
        exit 1
      fi
      BUNDLE_ID_LOWER="$(printf '%s' "$BUNDLE_ID" | tr '[:upper:]' '[:lower:]')"
      if [[ "$BUNDLE_ID_LOWER" == "com.cmuxterm.app" || ( "$BUNDLE_ID_LOWER" == com.cmuxterm.app.* && "$BUNDLE_ID_LOWER" != com.cmuxterm.app.debug.* ) ]]; then
        echo "error: --bundle-id $BUNDLE_ID is not a com.cmuxterm.app.debug.* id; reload.sh would quit a user's running cmux" >&2
        exit 1
      fi
      BUNDLE_SET=1
      shift 2
      ;;
    --launch)
      LAUNCH=1
      shift
      ;;
    --live-web)
      LIVE_WEB=1
      shift
      ;;
    --no-live-web)
      LIVE_WEB=0
      shift
      ;;
    --build-only)
      BUILD_ONLY=1
      shift
      ;;
    --raw)
      RAW=1
      shift
      ;;
    --keep-app)
      KEEP_APP="${2:-}"
      if [[ -z "$KEEP_APP" ]]; then
        echo "error: --keep-app requires a path" >&2
        exit 1
      fi
      shift 2
      ;;
    --prod-auth)
      PROD_AUTH=1
      shift
      ;;
    --direct-backend)
      # Cloud dogfood: bake the tag's shared GCP dev web stack (direct
      # Tailscale transport) into the app. cmux-next builds otherwise
      # default to local backend mode, where Cloud actions report that the
      # build has no Cloud backend.
      if [[ "${CMUX_DEV_BACKEND_MODE:-remote}" == "local" ]]; then
        echo "error: --direct-backend cannot be combined with CMUX_DEV_BACKEND_MODE=local" >&2
        exit 1
      fi
      export CMUX_DEV_BACKEND_MODE=remote
      shift
      ;;
    --release)
      BUILD_CONFIGURATION="Release" BENCH_HOOKS=0 RELEASE_FLAG=1
      shift
      ;;
    --config|--config=*)
      if [[ "$1" == --config=* ]]; then config_name="${1#--config=}"; shift; else config_name="${2:-}"; shift 2 || true; fi
      case "$config_name" in
        debug) BUILD_CONFIGURATION="Debug" BENCH_HOOKS=0 ;;
        release) BUILD_CONFIGURATION="Release" BENCH_HOOKS=0 ;;
        bench) BUILD_CONFIGURATION="Release" BENCH_HOOKS=1 ;;
        *) echo "error: --config takes debug, release or bench (got '${config_name}')" >&2; exit 1 ;;
      esac
      RELEASE_FLAG=0
      ;;
    --credentials-file)
      AUTH_CREDENTIALS_FILE="${2:-}"
      if [[ -z "$AUTH_CREDENTIALS_FILE" ]]; then
        echo "error: --credentials-file requires a value" >&2
        exit 1
      fi
      shift 2
      ;;
    --auth-profile)
      AUTH_PROFILE="${2:-}"
      [[ -n "$AUTH_PROFILE" ]] || { echo "error: --auth-profile requires a value" >&2; exit 1; }
      shift 2
      ;;
    --expected-account)
      AUTH_EXPECTED_ACCOUNT="${2:-}"
      [[ -n "$AUTH_EXPECTED_ACCOUNT" ]] || { echo "error: --expected-account requires an email" >&2; exit 1; }
      shift 2
      ;;
    --cmux-tui-manifest-url)
      echo "error: --cmux-tui-manifest-url was removed with the legacy app; the cmux scheme bundles the cmux-tui built from this checkout's cmux-tui tree (scripts/cmux-next/pin-cmux-tui.sh --help; CMUX_NEXT_TUI_BIN=<path> bundles a local build)" >&2
      exit 1
      ;;
    --derived-data)
      DERIVED_DATA="${2:-}"
      if [[ -z "$DERIVED_DATA" ]]; then
        echo "error: --derived-data requires a value" >&2
        exit 1
      fi
      if [[ "$DERIVED_DATA" != /* ]]; then
        echo "error: --derived-data must be an absolute path, got '$DERIVED_DATA'" >&2
        exit 1
      fi
      DERIVED_SET=1
      shift 2
      ;;
    --no-global-cli-links)
      NO_GLOBAL_CLI_LINKS=1
      shift
      ;;
    --no-live-code)
      NO_LIVE_CODE=1
      shift
      ;;
    --native-arch)
      NATIVE_ARCH=1
      shift
      ;;
    --swift-disable-global-isel)
      SWIFT_FRONTEND_WORKAROUND=1
      shift
      ;;
    --swift-frontend-workaround)
      SWIFT_FRONTEND_WORKAROUND=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [[ "$BUILD_ONLY" -eq 1 && "$LAUNCH" -eq 1 ]]; then
  echo "error: --build-only cannot be combined with --launch" >&2
  exit 1
fi
if [[ -n "$KEEP_APP" && ( "$BUILD_ONLY" -ne 1 || -z "$TAG" ) ]]; then
  echo "error: --keep-app needs --tag and --build-only" >&2
  exit 1
fi

if [[ -z "$NATIVE_ARCH" ]]; then
  case "${CMUX_RELOAD_NATIVE_ARCH:-}" in
    1) NATIVE_ARCH=1 ;;
    0) NATIVE_ARCH=0 ;;
    *) if reload_is_fleet_step; then NATIVE_ARCH=1; else NATIVE_ARCH=0; fi ;;
  esac
fi

if [[ -z "$TAG" ]]; then
  echo "error: --tag is required (example: ./scripts/reload.sh --tag fix-sidebar-theme)" >&2
  usage
  exit 1
fi

# One door (Leo, 2026-12-08: "we replace the commands that you run. It should just be routed directly over. You can
# override to have the normal command if you want"): an agent's reload of a tree whose change needs no new app is
# `cmux app try .` (a copy of the NIGHTLY with this tree's web and daemon swapped in, beside it), not a build.
# hot-verify.py plan decides against the NIGHTLY; anything it cannot answer, a failed try, --build-only (a script that
# wants the bundle), --raw or CMUX_RAW=1 builds as before. One line says which and how long.
reload_fast_path() {
  [[ "$RAW" -ne 1 && "${CMUX_RAW:-}" != 1 && -z "${CMUX_FAST_PATH_DEPTH:-}" && "$BUILD_ONLY" -ne 1 ]] || return 1
  [[ -n "${CLAUDECODE:-}" || -n "${ACPMUX_SESSION_ID:-}${ACPMUX_SESSION_NAME:-}" ]] || compgen -e | grep -q '^CODEX_' || return 1
  local nightly="${CMUX_RELOAD_TRY_APP:-/Applications/cmux NIGHTLY.app}" repo started=$SECONDS needs
  [[ -d "$nightly" ]] && command -v cmux >/dev/null 2>&1 || return 1
  repo="$(cd "$SCRIPT_DIR/.." && pwd -P)"
  needs="$(python3 "$repo/scripts/cmux-next/hot-verify.py" plan --source "dir:$repo" --app "$nightly" --json 2>/dev/null |
    python3 -c 'import json,sys; print(json.load(sys.stdin).get("needs_build"))' 2>/dev/null || true)"
  if [[ "$needs" != False ]]; then
    [[ "$needs" == True ]] && echo "fast path: this tree needs a new app binary: building tag $TAG ($((SECONDS - started)) s to decide)" >&2
    return 1
  fi
  if (cd "$repo" && CMUX_FAST_PATH_DEPTH=1 cmux app try .); then
    echo "fast path: cmux app try . (this tree needs no new app) in $((SECONDS - started)) s; --raw builds tag $TAG" >&2
    exit 0
  fi
  echo "fast path: cmux app try . did not take it: building tag $TAG" >&2
  return 1
}
reload_fast_path || true

# The patch path (Leo, 2026-12-08: "what even causes us to need to rebuild the whole app JUST for swift/its ui
# anyways"): when this tag's DEV live code build runs and every change since its build is CmuxNext Swift that
# patches in, the reload is that patch (about a second), not a rebuild and relaunch. live-mode.py reload-patch
# decides and says why it builds otherwise; --raw, --build-only, --no-live-code or CMUX_RELOAD_PATCH=0 build.
reload_live_patch_path() {
  [[ "$RAW" -ne 1 && "${CMUX_RAW:-}" != 1 && "${CMUX_RELOAD_PATCH:-1}" != 0 && "$BUILD_ONLY" -ne 1 && -z "$KEEP_APP" ]] || return 1
  [[ "$BUILD_CONFIGURATION" == Debug && "${BENCH_HOOKS:-0}" == 0 && "$NO_LIVE_CODE" -ne 1 && -z "${CMUX_LIVE_CODE_BUILD+set}" ]] || return 1
  [[ -z "${CMUX_LIVE_CODE_DEV_RELINK:-}" && -f "$SCRIPT_DIR/live-code/live-mode.py" ]] || return 1
  local repo
  repo="$(cd "$SCRIPT_DIR/.." && pwd -P)"
  python3 "$SCRIPT_DIR/live-code/live-mode.py" reload-patch --tag "$TAG" --tree "$repo" && exit 0
  return 1
}
# The build below is the routed path: its own xcodebuild and cargo calls run as typed (the fast-path shim on PATH
# passes every call through while this is set).
export CMUX_FAST_PATH_DEPTH=1

# A dogfood tag's --release is the bench configuration: optimized as Release (-O, whole module, no DEBUG) with the
# debug.* socket commands that the dogfood gate, the smoke, the journeys and the benches drive. The fleet recipe
# passes only --release, so the checked-in scripts/cmux-next/cmux-next.dogfood.conf names the tags. `--config release`
# stays the plain Release build for any tag; the bench marker check below proves the flags reached the app.
if [[ "$RELEASE_FLAG" -eq 1 ]]; then
  # shellcheck source=cmux-next/lib/dogfood-bench-tags.sh
  source "$SCRIPT_DIR/cmux-next/lib/dogfood-bench-tags.sh"
  if release_bench_glob="$(dogfood_bench_glob "$TAG")"; then
    BUILD_CONFIGURATION="Release" BENCH_HOOKS=1
    echo "==> --release of dogfood tag '$TAG' (release_bench_tags '$release_bench_glob' in scripts/cmux-next/cmux-next.dogfood.conf): the bench configuration"
  fi
fi

# Per-build isolation (cx-is1kf.4): a shipped build owns these names (its
# daemon session cmux-app-<name>, its control socket and state). A DEV build
# with such a tag gets names of its build key instead (CmuxNextCompat
# BuildIdentity+AppNames.swift), so the socket and markers this script writes
# for the tag would name no app. Refuse the tag before anything is cleaned or built.
owned_tag_names=("$TAG")
if [[ "$BUNDLE_SET" -eq 1 && "$BUNDLE_ID" == com.cmuxterm.app.debug.* ]]; then
  owned_tag_names+=("${BUNDLE_ID#com.cmuxterm.app.debug.}")
fi
for owned_tag_name in "${owned_tag_names[@]}"; do
  case "$(cmux_attach__slug_raw "$owned_tag_name")" in
    nightly | rc | staging | cmux-next)
      echo "error: --tag or --bundle-id '$owned_tag_name' is the name of a shipped cmux build (nightly, rc, staging, cmux-next); pick another tag" >&2
      exit 1
      ;;
  esac
done

# Release's product is cmux.app, which the tag step stages as the tagged app. It
# bundles the pinned cmux-tui by default; dogfood the checkout's own instead. Its
# entitlements need a signing team, and the tagged app is signed ad hoc (or with
# CMUX_DEV_SIGN_IDENTITY, still without entitlements).
if [[ "$BUILD_CONFIGURATION" == Release ]]; then
  PRODUCT_APP_NAME="cmux"
  export CMUX_NEXT_TUI_MODE=tree
fi

# Tagged builds normally compile the base product name and stage a distinct
# tag-named bundle. An explicit base-name override removes that staging
# boundary, so build-only would overwrite the bundle a running tagged process
# can be executing from. Refuse that shape before any cleanup or build starts.
if [[ "$BUILD_ONLY" -eq 1 && "$NAME_SET" -eq 1 && "$APP_NAME" == "$PRODUCT_APP_NAME" ]]; then
  echo "error: --build-only cannot use --name '$PRODUCT_APP_NAME'; omit --name or choose a distinct tagged app name" >&2
  exit 1
fi

# A tagged launch is a dogfood surface, so it must have an explicit identity
# before the app is started.  Keeping this gate here covers agents that call
# reload.sh directly instead of the higher-level dev-setup wrapper.
if [[ "$LAUNCH" -eq 1 && -n "$TAG" && -z "$AUTH_PROFILE" ]]; then
  AUTH_PROFILE="personal"
  if [[ -z "$AUTH_CREDENTIALS_FILE" ]]; then
    for candidate in "${HOME:-}/.secrets/cmuxterm-dev.env" "${HOME:-}/.secrets/cmux.env"; do
      if [[ -f "$candidate" ]]; then
        AUTH_CREDENTIALS_FILE="$candidate"
        break
      fi
    done
  fi
  if [[ -z "$AUTH_CREDENTIALS_FILE" || ! -f "$AUTH_CREDENTIALS_FILE" ]]; then
    echo "error: tagged launches require authenticated dev credentials" >&2
    echo "error: configure ~/.secrets/cmuxterm-dev.env with scripts/setup-team-dev.sh" >&2
    exit 2
  fi
fi

if [[ -n "$AUTH_CREDENTIALS_FILE" ]]; then
  cmux_dev_secrets_validate_file "$AUTH_CREDENTIALS_FILE"
  AUTH_CREDENTIALS_FILE="$(cd "$(dirname "$AUTH_CREDENTIALS_FILE")" && pwd -P)/$(basename "$AUTH_CREDENTIALS_FILE")"
fi
if [[ -n "$AUTH_PROFILE" || -n "$AUTH_EXPECTED_ACCOUNT" ]]; then
  [[ "$AUTH_PROFILE" == "personal" || "$AUTH_PROFILE" == "agent" ]] \
    || { echo "error: --auth-profile must be personal or agent" >&2; exit 1; }
  auth_loader_args=(--profile "$AUTH_PROFILE")
  [[ -n "$AUTH_CREDENTIALS_FILE" ]] \
    && auth_loader_args+=(--credentials-file "$AUTH_CREDENTIALS_FILE")
  [[ -n "$AUTH_EXPECTED_ACCOUNT" ]] \
    && auth_loader_args+=(--expected-account "$AUTH_EXPECTED_ACCOUNT")
  # Resolve in a short-lived subshell. The loader exports the password for
  # callers that need to launch an app, but reload itself only needs the
  # normalized account; build tools and package plugins must never inherit the
  # credential while Xcode is running.
  AUTH_EXPECTED_ACCOUNT="$(
    cmux_dev_secrets_load "${auth_loader_args[@]}" >/dev/null
    printf '%s' "$CMUX_DEV_AUTH_ACCOUNT"
  )" || exit $?
fi

if [[ -n "$TAG" ]]; then
  if ! cmux_attach_validate_dev_tag "$TAG"; then
    exit 1
  fi
  TAG_ID="$(sanitize_bundle "$TAG")"
  TAG_SLUG="$(sanitize_path "$TAG")"
  # Serialize the complete reload, including cleanup and log publication.
  # Xcode's database lock alone is too late: a losing reload's cleanup can
  # delete the active build's generated app before it finishes signing.
  if [[ "${CMUX_RELOAD_TAG_LOCK_OWNER:-}" != "$PPID" ]]; then
    exec python3 "$SCRIPT_DIR/lib/tagged-reload-lock.py" \
      "$TAG_SLUG" "$0" "${RELOAD_ORIGINAL_ARGS[@]}"
  fi
  # The lock's pids are new on every reload, and nothing this script starts reads them. Left exported,
  # they reached xcodebuild, which hands its whole environment to SwiftPM, which keys its manifest cache
  # by it: every reload re-evaluated every package manifest and planned a new build description.
  unset CMUX_RELOAD_TAG_LOCK_OWNER CMUX_RELOAD_TAG_LOCK_WATCHER
  if [[ "$NAME_SET" -eq 0 ]]; then
    APP_NAME="cmux DEV ${TAG_SLUG}"
  fi
  if [[ "$BUNDLE_SET" -eq 0 ]]; then
    BUNDLE_ID="com.cmuxterm.app.debug.${TAG_ID}"
  fi
  DERIVED_DATA="$(resolve_tagged_derived_data "$TAG_SLUG" "$DERIVED_SET" "${DERIVED_DATA:-}")"
  if [[ "$BUILD_ONLY" -ne 1 ]]; then
    cleanup_stale_cli_pointer_target || true
    cleanup_stale_tag_state "$TAG_SLUG" || true
  fi
fi

# After the tag is validated: a tag reload.sh refuses never reaches the patch path.
reload_live_patch_path || true

# feat-cmux-next: the cmux scheme builds cmux-next.app, whose "Bundle cmux-tui"
# phase (scripts/cmux-next/bundle-cmux-tui.sh) bundles the hosted cmux-tui
# built from this checkout's own cmux-tui tree (pin-cmux-tui.sh --help). It
# is fetched (public URL, sha256-verified, no GitHub credentials) before the
# build, waiting while the artifacts workflow publishes a new tree, and the
# bundle phase fails when it does not serve a capability the app relies on.
# CMUX_NEXT_TUI_BIN=<path> bundles a local build instead.
# cmux-next reads no web API origin, so a local reload provisions no shared
# GCP backend stack. An explicit mode or CMUX_DEV_BACKEND_URL (the fleet's
# cmux-ci passes one) still wins.
if [[ -z "${CMUX_DEV_BACKEND_MODE:-}" && -z "${CMUX_DEV_BACKEND_URL:-}" ]]; then
  export CMUX_DEV_BACKEND_MODE=local
fi
# The cmuxterm-hq local build guard refuses xcodebuild/cargo below its own floor
# (CMUX_BUILD_MIN_FREE_GIB) of free space on the home volume unless CMUX_ALLOW_LOW_SPACE_BUILD=1. That floor is
# sized for the legacy app and many agents at once. A cold cmux-next tagged
# build (2026-09-29, tag nxpipe) left 5.8 GiB of DerivedData and lowered
# free space by at most 10.6 GiB while it ran, so cmux-next reloads use their
# own floor, CMUX_NEXT_MIN_FREE_GIB, and lift the guard's floor only for this
# build. Its default (40 GiB, about 4x that peak) is the one number in
# cmux-next/tour-requirements.json, so the runners that take tours read the
# same floor instead of copying it.
# The floor warns and the build runs anyway: a busy machine makes things
# slower, never makes them fail (2026-11-06: a fleet try-pr --live-code run
# with 33 GiB free was refused here). Under the floor it says the free space,
# the floor and the host, and still lifts the guard's floor for this build.
cmux_next_requirements="$SCRIPT_DIR/cmux-next/tour-requirements.json"
cmux_next_default_min_free_gib="$(python3 -c '
import json, sys
value = json.load(open(sys.argv[1]))["min_free_gib"]
if type(value) is not int or value <= 0:
    raise SystemExit(1)
print(value)' "$cmux_next_requirements" 2>/dev/null)" \
  || { echo "error: $cmux_next_requirements must hold a positive whole number of GiB as min_free_gib" >&2; exit 1; }
cmux_next_min_free_gib="${CMUX_NEXT_MIN_FREE_GIB:-$cmux_next_default_min_free_gib}"
[[ "$cmux_next_min_free_gib" =~ ^[0-9]+$ ]] \
  || { echo "error: CMUX_NEXT_MIN_FREE_GIB must be a whole number of GiB" >&2; exit 1; }
cmux_next_free_gib="$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2{print int($4/1048576)}')" || cmux_next_free_gib=""
cmux_next_host="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)"
if ! [[ "$cmux_next_free_gib" =~ ^[0-9]+$ ]]; then
  echo "warning: cmux-next floor: cannot read the home volume's free space on ${cmux_next_host} (floor ${cmux_next_min_free_gib} GiB); building anyway" >&2
elif (( cmux_next_free_gib < cmux_next_min_free_gib )); then
  echo "warning: cmux-next floor: ${cmux_next_free_gib} GiB free on the home volume of ${cmux_next_host}, under the ${cmux_next_min_free_gib} GiB floor; building anyway" >&2
  echo "         If the build runs out of space: skills/build-release/cleanup-dev-builds in cmuxterm-hq, or build on the fleet with cmux-ci." >&2
else
  echo "==> cmux-next floor: ${cmux_next_free_gib} GiB free >= ${cmux_next_min_free_gib} GiB on ${cmux_next_host}"
fi
if [[ "${CMUX_ALLOW_LOW_SPACE_BUILD:-}" != "1" ]]; then
  echo "==> cmux-next: lifting the local build guard's floor for this build"
  export CMUX_ALLOW_LOW_SPACE_BUILD=1
fi
# pin-cmux-tui.sh (fetch, fetch-acpmux, the Bundle cmux-tui phase's key and path) memoizes its tree
# keys here, addressed by commit, key script and inputs list: one reload computed the same keys
# about ten times. An explicit CMUX_TUI_TREE_KEY_CACHE wins; set empty, every key is computed.
if [[ -z "${CMUX_TUI_TREE_KEY_CACHE+x}" ]] &&
  cmux_tui_key_cache="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && [[ -d "$cmux_tui_key_cache" ]]; then
  export CMUX_TUI_TREE_KEY_CACHE="$cmux_tui_key_cache/cmux-tui-tree-keys"
  # Entries are 41 bytes, a few per commit reloaded; ones older than 30 days go (recomputed on use).
  find "$CMUX_TUI_TREE_KEY_CACHE" -type f -mtime +30 -delete 2>/dev/null || true
fi
if [[ -n "${CMUX_NEXT_TUI_BIN:-}" ]]; then
  echo "==> cmux-next: bundling cmux-tui from CMUX_NEXT_TUI_BIN=$CMUX_NEXT_TUI_BIN"
else
  # An nx-remote build or a cmux-ci fleet step (CMUX_CI_PHASE_FILE: a
  # scripts/measure/ bench) of a tree no artifacts run published (a newer push
  # replaces a pending run on a busy branch, a bench commit on a side branch and
  # uncommitted edits are never published) builds the client set here instead of
  # waiting up to 45 min; the bundle then takes it as CMUX_TUI_CLIENT_LOCAL.
  # Fleet cmux builds already pass it.
  if [[ -n "${NX_JOB_ID:-}${CMUX_CI_PHASE_FILE:-}" && -z "${CMUX_TUI_CLIENT_LOCAL:-}" && -x "$PWD/scripts/cmux-next/build-cmux-tui-client.sh" ]] &&
    ! "$PWD/scripts/cmux-next/pin-cmux-tui.sh" probe 2>/dev/null | grep -q ': ready ('; then
    CMUX_TUI_CLIENT_LOCAL="$("$PWD/scripts/cmux-next/build-cmux-tui-client.sh" --print-path)" || exit 1
    export CMUX_TUI_CLIENT_LOCAL
    echo "==> cmux-next: bundling the cmux-tui client set built on this host, $CMUX_TUI_CLIENT_LOCAL"
  fi
  "$PWD/scripts/cmux-next/pin-cmux-tui.sh" fetch || exit 1
fi

# Release reloads build the helper binaries universal: Release is universal
# (ONLY_ACTIVE_ARCH = NO), and Bundle optchat-chief needs every
# app architecture in their binaries, while both build scripts default to the
# host. A fleet --release build failed on "acpmux has architectures arm64, but
# the app needs arm64 x86_64" (job f03724be4852). An explicit choice wins.
# A --native-arch build (a measurement step's default) builds the app for this Mac alone, so its helpers
# need only that architecture too.
RELOAD_HELPER_ARCHS="arm64 x86_64"
if [[ "$NATIVE_ARCH" -eq 1 ]]; then
  # hw.optional.arm64, not `uname -m`: a shell under Rosetta reports x86_64 on an Apple silicon Mac.
  if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]]; then RELOAD_HELPER_ARCHS=arm64; else RELOAD_HELPER_ARCHS="$(uname -m)"; fi
  echo "==> native architecture build: ARCHS=$RELOAD_HELPER_ARCHS ONLY_ACTIVE_ARCH=YES (not universal)"
fi
if [[ "$BUILD_CONFIGURATION" == "Release" || "$NATIVE_ARCH" -eq 1 ]]; then
  export CMUX_NEXT_ACPMUX_ARCHS="${CMUX_NEXT_ACPMUX_ARCHS:-$RELOAD_HELPER_ARCHS}"
  export CMUX_NEXT_OPTCHAT_CHIEF_ARCHS="${CMUX_NEXT_OPTCHAT_CHIEF_ARCHS:-$RELOAD_HELPER_ARCHS}"
fi

# cmux-next's agent pane starts the acpmux daemon from Resources/bin/acpmux, which the Bundle acpmux
# phase (bundle-acpmux.sh) makes a relative link to bin/cmux, the one multi-call cmux-tui binary
# (#21515, 2026-10-18; the fleet's verify-cmux-bundle.py refuses anything else). No separately built
# acpmux goes into the app, so a reload resolves none: before, a build host (CI, a fleet build,
# nx-remote) ran a whole acpmux Cargo build here (resolve-acpmux.sh) whose binary the bundle then
# dropped, a Rust compile longer than the app's Swift compile.
# Leo (2026-12-08) asked why the debug build still compiles Rust and to split the Swift from the Rust
# now. A caller's CMUX_NEXT_ACPMUX_BIN still names the provenance
# (its .ref) that bundle-acpmux.sh writes to acpmux.version.
if [[ -n "${CMUX_NEXT_ACPMUX_BIN:-}" ]]; then
  echo "==> cmux-next: acpmux provenance from CMUX_NEXT_ACPMUX_BIN=$CMUX_NEXT_ACPMUX_BIN (bin/acpmux is the link to bin/cmux)"
fi

# Prepare the three independent Rust helpers (optchat-chief, cmux-mobile-host,
# cmux-screen-sharing-helper) and the web bundles concurrently before xcodebuild.
# Each helper uses its own CARGO_TARGET_DIR and cache; web bundles write only to
# their generated JS/resource outputs. Local reloads bundle cached helper builds
# when present without running Cargo; fleet/CI builds compile misses in parallel
# and fail closed if any task exits non-zero.
if [[ "$BUILD_CONFIGURATION" == "Release" || "$NATIVE_ARCH" -eq 1 ]]; then
  export CMUX_NEXT_MOBILE_HOST_ARCHS="${CMUX_NEXT_MOBILE_HOST_ARCHS:-$RELOAD_HELPER_ARCHS}"
  export CMUX_NEXT_SCREEN_HELPER_ARCHS="${CMUX_NEXT_SCREEN_HELPER_ARCHS:-$RELOAD_HELPER_ARCHS}"
fi
_cmux_helper_caches="${SCRIPT_DIR:-$PWD/scripts}/lib/helper-caches.sh"
if [[ -f "$_cmux_helper_caches" ]]; then
  # shellcheck source=scripts/lib/helper-caches.sh
  source "$_cmux_helper_caches"
  cmux_export_shared_helper_caches
fi

# The build reads each helper from a copy of its own: the caches are shared by every build on this
# Mac, and a disk cleanup may empty them while xcodebuild still runs. One folder per tag (the tag lock
# lets one reload of a tag run at a time); reload_finalize removes it.
reload_helper_copies="$PWD/.build/reload-helpers/${TAG_SLUG:-untagged}"
prepare_reload_helper() {
  local script="$1" out_bin="$2" out_req="$3" out_log="$4" own=""
  own="$reload_helper_copies/$(basename "$script" .sh)"
  # Not the path the script prints: two of the three name the shared cache there, copy or not.
  if "$script" --cached-only --output "$own" >/dev/null 2>&1 && [[ -x "$own" ]]; then
    printf '%s' "$own" > "$out_bin"
    printf '0' > "$out_req"
    return 0
  fi
  if "$script" --check-build-allowed >/dev/null 2>&1; then
    "$script" --output "$own" >"$out_log" 2>&1 || return $?
    printf '%s' "$own" > "$out_bin"
    printf '1' > "$out_req"
  fi
  return 0
}

reload_need_chief=0; reload_need_mobile=0; reload_need_screen=0; reload_need_web=0
[[ -z "${CMUX_NEXT_OPTCHAT_CHIEF_BIN:-}" && -x "$PWD/scripts/cmux-next/build-optchat-chief.sh" ]] && reload_need_chief=1
[[ -z "${CMUX_NEXT_MOBILE_HOST_BIN:-}" && -x "$PWD/scripts/cmux-next/build-mobile-host.sh" ]] && reload_need_mobile=1
[[ -z "${CMUX_NEXT_SCREEN_HELPER_BIN:-}" && -x "$PWD/scripts/cmux-next/build-screen-sharing-helper.sh" ]] && reload_need_screen=1
[[ -x "$PWD/scripts/cmux-next/build-web-bundles.sh" ]] && reload_need_web=1
reload_prep_count=$(( reload_need_chief + reload_need_mobile + reload_need_screen + reload_need_web ))

if (( reload_prep_count == 1 && reload_need_web == 1 )); then
  [[ -n "${CMUX_NEXT_OPTCHAT_CHIEF_BIN:-}" ]] && echo "==> cmux-next: bundling optchat-chief from $CMUX_NEXT_OPTCHAT_CHIEF_BIN"
  [[ -n "${CMUX_NEXT_MOBILE_HOST_BIN:-}" ]] && echo "==> cmux-next: bundling cmux-mobile-host from $CMUX_NEXT_MOBILE_HOST_BIN"
  [[ -n "${CMUX_NEXT_SCREEN_HELPER_BIN:-}" ]] && echo "==> cmux-next: bundling the Screen Sharing helper from $CMUX_NEXT_SCREEN_HELPER_BIN"
  echo "==> cmux-next: web bundles"
  "$PWD/scripts/cmux-next/build-web-bundles.sh" || exit 1
elif (( reload_prep_count > 0 )); then
  reload_prep_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-reload-prep.XXXXXX")"
  trap 'rm -rf "${reload_prep_dir:-}"' EXIT
  pid_chief=""; pid_mobile=""; pid_screen=""; pid_web=""
  if (( reload_need_chief )); then
    prepare_reload_helper "$PWD/scripts/cmux-next/build-optchat-chief.sh" \
      "$reload_prep_dir/chief.bin" "$reload_prep_dir/chief.req" "$reload_prep_dir/chief.log" &
    pid_chief=$!
  fi
  if (( reload_need_mobile )); then
    prepare_reload_helper "$PWD/scripts/cmux-next/build-mobile-host.sh" \
      "$reload_prep_dir/mobile.bin" "$reload_prep_dir/mobile.req" "$reload_prep_dir/mobile.log" &
    pid_mobile=$!
  fi
  if (( reload_need_screen )); then
    prepare_reload_helper "$PWD/scripts/cmux-next/build-screen-sharing-helper.sh" \
      "$reload_prep_dir/screen.bin" "$reload_prep_dir/screen.req" "$reload_prep_dir/screen.log" &
    pid_screen=$!
  fi
  if (( reload_need_web )); then
    "$PWD/scripts/cmux-next/build-web-bundles.sh" >"$reload_prep_dir/web.log" 2>&1 &
    pid_web=$!
  fi
  rc_chief=0; rc_mobile=0; rc_screen=0; rc_web=0
  [[ -n "$pid_chief" ]] && { wait "$pid_chief" || rc_chief=$?; }
  [[ -n "$pid_mobile" ]] && { wait "$pid_mobile" || rc_mobile=$?; }
  [[ -n "$pid_screen" ]] && { wait "$pid_screen" || rc_screen=$?; }
  [[ -n "$pid_web" ]] && { wait "$pid_web" || rc_web=$?; }

  [[ -s "$reload_prep_dir/chief.log" ]] && cat "$reload_prep_dir/chief.log"
  if (( rc_chief == 0 )) && [[ -s "$reload_prep_dir/chief.bin" ]]; then
    CMUX_NEXT_OPTCHAT_CHIEF_BIN="$(cat "$reload_prep_dir/chief.bin")"
    export CMUX_NEXT_OPTCHAT_CHIEF_BIN
    if [[ "$(cat "$reload_prep_dir/chief.req" 2>/dev/null || true)" == "1" ]]; then
      export CMUX_NEXT_REQUIRE_OPTCHAT_CHIEF=1
    fi
  fi
  [[ -n "${CMUX_NEXT_OPTCHAT_CHIEF_BIN:-}" ]] && echo "==> cmux-next: bundling optchat-chief from $CMUX_NEXT_OPTCHAT_CHIEF_BIN"

  [[ -s "$reload_prep_dir/mobile.log" ]] && cat "$reload_prep_dir/mobile.log"
  if (( rc_mobile == 0 )) && [[ -s "$reload_prep_dir/mobile.bin" ]]; then
    CMUX_NEXT_MOBILE_HOST_BIN="$(cat "$reload_prep_dir/mobile.bin")"
    export CMUX_NEXT_MOBILE_HOST_BIN
    if [[ "$(cat "$reload_prep_dir/mobile.req" 2>/dev/null || true)" == "1" ]]; then
      export CMUX_NEXT_REQUIRE_MOBILE_HOST=1
    fi
  fi
  [[ -n "${CMUX_NEXT_MOBILE_HOST_BIN:-}" ]] && echo "==> cmux-next: bundling cmux-mobile-host from $CMUX_NEXT_MOBILE_HOST_BIN"

  [[ -s "$reload_prep_dir/screen.log" ]] && cat "$reload_prep_dir/screen.log"
  if (( rc_screen == 0 )) && [[ -s "$reload_prep_dir/screen.bin" ]]; then
    CMUX_NEXT_SCREEN_HELPER_BIN="$(cat "$reload_prep_dir/screen.bin")"
    export CMUX_NEXT_SCREEN_HELPER_BIN
    if [[ "$(cat "$reload_prep_dir/screen.req" 2>/dev/null || true)" == "1" ]]; then
      export CMUX_NEXT_REQUIRE_SCREEN_HELPER=1
    fi
  fi
  [[ -n "${CMUX_NEXT_SCREEN_HELPER_BIN:-}" ]] && echo "==> cmux-next: bundling the Screen Sharing helper from $CMUX_NEXT_SCREEN_HELPER_BIN"

  if (( reload_need_web )); then
    echo "==> cmux-next: web bundles"
    [[ -s "$reload_prep_dir/web.log" ]] && cat "$reload_prep_dir/web.log"
  fi

  rm -rf "$reload_prep_dir"
  reload_prep_dir=""
  trap - EXIT
  if (( rc_chief != 0 || rc_mobile != 0 || rc_screen != 0 || rc_web != 0 )); then
    exit 1
  fi
else
  [[ -n "${CMUX_NEXT_OPTCHAT_CHIEF_BIN:-}" ]] && echo "==> cmux-next: bundling optchat-chief from $CMUX_NEXT_OPTCHAT_CHIEF_BIN"
  [[ -n "${CMUX_NEXT_MOBILE_HOST_BIN:-}" ]] && echo "==> cmux-next: bundling cmux-mobile-host from $CMUX_NEXT_MOBILE_HOST_BIN"
  [[ -n "${CMUX_NEXT_SCREEN_HELPER_BIN:-}" ]] && echo "==> cmux-next: bundling the Screen Sharing helper from $CMUX_NEXT_SCREEN_HELPER_BIN"
fi

# The live web UI of a tagged Debug launch (--no-live-web turns it off): this checkout's webviews
# dev server starts now, beside the compile, and the app launches pointed at it. After the bundle
# build, so the two never install webviews/node_modules at once. A server the caller named
# (CMUX_NEXT_PAGES_DEV_URL) wins; Release builds never read the variables (PageDevServer).
if [[ "$LIVE_WEB" == 1 && "$LAUNCH" -eq 1 && -n "${TAG_SLUG:-}" && "$BUILD_CONFIGURATION" == Debug \
      && -z "${CMUX_NEXT_PAGES_DEV_URL:-}" && -z "${CMUX_CI_STEP_CLASS:-}" && -z "${CI:-}" && -z "${NX_REMOTE:-}" \
      && -x "$PWD/scripts/cmux-next/dev-live-web.sh" ]] && command -v bun >/dev/null 2>&1; then
  if LIVE_WEB_PORT="$("$PWD/scripts/cmux-next/dev-live-web.sh" port 2>/dev/null)"; then
    if LIVE_WEB_LOG="$(cmux_reload_log_open "$TAG_SLUG" live-web)"; then
      LIVE_WEB_URL="http://127.0.0.1:${LIVE_WEB_PORT}/"
      echo "==> cmux-next: live web UI from $LIVE_WEB_URL (starting in the background; log $LIVE_WEB_LOG)"
      nohup "$PWD/scripts/cmux-next/dev-live-web.sh" start --port "$LIVE_WEB_PORT" </dev/null >"$LIVE_WEB_LOG" 2>&1 &
    else
      echo "warning: cmux-next: using the bundled web UI because the live web log could not be opened" >&2
    fi
  fi
fi

CMUX_DEV_PORT="$(choose_cmux_dev_port)"
CMUX_DEV_PORT_RANGE="$(choose_cmux_dev_port_range)"
CMUX_DEV_PORT_END="$(choose_cmux_dev_port_end "$CMUX_DEV_PORT" "$CMUX_DEV_PORT_RANGE")"
CMUX_DEV_ORIGIN="http://localhost:${CMUX_DEV_PORT}"
if [[ -n "$TAG" && "$PROD_AUTH" -eq 0 ]]; then
  source "$PWD/scripts/lib/dev-backend-origin.sh"
  CMUX_DEV_ORIGIN="$(cmux_resolve_tagged_backend "$TAG_SLUG" "$PWD" "$CMUX_DEV_ORIGIN")" || exit 1
  # Local mode has no shared backend to bake into the app.
  if [[ "${CMUX_DEV_BACKEND_MODE:-remote}" != "local" ]]; then
    export CMUX_DEV_BACKEND_URL="$CMUX_DEV_ORIGIN"
  fi
fi
CMUX_DEV_API_BASE_URL_VALUE="$(cmux_attach_resolve_dev_api_base_url "$CMUX_DEV_ORIGIN")"
CMUX_AUTH_WWW_ORIGIN_VALUE="$CMUX_DEV_ORIGIN"
CMUX_WWW_ORIGIN_VALUE="$CMUX_DEV_ORIGIN"
if [[ "$PROD_AUTH" -eq 1 ]]; then
  if [[ -n "${CMUX_DEV_API_BASE_URL:-}" && "$CMUX_DEV_API_BASE_URL" != "https://cmux.com" ]]; then
    echo "error: --prod-auth cannot use API origin '$CMUX_DEV_API_BASE_URL'; production builds must use https://cmux.com" >&2
    exit 1
  fi
  CMUX_DEV_API_BASE_URL_VALUE="https://cmux.com"
  CMUX_AUTH_WWW_ORIGIN_VALUE="https://cmux.com"
  CMUX_WWW_ORIGIN_VALUE="https://cmux.com"
fi

# Quiet logging: capture all noisy build output (xcodebuild, zig, codesign,
# plistbuddy, etc.) to a single log file. On success we print only a one-line
# summary plus the App/CLI paths. On failure we dump the log. The log is in a folder of this account's own
# (scripts/lib/reload-log-path.sh, which readers ask for the path): another account's log at a shared name used to end
# the reload here, before it built.
RELOAD_LOG="$(cmux_reload_log_open "$TAG_SLUG")" || { echo "error: reload.sh could not open a log for tag $TAG_SLUG" >&2; exit 1; }
# A relink pass (CMUX_LIVE_CODE_DEV_RELINK below) keeps the first pass's start, so "reload succeeded in" counts both.
# Unset at once: an exported variable that changes every reload reaches SwiftPM's manifest cache key (see above).
RELOAD_START_TIME="${CMUX_RELOAD_STARTED_AT:-$(date +%s)}"
unset CMUX_RELOAD_STARTED_AT

BUILD_PRODUCTS_DEBUG_DIR=""
XCODEBUILD_SOURCE_APP_NAME="$APP_NAME"
XCODEBUILD_SOURCE_APP_PATH=""
XCODEBUILD_TAG_APP_PATH=""
TAG_APP_FINAL_PATH=""
TAG_APP_STAGING_PATH=""
if [[ -n "$DERIVED_DATA" ]]; then
  BUILD_PRODUCTS_DEBUG_DIR="${DERIVED_DATA}/Build/Products/${BUILD_CONFIGURATION}"
  if [[ -n "$TAG" ]]; then
    XCODEBUILD_SOURCE_APP_NAME="$PRODUCT_APP_NAME"
  fi
  XCODEBUILD_SOURCE_APP_PATH="${BUILD_PRODUCTS_DEBUG_DIR}/${XCODEBUILD_SOURCE_APP_NAME}.app"
  if [[ -n "$TAG" && "$APP_NAME" != "$XCODEBUILD_SOURCE_APP_NAME" ]]; then
    XCODEBUILD_TAG_APP_PATH="${BUILD_PRODUCTS_DEBUG_DIR}/${APP_NAME}.app"
  fi
fi

# Save the original stdout/stderr so the EXIT trap can write the user-facing
# summary after the body redirect, then redirect bulk output into the log.
exec 3>&1 4>&2
exec >>"$RELOAD_LOG" 2>&1

# Bound the log. A failed Swift build on a fleet Mac wrote one 21.8 GB log here (2026-12-09) and filled the disk. The next
# reload truncates it, but nothing stopped one run's growth, so a watcher empties it past CMUX_RELOAD_LOG_CAP_MB (default
# 1024) and says so; the writers hold it open for append, so they carry on at the start. reload_finalize stops the watcher.
RELOAD_LOG_CAP_BYTES=$(( ${CMUX_RELOAD_LOG_CAP_MB:-1024} * 1048576 ))
RELOAD_LOG_WATCHER_PID=
(
  while kill -0 "$$" 2>/dev/null; do
    sleep 5
    size=$(stat -f %z "$RELOAD_LOG" 2>/dev/null || stat -c %s "$RELOAD_LOG" 2>/dev/null || echo 0)
    if [[ "$size" =~ ^[0-9]+$ ]] && (( size > RELOAD_LOG_CAP_BYTES )); then
      echo "==> reload log passed $(( RELOAD_LOG_CAP_BYTES / 1048576 )) MB and was emptied; earlier output is gone" > "$RELOAD_LOG"
    fi
  done
) </dev/null &
RELOAD_LOG_WATCHER_PID=$!

reload_finalize() {
  local rc=$?
  trap - EXIT
  rm -rf "${reload_helper_copies:?}"
  exec 1>&3 2>&4
  [[ -n "${RELOAD_LOG_WATCHER_PID:-}" ]] && kill "$RELOAD_LOG_WATCHER_PID" 2>/dev/null
  local elapsed=$(( $(date +%s) - RELOAD_START_TIME ))
  if [[ "$rc" -ne 0 ]]; then
    if [[ "$XCODEBUILD_STARTED" -eq 1 && "$XCODEBUILD_OUTPUT_VALID" -ne 1 ]]; then
      cleanup_incomplete_xcodebuild_outputs
      echo "==> removed incomplete xcodebuild app outputs" >&2
    elif [[ -n "${TAG_APP_STAGING_PATH:-}" && -e "$TAG_APP_STAGING_PATH" ]]; then
      remove_app_bundle_output "$TAG_APP_STAGING_PATH"
      echo "==> removed incomplete staged tagged app" >&2
    fi
    if [[ -s "$RELOAD_LOG" ]]; then
      tail -c 67108864 "$RELOAD_LOG" >&2  # the last 64 MB: a whole 21 GB log once went to the terminal and a file
    fi
    echo "" >&2
    echo "==> reload FAILED (exit $rc) after ${elapsed}s" >&2
    echo "==> log: $RELOAD_LOG" >&2
    exit "$rc"
  fi
  echo "==> reload succeeded in ${elapsed}s"
  echo "==> log: $RELOAD_LOG"
  if [[ "$BUILD_ONLY" -ne 1 && -n "${APP_PATH:-}" ]]; then
    echo
    echo "App path:"
    echo "  $APP_PATH"
    # Sharing a build means a line, not a zipped bundle (docs/cmux-next/hot-reload.md, "Share your build").
    echo "Share it with a teammate (one line to send; a SHA when the commit is merged):"
    echo "  cmux app share --app $(printf '%q' "$APP_PATH")"
  fi
  if [[ -n "${LIVE_WEB_URL:-}" ]]; then
    echo
    echo "Live web UI (edits under webviews/src/ show in this app in about a second, no rebuild):"
    echo "  $LIVE_WEB_URL   status: scripts/cmux-next/dev-live-web.sh status   off: --no-live-web"
  fi
  if [[ -n "${CMUX_DEV_ORIGIN:-}" ]]; then
    echo
    echo "Dev web origin:"
    echo "  $CMUX_DEV_ORIGIN"
    echo "Dev API origin:"
    echo "  $CMUX_DEV_API_BASE_URL_VALUE"
    if [[ -n "${TAG_SLUG:-}" ]]; then
      echo "Dev web command:"
      echo "  cd web && CMUX_PORT=$CMUX_DEV_PORT CMUX_PORT_RANGE=$CMUX_DEV_PORT_RANGE CMUX_PORT_END=$CMUX_DEV_PORT_END CMUX_AUTH_CALLBACK_SCHEME=cmux-dev-$TAG_SLUG bun dev"
    fi
  fi
  if [[ "$BUILD_ONLY" -ne 1 && -x "${CLI_PATH:-}" ]]; then
    echo
    echo "CLI path:"
    echo "  $CLI_PATH"
    echo "CLI helpers:"
    if [[ "$NO_GLOBAL_CLI_LINKS" == "1" ]]; then
      echo "  preserved existing global cmux CLI links (--no-global-cli-links)"
    elif [[ "${CAN_PUBLISH_RELOAD_STATE:-1}" -ne 1 ]]; then
      echo "  not published: ${RELOAD_PUBLICATION_SKIP_REASON:-tag discovery ownership could not be verified}"
    else
      echo "  /tmp/cmux-cli ..."
      echo "  $HOME/.local/bin/cmux-dev ..."
      if [[ -n "${CMUX_SHIM_TARGET:-}" ]]; then
        echo "  $CMUX_SHIM_TARGET ..."
      fi
      echo "If your shell still resolves the old cmux, run: rehash"
    fi
  fi
  if [[ "${SWIFT_FRONTEND_WORKAROUND_EFFECTIVE:-0}" -eq 1 ]]; then
    echo
    echo "Swift workaround:"
    echo "  batch mode, debug symbols, and AArch64 GlobalISel disabled for this reload"
  fi
  if [[ "$BUILD_ONLY" -eq 1 && -n "$KEEP_APP" && -n "${TAG_APP_STAGING_PATH:-}" && -e "$TAG_APP_STAGING_PATH" ]]; then
    # Live mode's build (--keep-app): the staged bundle is the product. It moves to KEEP_APP,
    # beside nothing the running tagged app uses, and is printed as the App path.
    rm -rf "$KEEP_APP"
    mkdir -p "$(dirname "$KEEP_APP")"
    mv "$TAG_APP_STAGING_PATH" "$KEEP_APP"
    echo
    echo "Build-only: kept the tagged app for a later swap. The running tagged app, cmuxd, and tag state were left unchanged."
    echo "App path:"
    echo "  $KEEP_APP"
  elif [[ "$BUILD_ONLY" -eq 1 ]]; then
    echo
    echo "Build-only validation complete. The running tagged app, cmuxd, and tag state were left unchanged."
    if [[ -n "${TAG_APP_STAGING_PATH:-}" && -e "$TAG_APP_STAGING_PATH" ]]; then
      remove_app_bundle_output "$TAG_APP_STAGING_PATH"
      echo "==> removed temporary build-only artifact"
    fi
  elif [[ "$LAUNCH" -eq 0 ]]; then
    echo
    echo "Build complete. Pass --launch to open the app, or cmd-click the path above."
  fi
}
trap reload_finalize EXIT

# Tell the user we're starting (visible even though body output is redirected).
echo "==> reload starting (tag: ${TAG}, log: ${RELOAD_LOG})" >&3

# Managed profiles already supply their own SourcePackages path. Warm that
# exact path from local seeds before resolution; cache warming never downloads
# on the reload path, and populated native state is never replaced.
if [[ "${GITHUB_ACTIONS:-false}" != "true" && -n "${CMUX_SOURCE_PACKAGES_DIR:-}" && "${CMUX_LOCAL_CACHE_PREFLIGHT:-1}" == "1" ]]; then
  CACHE_PREFLIGHT_RECEIPT="${RELOAD_LOG}.cache.json"
  if python3 "$PWD/scripts/local-build-cache-preflight.py" \
      --local-only --source-packages-dir "$CMUX_SOURCE_PACKAGES_DIR" --receipt "$CACHE_PREFLIGHT_RECEIPT"; then
    if python3 - "$CACHE_PREFLIGHT_RECEIPT" <<'PY'
import json
import sys
with open(sys.argv[1]) as stream:
    verified = json.load(stream).get("ghosttykit", {}).get("verified_install") is True
raise SystemExit(0 if verified else 1)
PY
    then
      export CMUX_GHOSTTYKIT_PREPROVISIONED=1
    fi
  else
    echo "==> Build cache preflight unavailable; using normal dependency setup."
  fi
fi

# CI can verify/download the xcframework before deciding whether Zig is needed.
# Fail closed if that caller assertion is inconsistent with the checkout.
if [[ "${CMUX_GHOSTTYKIT_PREPROVISIONED:-0}" == "1" ]]; then
  if [[ ! -d "$PWD/GhosttyKit.xcframework" ]]; then
    echo "error: CMUX_GHOSTTYKIT_PREPROVISIONED=1 but GhosttyKit.xcframework is missing" >&2
    exit 1
  fi
  echo "==> Reusing caller-provisioned GhosttyKit.xcframework"
else
  "$PWD/scripts/ensure-ghosttykit.sh"
fi

if should_skip_ghostty_cli_helper_zig_build; then
  export CMUX_SKIP_ZIG_BUILD=1
fi

# A measurement step's build drops the last finished build's marker first, so a build cut short this time
# leaves none and the build worker drops the DerivedData it may have half written (measurement_derived_data_path).
if reload_is_measurement_step && [[ "$DERIVED_DATA" == "$(measurement_derived_data_path)" ]]; then
  rm -f "$(dirname "$(dirname "$DERIVED_DATA")")/.cmux-ci-built-ref"
fi

XCODEBUILD_ARGS=(
  -project cmux.xcodeproj
  -scheme cmux
  -skipPackagePluginValidation
  -configuration "$BUILD_CONFIGURATION"
  -destination 'platform=macOS'
)
if [[ -n "$DERIVED_DATA" ]]; then
  XCODEBUILD_ARGS+=(-derivedDataPath "$DERIVED_DATA")
fi
if [[ -n "${CMUX_SOURCE_PACKAGES_DIR:-}" ]]; then
  mkdir -p "$CMUX_SOURCE_PACKAGES_DIR"
  XCODEBUILD_ARGS+=(-clonedSourcePackagesDirPath "$CMUX_SOURCE_PACKAGES_DIR")
fi
if [[ "${CMUX_DISABLE_AUTOMATIC_PACKAGE_RESOLUTION:-}" == "1" ]]; then
  XCODEBUILD_ARGS+=(-disableAutomaticPackageResolution)
fi
# A Debug reload skips SwiftPM's resolve and fetch when nothing it reads changed since the last
# build that resolved here: every Package.swift and Package.resolved, the project's package
# references and the Xcode version, keyed by content (scripts/lib/package-resolution-key.sh).
# Any change, missing checkouts or CMUX_PACKAGE_RESOLUTION_ALWAYS=1 resolves as before.
PACKAGE_RESOLUTION_STAMP=""
PACKAGE_RESOLUTION_KEY=""
if [[ "$BUILD_CONFIGURATION" == Debug && -n "$DERIVED_DATA" && "${CMUX_PACKAGE_RESOLUTION_ALWAYS:-0}" != 1 ]]; then
  # shellcheck source=scripts/lib/package-resolution-key.sh
  source "$SCRIPT_DIR/lib/package-resolution-key.sh"
  PACKAGE_RESOLUTION_STAMP="$DERIVED_DATA/.cmux-package-resolution.key"
  PACKAGE_RESOLUTION_KEY="$(cmux_package_resolution_key "$SCRIPT_DIR/..")" || PACKAGE_RESOLUTION_KEY=""
  if cmux_package_resolution_current "$PACKAGE_RESOLUTION_STAMP" "$PACKAGE_RESOLUTION_KEY" \
      "${CMUX_SOURCE_PACKAGES_DIR:-$DERIVED_DATA/SourcePackages}"; then
    echo "==> Package graph unchanged since the last resolve (${PACKAGE_RESOLUTION_KEY:0:12}); skipping package resolution"
    XCODEBUILD_ARGS+=(-disableAutomaticPackageResolution -skipPackageUpdates)
  else
    rm -f "$PACKAGE_RESOLUTION_STAMP"
  fi
fi
if [[ -z "$TAG" ]]; then
  XCODEBUILD_ARGS+=(
    INFOPLIST_KEY_CFBundleName="$APP_NAME"
    INFOPLIST_KEY_CFBundleDisplayName="$APP_NAME"
  )
fi
XCODEBUILD_ARGS+=(PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID")
if [[ "$NATIVE_ARCH" -eq 1 ]]; then
  XCODEBUILD_ARGS+=(ARCHS="$RELOAD_HELPER_ARCHS" ONLY_ACTIVE_ARCH=YES)
fi
# A dev bundle id never claims http/https at Default rank, Release mode included
# (Resources/Info.plist; tests/test_web_url_handler_rank.py).
web_url_handler_rank=Default
case "$BUNDLE_ID" in com.cmuxterm.app.debug|com.cmuxterm.app.debug.*|com.cmuxterm.app.staging|com.cmuxterm.app.staging.*) web_url_handler_rank=Alternate ;; esac
XCODEBUILD_ARGS+=(CMUX_WEB_URL_HANDLER_RANK="$web_url_handler_rank")
# The cmux-next version (cmux-tui/Cargo.toml [workspace.package]) is the app's
# CFBundleShortVersionString too, so the About window, crash reports and the
# bundled `cmux --version` agree (check-version-surfaces.sh below). The
# project's MARKETING_VERSION is classic's, merged from main.
CMUX_NEXT_VERSION="$(python3 "$SCRIPT_DIR/ci/nightly_version.py" next-base --root "$SCRIPT_DIR/..")" || {
  echo "error: cannot read the cmux-next version from cmux-tui/Cargo.toml" >&2
  exit 1
}
XCODEBUILD_ARGS+=(MARKETING_VERSION="$CMUX_NEXT_VERSION")
if [[ "$BUILD_CONFIGURATION" == Release ]]; then
  XCODEBUILD_ARGS+=(CODE_SIGN_ENTITLEMENTS=)
fi
if [[ "$PROD_AUTH" -eq 1 ]]; then
  XCODEBUILD_ARGS+=(-xcconfig "$SCRIPT_DIR/../config/IrohRelayPolicyProduction.xcconfig")
fi
# Scope the sidebar ExtensionKit point per build tag so concurrent dev builds (and
# their tagged sample extensions) don't share one point. The host bundle declares
# the point under Contents/Extensions, and Info.plist carries the same identifier.
if [[ -n "$TAG" ]]; then
  XCODEBUILD_ARGS+=(CMUX_SIDEBAR_EXTENSION_POINT_ID="${BUNDLE_ID}.cmux.sidebar")
fi
# Forward explicit CMUX_SKIP_ZIG_BUILD to xcodebuild run script phases.
if [[ "${CMUX_SKIP_ZIG_BUILD:-}" == "1" ]]; then
  XCODEBUILD_ARGS+=(CMUX_SKIP_ZIG_BUILD=1)
fi
SWIFT_OTHER_FLAGS='$(inherited)'
if [[ "$BENCH_HOOKS" -eq 1 ]]; then
  # Optimized as shipped, without DEBUG. CMUX_BENCH_HOOKS compiles in only the debug.* control surface
  # and the counters it reads (`#if DEBUG || CMUX_BENCH_HOOKS`); every other DEBUG-only block (logging,
  # fixtures, debug-only features) stays out. It also marks the binary so it can never ship
  # (check-no-bench-hooks.sh).
  # CMUX_BLOCKING_CHECKS: the main-thread blocking detector records (never traps) so a bench sees the
  # blocking it hits (`debug.blocking`, plans/cmux-next/threading-model.md), as a Nightly would.
  # shellcheck source=cmux-next/lib/bench-swift-defines.sh
  source "$(dirname "${BASH_SOURCE[0]}")/cmux-next/lib/bench-swift-defines.sh"
  SWIFT_OTHER_FLAGS+=" $CMUX_BENCH_SWIFT_DEFINES"
  echo "==> bench configuration: Release optimization with $CMUX_BENCH_SWIFT_DEFINES (no DEBUG)"
fi
# Swift live code is a tagged DEV build's default. Leo (2026-12-08): "what even causes us to need to
# rebuild the whole app JUST for swift/its ui anyways. shouldn't there be ways to just... not?" A tagged
# Debug build is the live code build, and after it launches scripts/live-code/live-mode.py adopt patches
# each saved CmuxNext Swift file into it, its state kept (docs/cmux-next/live-code.md, "On by default
# in DEV"). Debug is -Onone already, so the app runs as fast; the build compiles CmuxNext a file at a
# time and links twice only when the set of CmuxNext symbols changed. --no-live-code (or
# CMUX_LIVE_CODE_BUILD=0) builds the plain one.
LIVE_CODE_DEV=0
if [[ -n "${TAG_SLUG:-}" && "$BUILD_CONFIGURATION" == "Debug" && "${BENCH_HOOKS:-0}" == "0" && "$NO_LIVE_CODE" -ne 1 \
      && ( -z "${CMUX_LIVE_CODE_BUILD+set}" || "${CMUX_LIVE_CODE_DEV_RELINK:-0}" == "1" ) ]]; then
  LIVE_CODE_DEV=1
  export CMUX_LIVE_CODE_BUILD=1
  LIVE_CODE_DEV_DIR="$HOME/Library/Caches/cmux-next/live-mode/$TAG_SLUG/dev"
  mkdir -p "$LIVE_CODE_DEV_DIR/build"
  if [[ -z "${CMUX_LIVE_CODE_INTERPOSABLE_LIST:-}" && -s "$LIVE_CODE_DEV_DIR/interposable.path" ]]; then
    live_code_previous_list="$(cat "$LIVE_CODE_DEV_DIR/interposable.path")"
    # The last build's list: this build links once with it, and again only if its symbols changed.
    [[ -s "$live_code_previous_list" ]] && export CMUX_LIVE_CODE_INTERPOSABLE_LIST="$live_code_previous_list"
  fi
  if [[ "${CMUX_LIVE_CODE_DEV_RELINK:-0}" != "1" ]]; then
    # What this build compiles: a file that differs from it after the launch patches in.
    python3 "$SCRIPT_DIR/live-code/live-mode.py" snapshot --tree "$PWD" --out "$LIVE_CODE_DEV_DIR/sources.next.json" \
      || echo "warning: live code: no record of the sources built; the first save patches everything" >&2
  fi
fi
if [[ "$BUILD_CONFIGURATION" == "Release" && "${CMUX_LIVE_CODE_BUILD:-0}" != "1" ]]; then
  # Release Swift for size, hot targets at -O, as the NIGHTLY builds it (scripts/cmux-next/lib/swift-size-opt.sh).
  # shellcheck source=scripts/cmux-next/lib/swift-size-opt.sh
  source "$SCRIPT_DIR/cmux-next/lib/swift-size-opt.sh"
  while IFS= read -r arg; do XCODEBUILD_ARGS+=("$arg"); done < <(swift_size_opt_xcodebuild_args)
fi
if [[ "${CMUX_LIVE_CODE_BUILD:-0}" == "1" ]]; then
  # Live code: every CmuxNext target unoptimized, testable and a file at a time, linked so a patch
  # can repoint it (scripts/live-code/lib/xcodebuild-args.sh, shared with the NIGHTLY variant).
  # shellcheck source=scripts/live-code/lib/xcodebuild-args.sh
  source "$SCRIPT_DIR/live-code/lib/xcodebuild-args.sh"
  while IFS= read -r arg; do XCODEBUILD_ARGS+=("$arg"); done < <(
    live_code_xcodebuild_args "$BUILD_CONFIGURATION" "${CMUX_LIVE_CODE_INTERPOSABLE_LIST:-}")
  SWIFT_OTHER_FLAGS+=" $(live_code_swift_flags)"
  echo "==> live code build: $(live_code_targets | wc -l | tr -d ' ') CmuxNext targets at -Onone, testable and a file at a time${CMUX_LIVE_CODE_INTERPOSABLE_LIST:+, interposable as listed in $CMUX_LIVE_CODE_INTERPOSABLE_LIST}"
fi
if [[ "${CMUX_LINK_ORDER_PROBE:-0}" == "1" ]]; then
  # The link order probe build (scripts/measure/link-order.sh): every Swift, C and Objective-C function calls a
  # coverage guard on its first run (Packages/macOS/CmuxNext/Sources/CmuxNextLinkOrder). Swift takes coverage only
  # beside a sanitizer: undefined adds no checks to Swift code. The framework defines and exports the guards
  # (Package.swift reads CMUX_LINK_ORDER_PROBE too); every other image links them as dynamic lookups. Symbols stay
  # in the binary so link-order.py can name each address. Never a build anyone runs as their app.
  [[ "$BUILD_CONFIGURATION" == "Release" ]] || { echo "error: CMUX_LINK_ORDER_PROBE=1 needs a Release build (--release or --config bench)" >&2; exit 2; }
  SWIFT_OTHER_FLAGS+=" -sanitize=undefined -sanitize-coverage=func,trace-pc-guard"
  # shellcheck disable=SC2016 # Xcode expands $(inherited)
  XCODEBUILD_ARGS+=(
    'OTHER_CFLAGS=$(inherited) -DCMUX_LINK_ORDER_PROBE=1 -fsanitize-coverage=func,trace-pc-guard'
    # -Xlinker, not -Wl,: SwiftPM product frameworks (CmuxNextApp) link through swiftc, which rejects -Wl,.
    'OTHER_LDFLAGS=$(inherited) -Xlinker -U -Xlinker ___sanitizer_cov_trace_pc_guard -Xlinker -U -Xlinker ___sanitizer_cov_trace_pc_guard_init'
    STRIP_INSTALLED_PRODUCT=NO COPY_PHASE_STRIP=NO DEPLOYMENT_POSTPROCESSING=NO
  )
  echo "==> link order probe build: coverage guards on every function's first call"
fi
if [[ "$SWIFT_FRONTEND_WORKAROUND" -eq 1 || "${CMUX_SWIFT_FRONTEND_WORKAROUND:-}" == "1" || "${CMUX_SWIFT_DISABLE_GLOBAL_ISEL:-}" == "1" ]]; then
  SWIFT_FRONTEND_WORKAROUND_EFFECTIVE=1
  echo "==> Swift frontend workaround enabled for this reload"
  XCODEBUILD_ARGS+=(SWIFT_ENABLE_BATCH_MODE=NO)
  XCODEBUILD_ARGS+=(DEBUG_INFORMATION_FORMAT=)
  XCODEBUILD_ARGS+=(GCC_GENERATE_DEBUGGING_SYMBOLS=NO)
  SWIFT_OTHER_FLAGS+=" -Xllvm -aarch64-enable-global-isel-at-O=-1"
else
  SWIFT_FRONTEND_WORKAROUND_EFFECTIVE=0
fi
if [[ "${CMUX_SWIFT_INCREMENTAL_DIAGNOSTICS:-0}" == "1" ]]; then
  SWIFT_INCREMENTAL_DIAGNOSTICS_EFFECTIVE=1
  echo "==> Swift incremental diagnostics enabled for this reload"
  # These Swift driver diagnostics report scheduling/rebuild decisions and job
  # lifecycle without changing the incremental dependency decision itself.
  SWIFT_OTHER_FLAGS+=" -v -driver-show-incremental -driver-show-job-lifecycle -driver-time-compilation"
  XCODEBUILD_ARGS+=(-showBuildTimingSummary)
else
  SWIFT_INCREMENTAL_DIAGNOSTICS_EFFECTIVE=0
fi
[[ "${CMUX_BUILD_TIMING_SUMMARY:-0}" == 1 ]] && XCODEBUILD_ARGS+=(-showBuildTimingSummary)
# Release and bench reloads use Xcode's unified CompilationCache settings
# (prefix mapping, disk-aware CAS limit, Xcode 27.2 batch-mode guard, and the
# host fleet-cas plugin when live) so Release reloads feed into and reuse the
# same CAS keys as Nightly, RC, DEV Release, PR Release Compile, and swap-binary.
# Debug reloads keep implicit modules by default (faster incremental local edits)
# and opt in via CMUX_RELOAD_COMPILATION_CACHE=1 (which also keeps explicit modules on).
reload_uses_compilation_cache() {
  local cfg="$1"
  [[ "${CMUX_CI_DISABLE_COMPILATION_CACHE:-0}" != 1 ]] || return 1
  [[ "${CMUX_LIVE_CODE_BUILD:-0}" != 1 && "${CMUX_LINK_ORDER_PROBE:-0}" != 1 && "${SWIFT_FRONTEND_WORKAROUND_EFFECTIVE:-0}" != 1 ]] || return 1
  case "${CMUX_RELOAD_COMPILATION_CACHE:-auto}" in
    0|no|off) return 1 ;;
    1|yes|on) return 0 ;;
    *) [[ "$cfg" == Release && "${BENCH_HOOKS:-0}" != 1 ]] ;;
  esac
}
if reload_uses_compilation_cache "$BUILD_CONFIGURATION" && [[ -f "$SCRIPT_DIR/cmux-next/lib/compilation-cache.sh" ]]; then
  # shellcheck source=scripts/cmux-next/lib/compilation-cache.sh
  source "$SCRIPT_DIR/cmux-next/lib/compilation-cache.sh"
  while IFS= read -r _cas_arg; do
    [[ -n "$_cas_arg" ]] && XCODEBUILD_ARGS+=("$_cas_arg")
  done < <(cmux_next_cas_settings "${DERIVED_DATA:-}" "$PWD")
  while IFS= read -r _cas_arg; do
    [[ -n "$_cas_arg" ]] && XCODEBUILD_ARGS+=("$_cas_arg")
  done < <(cmux_next_fleet_cas_plugin_settings)
fi
# Explicit module builds make every Debug edit re-plan and re-scan the module graph; on the
# same Mac and DerivedData, turning them off cut a one-file edit's rebuild p50 from 278 s
# to 212 s (scripts/measure/dev-loop/debug_link.sh, arm noexplicitall). Release keeps them.
# CMUX_RELOAD_EXPLICIT_MODULES=1 or CMUX_RELOAD_COMPILATION_CACHE=1 keeps them on for Debug.
reload_disables_explicit_modules() {
  [[ "$1" == Debug && "${CMUX_RELOAD_EXPLICIT_MODULES:-0}" != 1 && "${CMUX_RELOAD_COMPILATION_CACHE:-0}" != 1 ]]
}
if reload_disables_explicit_modules "$BUILD_CONFIGURATION"; then
  XCODEBUILD_ARGS+=(SWIFT_ENABLE_EXPLICIT_MODULES=NO CLANG_ENABLE_EXPLICIT_MODULES=NO)
fi
if reload_skips_app_module_emission "$(selected_xcode_version)"; then
  # A dev build runs the app; nothing imports its Swift module (only cmuxTests,
  # which reload never builds) and no Objective-C includes its generated header.
  # Xcode's integrated driver still emits the module in a separate job that
  # type-checks every declaration in the app. The standalone driver with
  # -no-emit-module-separately emits none, the same change #14364 made for
  # cmuxTests; the app's Debug configuration generates no Objective-C header.
  # Settings are per target, so packages and the CLI are unchanged. App edits
  # rebuild ~13 s faster on a 12-core runner. lldb's po/expr in app frames need
  # the module: set CMUX_RELOAD_APP_EMIT_MODULE=1 to emit it again. Xcode 26.2
  # and 26.3 emit it without being asked; see reload_skips_app_module_emission.
  # The cmux target is now a stub (App/main.swift); the app's code is the
  # CmuxNextApp package target (Packages/macOS/CmuxNext), which only
  # CmuxNextAppTests imports and which the stub calls through @_silgen_name, not
  # an import. Its separate emit-module job type-checked all of its 150k lines on
  # every edit: a one-line AppDelegate.swift edit cost 74-78 s of compile in
  # scripts/measure/dev-loop-ceiling.sh against a 1.85 s floor. It gets the same
  # three settings.
  # shellcheck disable=SC2016 # Xcode expands $(TARGET_NAME), not the shell
  XCODEBUILD_ARGS+=(
    'SWIFT_USE_INTEGRATED_DRIVER=$(CMUX_RELOAD_INTEGRATED_DRIVER_$(TARGET_NAME):default=YES)'
    CMUX_RELOAD_INTEGRATED_DRIVER_cmux=NO
    CMUX_RELOAD_INTEGRATED_DRIVER_CmuxNextApp=NO
    'SWIFT_INSTALL_MODULE=$(CMUX_RELOAD_INSTALL_MODULE_$(TARGET_NAME):default=YES)'
    CMUX_RELOAD_INSTALL_MODULE_cmux=NO
    CMUX_RELOAD_INSTALL_MODULE_CmuxNextApp=NO
  )
  # shellcheck disable=SC2016
  SWIFT_OTHER_FLAGS+=' $(CMUX_RELOAD_SWIFT_FLAGS_$(TARGET_NAME))'
  XCODEBUILD_ARGS+=(
    CMUX_RELOAD_SWIFT_FLAGS_cmux=-no-emit-module-separately
    CMUX_RELOAD_SWIFT_FLAGS_CmuxNextApp=-no-emit-module-separately
  )
fi
# Extra Swift compiler flags for this one build, space-separated (OTHER_SWIFT_FLAGS, every Swift target):
# scripts/measure/dev-loop/debug_link.sh A/Bs driver flags such as -enable-incremental-file-hashing through it.
if [[ -n "${CMUX_RELOAD_SWIFT_FLAGS:-}" ]]; then
  SWIFT_OTHER_FLAGS+=" $CMUX_RELOAD_SWIFT_FLAGS"
  echo "==> extra Swift flags: $CMUX_RELOAD_SWIFT_FLAGS"
fi
if [[ "$SWIFT_OTHER_FLAGS" != '$(inherited)' ]]; then
  XCODEBUILD_ARGS+=("OTHER_SWIFT_FLAGS=$SWIFT_OTHER_FLAGS")
fi
FLEET_COMPILATION_CACHE=0
while IFS= read -r _setting; do
  [[ -n "$_setting" ]] || continue
  XCODEBUILD_ARGS+=("$_setting")
  FLEET_COMPILATION_CACHE=1
done < <(reload_compilation_cache_settings "$SCRIPT_DIR/ci/fleet-compilation-cache.sh" "$DERIVED_DATA")
if [[ "$FLEET_COMPILATION_CACHE" -eq 1 ]]; then
  echo "==> fleet compile cache on (package targets; the app targets stay off)"
fi
# Extra build settings for this one build, space-separated SETTING=VALUE words (no spaces inside a value):
# scripts/measure/dev-loop/debug_link.sh A/Bs Debug link and compile settings through it on one Mac.
if [[ -n "${CMUX_RELOAD_XCODEBUILD_SETTINGS:-}" ]]; then
  read -ra _reload_extra_settings < <(printf '%s\n' "$CMUX_RELOAD_XCODEBUILD_SETTINGS")
  for _setting in "${_reload_extra_settings[@]}"; do
    if [[ "$_setting" != *=* ]]; then
      echo "error: CMUX_RELOAD_XCODEBUILD_SETTINGS: '$_setting' is not SETTING=VALUE" >&2
      exit 1
    fi
    XCODEBUILD_ARGS+=("$_setting")
  done
  echo "==> extra build settings: $CMUX_RELOAD_XCODEBUILD_SETTINGS"
fi
# Extra xcodebuild options for this one build, space-separated words that each start with '-' (no values that
# need a space): debug_link.sh's arms A/B options such as -onlyUsePackageVersionsFromResolvedFile through it.
if [[ -n "${CMUX_RELOAD_XCODEBUILD_FLAGS:-}" ]]; then
  read -ra _reload_extra_flags < <(printf '%s\n' "$CMUX_RELOAD_XCODEBUILD_FLAGS")
  for _flag in "${_reload_extra_flags[@]}"; do
    if [[ "$_flag" != -* ]]; then
      echo "error: CMUX_RELOAD_XCODEBUILD_FLAGS: '$_flag' does not start with '-'" >&2
      exit 1
    fi
    XCODEBUILD_ARGS+=("$_flag")
  done
  echo "==> extra xcodebuild options: $CMUX_RELOAD_XCODEBUILD_FLAGS"
fi
XCODEBUILD_ARGS+=(build)

# The last build's app stays in place: Xcode updates it incrementally. Removing it before every
# build made a one-line Swift edit recopy every resource and framework, re-run every script
# phase and re-sign (137 s against 71 s on a no-change reload). A failed build still removes it
# (reload_finalize), so a stale app never outlives one.
if [[ -n "$BUILD_PRODUCTS_DEBUG_DIR" ]]; then
  mkdir -p "$BUILD_PRODUCTS_DEBUG_DIR"
fi

# One lock dir per user whatever the caller's environment: an ssh session has no
# TMPDIR and would fall back to /tmp, beside a separate set of slots under the
# GUI session's TMPDIR. macOS's per-user temp dir is that GUI TMPDIR; the
# local build guards (cmuxterm-hq) root their two-build gate there too.
xcodebuild_lock_dir() {
  local user_temp
  user_temp="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  user_temp="${user_temp:-/tmp/}"
  printf '%s/cmux-xcodebuild-%s.locks\n' "${user_temp%/}" "$(id -u)"
}

XCODEBUILD_LOCK_DIR="$(xcodebuild_lock_dir)"
# How many tagged builds run at once on this machine. On a personal Mac:
# max(1, min(cores / 6, RAM GiB / 16)) (cores: hw.physicalcpu). A Chief-driven
# M5 Pro (15 cores, 48 GB) ran 118 swift-frontend at load 300 with swap full
# (2026-11-23); this gives it 2, an 8 GB Mac 1. A build over the limit waits
# in the queue below (never refused). CI runners (CI or GITHUB_ACTIONS set) keep
# 5: they are build hosts. CMUX_XCODEBUILD_LOCK_CONCURRENCY=N overrides both.
machine_build_slots() {
  if [[ -n "${CI:-}${GITHUB_ACTIONS:-}" ]]; then
    echo 5
    return
  fi
  local cores mem_bytes by_cores by_ram slots
  cores="$(sysctl -n hw.physicalcpu 2>/dev/null || echo 0)"
  mem_bytes="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
  is_positive_integer "$cores" || { echo 5; return; }
  is_positive_integer "$mem_bytes" || { echo 5; return; }
  by_cores=$(( cores / 6 ))
  by_ram=$(( mem_bytes / 1073741824 / 16 ))
  slots=$(( by_cores < by_ram ? by_cores : by_ram ))
  (( slots < 1 )) && slots=1
  echo "$slots"
}
XCODEBUILD_LOCK_CONCURRENCY="${CMUX_XCODEBUILD_LOCK_CONCURRENCY:-$(machine_build_slots)}"
if ! is_positive_integer "$XCODEBUILD_LOCK_CONCURRENCY"; then
  echo "error: xcodebuild lock concurrency must be a positive integer" >&2
  exit 1
fi
# A queued build waits up to 4 h by default: the slot limit queues work, it does not fail it.
XCODEBUILD_LOCK_WAIT_SECONDS="${CMUX_XCODEBUILD_LOCK_WAIT_SECONDS:-14400}"
if ! is_positive_integer "$XCODEBUILD_LOCK_WAIT_SECONDS"; then
  echo "error: xcodebuild lock wait timeout must be a positive integer" >&2
  exit 1
fi
# The commit and dirty state the build is made from, read before it starts: a checkout that moves
# during the build must not stamp the app with a commit it was not built from (Info.plist below).
build_commit="$(git rev-parse --verify -q HEAD 2>/dev/null || true)"
build_dirty=false
[[ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]] && build_dirty=true
# Xcode 26's SWBBuildService is a per-user singleton. Too many concurrent
# xcodebuild invocations can trample that daemon, and parallel builds swap a
# laptop to a halt, so reload.sh builds take one of XCODEBUILD_LOCK_CONCURRENCY
# slots (machine_build_slots above).
# Runner slots sharing one SwiftPM artifact cache: seed it first (scripts/lib/swiftpm-seed.sh).
seed_swiftpm_binary_artifacts "$SCRIPT_DIR/.."
XCODEBUILD_STARTED=1
set_xcodebuild_command
python3 -c '
import array
import fcntl
import os
import select
import signal
import socket
import sys

lock_dir = sys.argv[1]
concurrency = int(sys.argv[2])
wait_seconds = int(sys.argv[3])
lib_dir = sys.argv[4]
command = sys.argv[5:]

try:
    os.makedirs(lock_dir, mode=0o700, exist_ok=True)
except OSError as exc:
    raise SystemExit(f"error: create lock dir: {exc}")

def open_slot(slot):
    lock_path = os.path.join(lock_dir, f"slot-{slot}.lock")
    try:
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    except OSError as exc:
        raise SystemExit(f"error: open lock slot: {exc}")

    try:
        os.set_inheritable(fd, True)
    except OSError as exc:
        os.close(fd)
        raise SystemExit(f"error: fcntl lock fd: {exc}")
    return fd, lock_path

def try_acquire_any_slot():
    for slot in range(1, concurrency + 1):
        fd, lock_path = open_slot(slot)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd, slot, lock_path
        except BlockingIOError:
            os.close(fd)
        except OSError as exc:
            os.close(fd)
            raise SystemExit(f"error: flock: {exc}")
    return None, None, None

def stop_waiters(children):
    for pid in children:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        except OSError:
            pass
    for pid in children:
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass
        except OSError:
            pass

def wait_for_any_slot():
    parent_sock, child_sock = socket.socketpair()
    children = []
    try:
        for slot in range(1, concurrency + 1):
            pid = os.fork()
            if pid == 0:
                try:
                    parent_sock.close()
                    fd, _ = open_slot(slot)
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    payload = array.array("i", [fd])
                    child_sock.sendmsg(
                        [f"{slot}".encode()],
                        [(socket.SOL_SOCKET, socket.SCM_RIGHTS, payload)],
                    )
                except BaseException:
                    os._exit(1)
                os._exit(0)
            children.append(pid)
        child_sock.close()

        ready, _, _ = select.select([parent_sock], [], [], wait_seconds)
        if not ready:
            raise SystemExit(
                f"error: timed out waiting for xcodebuild slot after {wait_seconds}s; "
                "check for stuck xcodebuild processes"
            )

        msg, ancdata, _, _ = parent_sock.recvmsg(
            16,
            socket.CMSG_LEN(array.array("i").itemsize),
        )
        received = array.array("i")
        for level, ctype, data in ancdata:
            if level == socket.SOL_SOCKET and ctype == socket.SCM_RIGHTS:
                received.frombytes(data[: array.array("i").itemsize])
        if not received:
            raise SystemExit("error: failed to receive xcodebuild lock slot")
        fd = received[0]
        os.set_inheritable(fd, True)
        try:
            slot = int(msg.decode())
        except ValueError:
            slot = 0
        lock_path = os.path.join(lock_dir, f"slot-{slot}.lock")
        return fd, slot, lock_path
    finally:
        stop_waiters(children)
        parent_sock.close()
        try:
            child_sock.close()
        except OSError:
            pass

fd, slot, lock_path = try_acquire_any_slot()
if fd is None:
    waiting = 0
    try:
        for name in os.listdir(lock_dir):
            if not name.startswith("waiting-"):
                continue
            try:
                os.kill(int(name[len("waiting-"):]), 0)
                waiting += 1
            except (ValueError, ProcessLookupError):
                try:
                    os.unlink(os.path.join(lock_dir, name))
                except OSError:
                    pass
            except OSError:
                waiting += 1
    except OSError:
        pass
    msg = (
        f"==> queued: this machine runs {concurrency} tagged build(s) at once "
        f"(cores and memory; CMUX_XCODEBUILD_LOCK_CONCURRENCY=N sets it), "
        f"#{waiting + 1} in line; waiting for a slot. "
        "`cmux-ci build` builds on the fleet instead.\n"
    )
    marker = os.path.join(lock_dir, f"waiting-{os.getpid()}")
    try:
        open(marker, "w").close()
    except OSError:
        marker = None
    # reload.sh saves the original stderr on fd 4 before redirecting to the
    # log file. Surface the wait notice to the terminal so the user knows
    # they are queued, not hung. Fall back to stderr (the log) if fd 4 is
    # unavailable (e.g. when this script is run standalone).
    try:
        os.write(4, msg.encode())
    except OSError:
        sys.stderr.write(msg)
        sys.stderr.flush()
    try:
        fd, slot, lock_path = wait_for_any_slot()
    finally:
        if marker:
            try:
                os.unlink(marker)
            except OSError:
                pass

sys.path.insert(0, lib_dir)
import xcodebuild_env
clean_env = xcodebuild_env.scrub_xcodebuild_env(os.environ)

try:
    os.execvpe(command[0], command, clean_env)
except OSError as exc:
    raise SystemExit(f"error: exec: {exc}")
' "$XCODEBUILD_LOCK_DIR" "$XCODEBUILD_LOCK_CONCURRENCY" "$XCODEBUILD_LOCK_WAIT_SECONDS" "$SCRIPT_DIR/lib" "${XCODEBUILD_COMMAND[@]}" "${XCODEBUILD_ARGS[@]}"
sleep 0.2
if LC_ALL=C grep -q 'BUILD INTERRUPTED' "$RELOAD_LOG"; then
  echo "error: xcodebuild reported ** BUILD INTERRUPTED **; refusing to reuse DerivedData app artifacts" >&2
  exit 65
fi
# What runs after xcodebuild, timed (one "==> post-build timing:" line before the app is published).
POST_BUILD_START="$(reload_clock)"
POST_BUILD_TIMES=()
# The finished build's commit beside a measurement step's DerivedData (measurement_derived_data_path).
if reload_is_measurement_step && [[ "$DERIVED_DATA" == "$(measurement_derived_data_path)" ]]; then
  git -C "$SCRIPT_DIR/.." rev-parse HEAD > "$(dirname "$(dirname "$DERIVED_DATA")")/.cmux-ci-built-ref" 2>/dev/null || true
fi

FALLBACK_APP_NAME="$PRODUCT_APP_NAME"
SEARCH_APP_NAME="$APP_NAME"
APP_EXECUTABLE_NAME="$SEARCH_APP_NAME"
if [[ -n "$TAG" ]]; then
  SEARCH_APP_NAME="$PRODUCT_APP_NAME"
  APP_EXECUTABLE_NAME="$PRODUCT_APP_NAME"
fi
if [[ -n "$DERIVED_DATA" ]]; then
  APP_PATH="${DERIVED_DATA}/Build/Products/${BUILD_CONFIGURATION}/${SEARCH_APP_NAME}.app"
  if [[ ! -d "${APP_PATH}" && "$SEARCH_APP_NAME" != "$FALLBACK_APP_NAME" ]]; then
    APP_PATH="${DERIVED_DATA}/Build/Products/${BUILD_CONFIGURATION}/${FALLBACK_APP_NAME}.app"
    APP_EXECUTABLE_NAME="$FALLBACK_APP_NAME"
  fi
else
  # Probe only top-level DerivedData project directories via os.scandir (O(projects)
  # instead of walking every build artifact under ~/Library/Developer/Xcode/DerivedData).
  IFS=$'\t' read -r _found_app_path _found_app_exe < <(
    /usr/bin/python3 -I - "$HOME/Library/Developer/Xcode/DerivedData" "$BUILD_CONFIGURATION" "$SEARCH_APP_NAME" "$FALLBACK_APP_NAME" <<'PY'
import os, sys

dd_root, cfg, search_name, fallback_name = sys.argv[1:5]


def find_newest(app_name: str) -> str:
    best_mtime = -1.0
    best_app = ""
    try:
        it = os.scandir(dd_root)
    except OSError:
        return ""
    with it:
        for entry in it:
            if not entry.is_dir(follow_symlinks=True):
                continue
            app_dir = os.path.join(entry.path, "Build", "Products", cfg, f"{app_name}.app")
            bin_path = os.path.join(app_dir, "Contents", "MacOS", app_name)
            try:
                st = os.stat(bin_path)
            except OSError:
                continue
            if st.st_mtime > best_mtime:
                best_mtime = st.st_mtime
                best_app = app_dir
    return best_app


found = find_newest(search_name)
if found:
    print(f"{found}\t{search_name}")
elif search_name != fallback_name:
    fb = find_newest(fallback_name)
    if fb:
        print(f"{fb}\t{fallback_name}")
    else:
        print("\t")
else:
    print("\t")
PY
  )
  if [[ -n "${_found_app_path:-}" ]]; then
    APP_PATH="$_found_app_path"
    if [[ "$_found_app_exe" == "$FALLBACK_APP_NAME" && "$SEARCH_APP_NAME" != "$FALLBACK_APP_NAME" ]]; then
      APP_EXECUTABLE_NAME="$FALLBACK_APP_NAME"
    fi
  fi
fi
if [[ -z "${APP_PATH}" || ! -d "${APP_PATH}" ]]; then
  echo "${APP_NAME}.app not found in DerivedData" >&2
  exit 1
fi
if [[ "${CMUX_LIVE_CODE_BUILD:-0}" == "1" ]]; then
  live_code_copy_resource_bundles "$APP_PATH"
fi
POST_BUILD_MARK="$(reload_clock)"
validate_app_bundle "$APP_PATH" "$APP_EXECUTABLE_NAME"
POST_BUILD_TIMES+=("$(reload_since checks "$POST_BUILD_MARK")")
XCODEBUILD_OUTPUT_VALID=1
if [[ -n "$PACKAGE_RESOLUTION_STAMP" && -n "$PACKAGE_RESOLUTION_KEY" ]]; then
  printf '%s\n' "$PACKAGE_RESOLUTION_KEY" > "$PACKAGE_RESOLUTION_STAMP"
fi

if [[ "$LIVE_CODE_DEV" -eq 1 ]]; then
  # The compile commands patch.py reads, each module's latest over the tag's earlier builds.
  python3 "$SCRIPT_DIR/live-code/live-mode.py" merge-log --log "$RELOAD_LOG" --into "$LIVE_CODE_DEV_DIR/build/xcodebuild.log" \
    || echo "warning: live code: could not keep this build's compile commands" >&2
  # shellcheck source=scripts/live-code/lib/two-pass.sh
  source "$SCRIPT_DIR/live-code/lib/two-pass.sh"
  if live_code_list "$APP_PATH/Contents/MacOS/$APP_EXECUTABLE_NAME" "$LIVE_CODE_DEV_DIR" >/dev/null 2>&1; then
    live_code_list_sum="$(/usr/bin/python3 -I -c 'import hashlib,sys; h=hashlib.sha1();
with open(sys.argv[1],"rb") as f:
    for c in iter(lambda: f.read(65536), b""): h.update(c)
print(h.hexdigest()[:12])' "$LIVE_CODE_DEV_DIR/interposable.txt")"
    live_code_list_path="$LIVE_CODE_DEV_DIR/interposable-$live_code_list_sum.txt"
    mv -f "$LIVE_CODE_DEV_DIR/interposable.txt" "$live_code_list_path"
    if [[ "${CMUX_LIVE_CODE_INTERPOSABLE_LIST:-}" != "$live_code_list_path" && "${CMUX_LIVE_CODE_DEV_RELINK:-0}" != "1" ]]; then
      # New or removed CmuxNext symbols: link again with the new list (only the link step runs), so a
      # patch can repoint every function this build has. Its name carries its contents, so Xcode sees
      # a changed flag and relinks.
      echo "==> live code: the CmuxNext symbols changed; linking again so every one can be repointed"
      # The logged link alone, with the new list (scripts/live-code/lib/relink.py): about a minute. A second
      # reload pass re-ran every target's script phases, signing and the post-build steps, four to six minutes on a
      # warm slot, and its timer and log started over, so the first pass's time showed nowhere. A log with
      # no link for this executable, or a link that fails, still takes the second pass.
      if python3 -I "$SCRIPT_DIR/live-code/lib/relink.py" "$RELOAD_LOG" "$APP_PATH/Contents/MacOS/$APP_EXECUTABLE_NAME" \
          "$live_code_list_path" >>"$RELOAD_LOG" 2>&1; then
        echo "==> live code: linked again in place"
      else
        ( trap '' PIPE; echo "==> live code: the link alone failed; building again" ) || true
        # The exec keeps this pid, so the tag lock's supervisor is still the parent: tell the new run it holds the lock.
        # Without it the run (CMUX_RELOAD_TAG_LOCK_OWNER was unset above) waited on its own supervisor's lock for good.
        # This run's log watcher stops too: the new run starts its own, and the old one kept tailing the same log beside
        # it (#79777). A watcher that already exited is fine; under set -e a bare failed kill would end this run here.
        if [[ -n "${RELOAD_LOG_WATCHER_PID:-}" ]]; then kill "$RELOAD_LOG_WATCHER_PID" 2>/dev/null || true; fi
        # Restore the caller's streams before the new run saves them, or its summary stays in this run's log.
        exec 1>&3 2>&4 3>&- 4>&-
        exec env ${TAG:+CMUX_RELOAD_TAG_LOCK_OWNER=$PPID} CMUX_LIVE_CODE_DEV_RELINK=1 \
          CMUX_RELOAD_STARTED_AT="$RELOAD_START_TIME" CMUX_LIVE_CODE_INTERPOSABLE_LIST="$live_code_list_path" \
          "$SCRIPT_DIR/reload.sh" "${RELOAD_ORIGINAL_ARGS[@]}"
      fi
    fi
    printf '%s\n' "$live_code_list_path" > "$LIVE_CODE_DEV_DIR/interposable.path"
  else
    echo "warning: live code: the app exports no CmuxNext symbol; saves will not patch in (scripts/live-code/build.sh says why)" >&2
  fi
  [[ -f "$LIVE_CODE_DEV_DIR/sources.next.json" ]] && mv -f "$LIVE_CODE_DEV_DIR/sources.next.json" "$LIVE_CODE_DEV_DIR/sources.json"
  [[ -f "$LIVE_CODE_DEV_DIR/inputs.next.json" ]] && mv -f "$LIVE_CODE_DEV_DIR/inputs.next.json" "$LIVE_CODE_DEV_DIR/inputs.json"
fi

if [[ "${SWIFT_INCREMENTAL_DIAGNOSTICS_EFFECTIVE:-0}" -eq 1 ]]; then
  incremental_receipt="${RELOAD_LOG}.incremental.json"
  if python3 "$SCRIPT_DIR/ci/swift_incremental_diagnostics.py" \
      --log "$RELOAD_LOG" --output "$incremental_receipt"; then
    echo "==> Swift incremental diagnostics: $incremental_receipt"
  else
    echo "==> Swift incremental diagnostics parser failed; raw evidence remains in $RELOAD_LOG" >&2
  fi
fi

if [[ "$BUILD_ONLY" -ne 1 && -n "${TAG_SLUG:-}" ]]; then
  TMP_COMPAT_DERIVED_LINK="/tmp/cmux-${TAG_SLUG}"
  if [[ "$DERIVED_DATA" != "$TMP_COMPAT_DERIVED_LINK" ]]; then
    ABS_DERIVED_DATA="$(cd "$DERIVED_DATA" && pwd)"
    link_tmp_compat_derived_data "$ABS_DERIVED_DATA" "$TMP_COMPAT_DERIVED_LINK"
  fi
fi

if [[ -n "$TAG" && "$APP_NAME" != "$SEARCH_APP_NAME" ]]; then
  TAG_APP_FINAL_PATH="$(dirname "$APP_PATH")/${APP_NAME}.app"
  TAG_APP_STAGING_PATH="$(dirname "$APP_PATH")/.${APP_NAME}.reload-$$.app"
  rm -rf "$TAG_APP_STAGING_PATH"
  POST_BUILD_MARK="$(reload_clock)"
  /bin/cp -cR "$APP_PATH" "$TAG_APP_STAGING_PATH"
  INFO_PLIST="$TAG_APP_STAGING_PATH/Contents/Info.plist"
  if [[ -f "$INFO_PLIST" ]]; then
    plist_edit set-string CFBundleName "$APP_NAME"
    plist_edit set-string CFBundleDisplayName "$APP_NAME"
    plist_edit set-string CFBundleIdentifier "$BUNDLE_ID"
    plist_edit set-string CrProductDirName "${BUNDLE_ID}/Chromium"
    # The commit the build was made from, as the nightly stamps it, plus whether tracked files had
    # local changes then. try-pr sorts a PR against it (scripts/cmux-next/try-pr.sh), and crash
    # reports name it (CrashReportIdentity).
    plist_edit delete CMUXCommit
    plist_edit delete CMUXCommitDirty
    if [[ -n "$build_commit" ]]; then
      plist_edit set-string CMUXCommit "$build_commit"
      plist_edit set-bool CMUXCommitDirty "$build_dirty"
    fi
    # Which branch or PR and when: a DEV build's window names its build (DevBuildMark). CMUX_BUILD_BRANCH names it
    # where the checkout is detached (a warm slot builds a detached commit; loop.py passes the slot's branch).
    plist_edit delete CMUXBranch
    plist_edit delete CMUXBuildTime
    build_branch="${CMUX_BUILD_BRANCH:-$(git symbolic-ref --short -q HEAD 2>/dev/null || true)}"
    [[ -n "$build_branch" ]] && plist_edit set-string CMUXBranch "$build_branch"
    plist_edit set-string CMUXBuildTime "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -n "${TAG_SLUG:-}" ]]; then
      APP_SUPPORT_DIR="$HOME/Library/Application Support/cmux"
      CMUXD_SOCKET="${APP_SUPPORT_DIR}/cmuxd-dev-${TAG_SLUG}.sock"
      CMUX_SOCKET_PATH_VALUE="/tmp/cmux-debug-${TAG_SLUG}.sock"
      CMUX_DEBUG_LOG="/tmp/cmux-debug-${TAG_SLUG}.log"
      CMUX_AUTH_CALLBACK_SCHEME_VALUE="cmux-dev-${TAG_SLUG}"
      if [[ "$BUILD_ONLY" -ne 1 && "$NO_GLOBAL_CLI_LINKS" != "1" ]]; then
        # Best effort and quiet: another account's file here (fleet Macs run jobs as separate GUI users sharing /tmp)
        # is "Permission denied", which is not this build's failure.
        { echo "$CMUX_DEBUG_LOG" > /tmp/cmux-last-debug-log-path; } 2>/dev/null || true
      fi
      plist_edit ensure-dict LSEnvironment
      set_plist_url_scheme "$INFO_PLIST" "$CMUX_AUTH_CALLBACK_SCHEME_VALUE"
      set_plist_env "$INFO_PLIST" CMUX_BUNDLE_ID "$BUNDLE_ID"
      set_plist_env "$INFO_PLIST" CMUXD_UNIX_PATH "$CMUXD_SOCKET"
      set_plist_env "$INFO_PLIST" CMUX_SOCKET_PATH "$CMUX_SOCKET_PATH_VALUE"
      set_plist_env "$INFO_PLIST" CMUX_DEBUG_LOG "$CMUX_DEBUG_LOG"
      set_plist_env "$INFO_PLIST" CMUX_TAG "$TAG_SLUG"
      # Keep Cloud dogfood policy in the artifact so Finder and HQ cache
      # restores enable both gates on the Mac that actually launches it.
      # The app additionally requires a compiled Debug identity before using it.
      case "${CMUX_DEV_CLOUD_ENABLED:-1}" in
        0|1) ;;
        *) echo "error: CMUX_DEV_CLOUD_ENABLED must be 0 or 1" >&2; exit 1 ;;
      esac
      plist_edit set-bool CMUXCloudDogfoodEnabled "${CMUX_DEV_CLOUD_ENABLED:-1}"
      # Swift live mode's mark (LiveCode.isLive): only a live code build (scripts/live-code/build.sh) has it.
      plist_edit delete CMUXLiveCodeBuild
      if [[ "${CMUX_LIVE_CODE_BUILD:-0}" == "1" ]]; then
        plist_edit set-bool CMUXLiveCodeBuild true
      fi
      if [[ "${LIVE_CODE_DEV:-0}" -eq 1 ]]; then
        # The tag's own live folder: two tagged DEV apps never load each other's patches.
        set_plist_env "$INFO_PLIST" CMUX_LIVE_CODE_DIR "$LIVE_CODE_DEV_DIR/live-code"
      fi
      set_plist_env "$INFO_PLIST" CMUX_AUTH_CALLBACK_SCHEME "$CMUX_AUTH_CALLBACK_SCHEME_VALUE"
      set_plist_env "$INFO_PLIST" CMUX_SOCKET_ENABLE "1"
      set_plist_env "$INFO_PLIST" CMUX_SOCKET_MODE "allowAll"
      set_plist_env "$INFO_PLIST" CMUX_REMOTE_DAEMON_ALLOW_LOCAL_BUILD "1"
      set_plist_env "$INFO_PLIST" CMUXTERM_REPO_ROOT "$PWD"
      BUNDLED_APP_PATH="$TAG_APP_FINAL_PATH"
      # --keep-app: the kept bundle will be swapped into the installed tagged app's path
      # (CMUX_RELOAD_INSTALLED_APP, when it is built in other derived data), so it names that one.
      if [[ "$BUILD_ONLY" -eq 1 && -n "$KEEP_APP" ]]; then
        BUNDLED_APP_PATH="${CMUX_RELOAD_INSTALLED_APP:-$TAG_APP_FINAL_PATH}"
      elif [[ "$BUILD_ONLY" -eq 1 ]]; then
        BUNDLED_APP_PATH="$TAG_APP_STAGING_PATH"
      fi
      set_plist_env "$INFO_PLIST" CMUX_BUNDLED_CLI_PATH "$BUNDLED_APP_PATH/Contents/Resources/bin/cmux"
      set_plist_env "$INFO_PLIST" CMUX_SHELL_INTEGRATION_DIR "$BUNDLED_APP_PATH/Contents/Resources/shell-integration"
      set_plist_env "$INFO_PLIST" CMUX_PORT "$CMUX_DEV_PORT"
      set_plist_env "$INFO_PLIST" CMUX_PORT_END "$CMUX_DEV_PORT_END"
      set_plist_env "$INFO_PLIST" CMUX_PORT_RANGE "$CMUX_DEV_PORT_RANGE"
      set_plist_env "$INFO_PLIST" PORT "$CMUX_DEV_PORT"
      set_plist_env "$INFO_PLIST" CMUX_AUTH_WWW_ORIGIN "$CMUX_AUTH_WWW_ORIGIN_VALUE"
      set_plist_env "$INFO_PLIST" CMUX_WWW_ORIGIN "$CMUX_WWW_ORIGIN_VALUE"
      if [[ -n "${CMUX_DEV_BACKEND_URL:-}" ]]; then
        set_plist_env "$INFO_PLIST" CMUX_DEV_BACKEND_URL "$CMUX_DEV_BACKEND_URL"
        set_plist_env "$INFO_PLIST" CMUX_DEV_BACKEND_TRANSPORT direct
        set_plist_env "$INFO_PLIST" CMUX_DEV_BACKEND_TAILSCALE_HOST cmux-dev-backend-1.tail137216.ts.net
      fi
      set_plist_env "$INFO_PLIST" CMUX_API_BASE_URL "$CMUX_DEV_API_BASE_URL_VALUE"
      set_plist_env "$INFO_PLIST" CMUX_VM_API_BASE_URL "$CMUX_DEV_API_BASE_URL_VALUE"
      if [[ "$PROD_AUTH" -eq 1 ]]; then
        set_plist_env "$INFO_PLIST" CMUX_AUTH_ENVIRONMENT production
        # cmux NEXT picks its Cloud at launch (cmux-cloud-environment `resolve`), and a DEV bundle's default is
        # the dev Workers, with their own accounts. A production build (cmux-ci build cmux --production, the
        # fleet's default for a build made for a person) seeds every launch with production, where the person's
        # own cmux.com account signs in. Leo: "why is the stuff so weird to log in to dev builds?"
        set_plist_env "$INFO_PLIST" CMUX_NEXT_CLOUD_ENV prod
      fi
      if [[ -n "$AUTH_CREDENTIALS_FILE" ]]; then
        set_plist_env "$INFO_PLIST" CMUX_AUTH_CREDENTIALS_FILE "$AUTH_CREDENTIALS_FILE"
      fi
      if [[ -n "$AUTH_PROFILE" ]]; then
        set_plist_env "$INFO_PLIST" CMUX_DEV_AUTH_PROFILE "$AUTH_PROFILE"
        set_plist_env "$INFO_PLIST" CMUX_DEV_AUTH_REPLACE_SESSION "1"
      fi
      if [[ "$BUILD_ONLY" -ne 1 && -S "$CMUXD_SOCKET" ]]; then
        for PID in $(lsof -t "$CMUXD_SOCKET" 2>/dev/null); do
          kill "$PID" 2>/dev/null || true
        done
        rm -f "$CMUXD_SOCKET"
      fi
    fi
    plist_edits_apply "$INFO_PLIST" || { echo "error: could not write the tagged app's Info.plist ($INFO_PLIST)" >&2; exit 1; }
  fi
  APP_PATH="$TAG_APP_STAGING_PATH"
  POST_BUILD_TIMES+=("$(reload_since "tag copy+plist" "$POST_BUILD_MARK")")
fi

CLI_PATH="$(dirname "$APP_PATH")/cmux"

# Ensure helper binaries are present (needed for both launch and no-launch).
if [[ -d "$PWD/ghostty" ]]; then
  BIN_DIR="$APP_PATH/Contents/Resources/bin"
  GHOSTTY_HELPER_DEST="$BIN_DIR/ghostty"
  if [[ -x "$GHOSTTY_HELPER_DEST" ]]; then
    echo "Preserving Xcode-built ghostty CLI helper at $GHOSTTY_HELPER_DEST"
  elif [[ "${CMUX_SKIP_ZIG_BUILD:-}" == "1" ]]; then
    echo "Skipping direct ghostty CLI helper zig build (CMUX_SKIP_ZIG_BUILD=1)"
  else
    mkdir -p "$BIN_DIR"
    "$PWD/scripts/build-ghostty-cli-helper.sh" --output "$GHOSTTY_HELPER_DEST"
  fi
fi
# The Screen Sharing helper, when this build has its binary (CMUX_NEXT_SCREEN_HELPER_BIN, above)
# but the app came out without it: the Xcode phase's only declared output is its stamp in
# TARGET_TEMP_DIR, so a reused DerivedData (fleet slots) whose app bundle was removed or rebuilt
# while the stamp stayed skips the phase, and the app falls back to sharing from its own process.
# Bundle the same binary into the final app here, named and signed as the phase would.
cmux_screen_helper_bins=("$APP_PATH/Contents/Library/"*" Helper.app/Contents/MacOS/cmux-screen-sharing")
if [[ -x "${cmux_screen_helper_bins[0]}" ]]; then
  echo "Preserving Xcode-built Screen Sharing helper at ${cmux_screen_helper_bins[0]%/Contents/MacOS/*}"
elif [[ -n "${CMUX_NEXT_SCREEN_HELPER_BIN:-}" && -x "$PWD/scripts/cmux-next/bundle-screen-sharing-helper.sh" ]]; then
  echo "==> cmux-next: the Bundle Screen Sharing helper phase did not run; bundling it into $APP_PATH"
  env CONFIGURATION="$BUILD_CONFIGURATION" CMUX_NEXT_REQUIRE_SCREEN_HELPER=1 \
    EXPANDED_CODE_SIGN_IDENTITY="${CMUX_DEV_SIGN_IDENTITY:-}" CMUX_TIMESTAMP=none \
    "$PWD/scripts/cmux-next/bundle-screen-sharing-helper.sh" --app "$APP_PATH" || exit 1
fi
# The Bundle cmux-tui phase already placed the same-tree cmux-tui (or the pin
# with CMUX_NEXT_TUI_MODE=pin, or CMUX_NEXT_TUI_BIN); refuse anything else.
cmux_next_tui_version="$APP_PATH/Contents/Resources/bin/cmux-tui.version"
cmux_next_tui_source="$(awk -F= '$1=="source"{print $2}' "$cmux_next_tui_version" 2>/dev/null || true)"
case "$cmux_next_tui_source" in
  tree-hosted|tree-local-build|pinned-hosted|override)
    echo "Bundled cmux-tui: $(tr '\n' ' ' < "$cmux_next_tui_version")"
    ;;
  *)
    echo "error: cmux-next bundle carries cmux-tui source '${cmux_next_tui_source:-none}', not the same-tree hosted build; see $cmux_next_tui_version" >&2
    exit 1
    ;;
esac
# Embed a self-describing local git build manifest (`Contents/Resources/cmux-build-manifest.json`)
# and compact `CMUXIncludedPRs` Info.plist summary before codesign seals the bundle so every dev
# build immediately reports its branch, commit, tree OID, base merge-base, included PRs, and
# dedup/supersede keys without any network calls.
if [[ -f "$SCRIPT_DIR/cmux-dev-manifest.py" && -d "$APP_PATH/Contents/Resources" ]]; then
  _manifest_branch="${build_branch:-${CMUX_BUILD_BRANCH:-}}"
  _manifest_prs="$(
    python3 "$SCRIPT_DIR/cmux-dev-manifest.py" generate \
      --repo "$PWD" \
      --output "$APP_PATH/Contents/Resources/cmux-build-manifest.json" \
      --configuration "${BUILD_CONFIGURATION:-Debug}" \
      ${TAG_SLUG:+--tag "$TAG_SLUG"} \
      ${_manifest_branch:+--branch "$_manifest_branch"} \
      --print-prs 2>/dev/null || true
  )"
  if [[ -n "$_manifest_prs" && -f "$APP_PATH/Contents/Info.plist" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CMUXIncludedPRs $_manifest_prs" "$APP_PATH/Contents/Info.plist" 2>/dev/null \
      || /usr/libexec/PlistBuddy -c "Add :CMUXIncludedPRs string $_manifest_prs" "$APP_PATH/Contents/Info.plist" 2>/dev/null || true
  fi
fi
POST_BUILD_MARK="$(reload_clock)"
if command -v xattr >/dev/null 2>&1; then
  xattr -cr "$APP_PATH" || true
fi
# Ad hoc unless CMUX_DEV_SIGN_IDENTITY names an identity (scripts/lib/dev-sign-identity.sh).
# A set identity this host lacks, or one codesign fails with, fails here; it never falls
# back to ad hoc or unsigned. No --deep: nested helpers keep their own signatures.
cmux_dev_sign_identity_ready || exit 1
if ! /usr/bin/codesign --force --sign "${CMUX_DEV_SIGN_IDENTITY:--}" --timestamp=none --generate-entitlement-der "$APP_PATH" >/dev/null 2>&1; then
  if [[ "${CMUX_ALLOW_UNSIGNED_DEV_APP:-}" == "1" && "${CMUX_DEV_SIGN_IDENTITY:--}" == "-" ]]; then
    echo "warning: codesign failed for $APP_PATH; continuing because CMUX_ALLOW_UNSIGNED_DEV_APP=1" >&2
  else
    echo "error: codesign failed for $APP_PATH${CMUX_DEV_SIGN_IDENTITY:+ with CMUX_DEV_SIGN_IDENTITY '$CMUX_DEV_SIGN_IDENTITY'}" >&2
    exit 1
  fi
fi
# The browser host the bundle phase placed beside bin/cmux (the daemon runs its
# sibling): present, signed like the daemon, and `version` runs.
POST_BUILD_TIMES+=("$(reload_since "xattr+codesign" "$POST_BUILD_MARK")")
POST_BUILD_MARK="$(reload_clock)"
"$PWD/scripts/cmux-next/check-bundled-browser-host.sh" "$APP_PATH" || exit 1
POST_BUILD_TIMES+=("$(reload_since "browser-host check" "$POST_BUILD_MARK")")
POST_BUILD_TIMES+=("$(reload_since total "$POST_BUILD_START")")
POST_BUILD_TIMING_LINE="$(printf '%s, ' "${POST_BUILD_TIMES[@]}")"
echo "==> post-build timing: ${POST_BUILD_TIMING_LINE%, }"

TAG_LAUNCHD_LABEL=""
TAG_LAUNCHD_DOMAIN=""
if [[ -n "${TAG_SLUG:-}" ]]; then
  TAG_LAUNCHD_LABEL="${BUNDLE_ID}.reload"
  TAG_LAUNCHD_DOMAIN="gui/$(id -u)"
fi

# Terminate the existing same-tag instance before replacing its bundle. The
# running process resolves SwiftPM resources through its app path; removing
# that path first can make Bundle.module trap during startup while the old
# process is still initializing.
if [[ -n "$TAG" && "$BUILD_ONLY" -ne 1 ]]; then
  TAG_PROCESS_PATTERN="${APP_NAME}.app/Contents/MacOS/${PRODUCT_APP_NAME}"
  # A startup process may not service its quit request yet. Do not replace the
  # resource-bearing bundle while it is still mapped: the helper waits for the
  # clean quit (it saves sessions and agent wake states), sends a second
  # SIGTERM (the app's force exit) after a bounded window, never SIGKILLs, and
  # fails (stopping this script under set -e) when the app is still running.
  cmux_stop_app_instances "$BUNDLE_ID" "$TAG_PROCESS_PATTERN" \
    "${XCODEBUILD_SOURCE_APP_PATH:+$XCODEBUILD_SOURCE_APP_PATH/Contents/MacOS/${PRODUCT_APP_NAME}}"
  # That quit keeps the old build's helpers (the terminal owner, acpmux, the Chief host, files-host),
  # as a shipped app's quit does; the build is being replaced, so end the tree the old bundle
  # started, also for a build older than its own reaper (issue 55842, scripts/dev-build.py).
  # CMUX_DEV_KEEP_HELPERS=1 keeps them, to test that terminals survive a reload.
  if [[ "${CMUX_DEV_KEEP_HELPERS:-0}" != 1 && "$NAME_SET" -eq 0 && "$TAG_SLUG" != next ]]; then
    python3 "$SCRIPT_DIR/dev-build.py" stop --tag "$TAG_SLUG" \
      || echo "warning: some processes of the old ${APP_NAME} build are still running (scripts/dev-build.py list)" >&2
  fi
  # Tagged --launch runs are handed off to launchd so they survive the terminal
  # or automation process that invoked reload.sh. Remove a still-registered
  # prior job before publishing the replacement bundle.
  /bin/launchctl bootout "$TAG_LAUNCHD_DOMAIN/$TAG_LAUNCHD_LABEL" >/dev/null 2>&1 || true
  /bin/launchctl remove "$TAG_LAUNCHD_LABEL" >/dev/null 2>&1 || true
fi

if [[ "$BUILD_ONLY" -eq 1 && -n "${TAG_APP_STAGING_PATH:-}" ]]; then
  # Keep the staged artifact separate from the running tagged app. This mode is
  # explicitly for compilation/validation and must not mutate the active bundle.
  APP_PATH="$TAG_APP_STAGING_PATH"
elif [[ -n "${TAG_APP_FINAL_PATH:-}" && -n "${TAG_APP_STAGING_PATH:-}" ]]; then
  rm -rf "$TAG_APP_FINAL_PATH"
  mv "$TAG_APP_STAGING_PATH" "$TAG_APP_FINAL_PATH"
  # xcodebuild registered its raw product under the tag's bundle id. Leave the
  # tagged bundle as the only one, so a launch by bundle id (notification
  # click, URL, Dock) never starts the raw copy without the tagged environment.
  if [[ -n "${XCODEBUILD_SOURCE_APP_PATH:-}" && -d "$XCODEBUILD_SOURCE_APP_PATH" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
      -u "$XCODEBUILD_SOURCE_APP_PATH" >/dev/null 2>&1 || true
  fi
  APP_PATH="$TAG_APP_FINAL_PATH"
fi
CLI_PATH="$APP_PATH/Contents/Resources/bin/cmux"

if [[ "$BUILD_ONLY" -eq 1 ]]; then
  CAN_PUBLISH_RELOAD_STATE=0
  RELOAD_PUBLICATION_SKIP_REASON="build-only mode left the running tagged app and tag state unchanged"
elif [[ -n "$TAG" ]] && ! wait_for_tag_socket_lock_release "/tmp/cmux-debug-${TAG_SLUG}.sock"; then
  CAN_PUBLISH_RELOAD_STATE=0
fi
if [[ "$CAN_PUBLISH_RELOAD_STATE" -eq 1 && -n "${TAG_SLUG:-}" ]]; then
  # A forced quit can release the flock without running the app's synchronous
  # cleanup hook. Re-run the liveness-gated cleanup after the process is gone,
  # and publish this reload's marker and pointer while the same tag lock is
  # still held. This closes the handoff window where a parallel reload could
  # publish state for a socket it does not own.
  RELOAD_PUBLISH_CLI_PATH=""
  if [[ "$NO_GLOBAL_CLI_LINKS" != "1" && -x "$CLI_PATH" ]]; then
    RELOAD_PUBLISH_CLI_PATH="$CLI_PATH"
  fi
  if ! cleanup_stale_tag_state \
      "$TAG_SLUG" \
      "/tmp/cmux-debug-${TAG_SLUG}.sock" \
      "/tmp/cmux-debug-${TAG_SLUG}.sock" \
      "$RELOAD_PUBLISH_CLI_PATH"; then
    # A replacement process may have reclaimed this tag while the old app was
    # terminating. Do not overwrite its discovery marker or ambient CLI pointer.
    CAN_PUBLISH_RELOAD_STATE=0
    RELOAD_PUBLICATION_SKIP_REASON="tag socket stayed live or its lock is owned by a replacement instance"
  fi
fi
if [[ "$CAN_PUBLISH_RELOAD_STATE" -eq 1 && "$NO_GLOBAL_CLI_LINKS" != "1" ]]; then
  # The pointer itself was published in the tag-lock transaction above. These
  # convenience links/shims do not participate in socket ownership and can be
  # updated after the transaction without changing discovery semantics.
  if ! publish_reload_cli_links "$CLI_PATH"; then
    CAN_PUBLISH_RELOAD_STATE=0
    RELOAD_PUBLICATION_SKIP_REASON="could not update the ambient CLI convenience links"
  fi
fi

if [[ "$LAUNCH" -eq 1 ]]; then
  # The agent chat that launches a tag owns it: `dev-build.py stop --all-idle` ends the build once
  # that chat is closed (issue 55842).
  if [[ -n "${TAG_SLUG:-}" && -n "${ACPMUX_SESSION_ID:-}" ]]; then
    python3 "$SCRIPT_DIR/dev-build.py" claim --tag "$TAG_SLUG" --quiet || true
  fi
  # Every launch also ends the other tags nobody uses any more: an app whose chat closed or has
  # been idle for CMUX_DEV_BUILD_IDLE_HOURS, or helpers whose app is gone (issue 63351: nothing
  # ran the sweep, and a Mac kept a 42-hour-idle chat's build and its 83 processes). --detach runs
  # it in its own session and returns at once (log: ~/.local/state/cmux/dev-builds/sweep.log), so
  # the launch never waits on it. CMUX_DEV_BUILD_SWEEP=0 skips it.
  if [[ -n "${TAG_SLUG:-}" && "${CMUX_DEV_BUILD_SWEEP:-1}" != 0 ]]; then
    python3 "$SCRIPT_DIR/dev-build.py" stop --all-idle --except "$TAG_SLUG" --detach </dev/null || true
  fi
  if [[ -z "$TAG" ]]; then
    # Non-tag mode: kill any running instance (across any DerivedData path) to avoid socket conflicts.
    cmux_stop_app_instances "$BUNDLE_ID" "/${BASE_APP_NAME}.app/Contents/MacOS/${BASE_APP_NAME}"
  fi

  # Avoid inheriting cmux/ghostty environment variables from the terminal that
  # runs this script (often inside another cmux instance), which can cause
  # socket and resource-path conflicts.
  OPEN_CLEAN_ENV=(
    env
    -u CMUX_SOCKET
    -u CMUX_SOCKET_PASSWORD
    -u CMUX_SOCKET_PATH
    -u CMUX_WORKSPACE_ID
    -u CMUX_SURFACE_ID
    -u CMUX_TAB_ID
    -u CMUX_PANEL_ID
    -u CMUXD_UNIX_PATH
    -u CMUX_TAG
    # A launch from an acpmux agent inherits its daemon's home and socket: the
    # build would share that daemon and hand it off as its own outdated one.
    -u ACPMUX_HOME
    -u ACPMUX_SOCKET
    -u ACPMUX_ENV
    -u ACPMUX_SESSION_ID
    -u ACPMUX_SESSION_NAME
    -u CMUX_DEBUG_LOG
    -u CMUX_BUNDLE_ID
    -u CMUX_BUNDLED_CLI_PATH
    -u CMUX_SHELL_INTEGRATION
    -u CMUX_SHELL_INTEGRATION_DIR
    -u CMUX_LOAD_GHOSTTY_ZSH_INTEGRATION
    -u CMUX_AUTH_ENVIRONMENT
    -u CMUX_STACK_PROJECT_ID
    -u CMUX_STACK_PUBLISHABLE_CLIENT_KEY
    -u CMUX_AUTH_CREDENTIALS_FILE
    -u CMUX_DEV_AUTH_PROFILE
    -u CMUX_DEV_AUTH_REPLACE_SESSION
    -u CMUX_DOGFOOD_STACK_EMAIL
    -u CMUX_DOGFOOD_STACK_PASSWORD
    -u CMUX_UITEST_STACK_EMAIL
    -u CMUX_UITEST_STACK_PASSWORD
    -u GHOSTTY_BIN_DIR
    -u GHOSTTY_RESOURCES_DIR
    -u GHOSTTY_SHELL_FEATURES
    -u GHOSTTY_SURFACE_ID
    # Dev shells (including CI/Codex) often force-disable paging by exporting these.
    # Don't leak that into cmux, otherwise `git diff` won't page even with PAGER=less.
    -u GIT_PAGER
    -u GH_PAGER
    -u TERMINFO
    -u XDG_DATA_DIRS
  )

  # DEBUG dogfood auto-sign-in needs no env injection here: the in-app resolver
  # reads ~/.secrets/cmuxterm-dev.env (then ~/.secrets/cmux.env) directly on
  # launch, which fires for every launch method including Finder / the CMUX Tag
  # Opener that this script's TAG_LAUNCH_ENV never reaches. Exporting the Stack
  # password into the long-lived GUI process environment would leak it to every
  # child terminal/CLI it spawns, for zero added coverage, so we deliberately do
  # not set CMUX_UITEST_STACK_* here.
  LAUNCH_AUTH_CALLBACK_SCHEME="cmux-dev"
  if [[ -n "${TAG_SLUG:-}" ]]; then
    LAUNCH_AUTH_CALLBACK_SCHEME="cmux-dev-${TAG_SLUG}"
  fi
  TAG_LAUNCH_ENV=(
    CMUX_TAG="${TAG_SLUG:-}"
    CMUX_BUNDLE_ID="$BUNDLE_ID"
    CMUX_AUTH_CALLBACK_SCHEME="$LAUNCH_AUTH_CALLBACK_SCHEME"
    CMUX_SOCKET_ENABLE=1
    CMUX_SOCKET_MODE=allowAll
    CMUX_DEBUG_LOG="$CMUX_DEBUG_LOG"
    CMUX_REMOTE_DAEMON_ALLOW_LOCAL_BUILD=1
    CMUXTERM_REPO_ROOT="$PWD"
    CMUX_BUNDLED_CLI_PATH="$CLI_PATH"
    CMUX_SHELL_INTEGRATION_DIR="$APP_PATH/Contents/Resources/shell-integration"
    CMUX_PORT="$CMUX_DEV_PORT"
    CMUX_PORT_END="$CMUX_DEV_PORT_END"
    CMUX_PORT_RANGE="$CMUX_DEV_PORT_RANGE"
    PORT="$CMUX_DEV_PORT"
    CMUX_AUTH_WWW_ORIGIN="$CMUX_AUTH_WWW_ORIGIN_VALUE"
    CMUX_WWW_ORIGIN="$CMUX_WWW_ORIGIN_VALUE"
    CMUX_API_BASE_URL="$CMUX_DEV_API_BASE_URL_VALUE"
    CMUX_VM_API_BASE_URL="$CMUX_DEV_API_BASE_URL_VALUE"
  )
  if [[ "$PROD_AUTH" -eq 1 ]]; then
    TAG_LAUNCH_ENV+=(CMUX_AUTH_ENVIRONMENT=production CMUX_NEXT_CLOUD_ENV=prod)
  fi
  # cmux-next Debug builds load the agent pane from this loopback Vite dev
  # server instead of the bundled page (webviews/src/agent-session/acpmux/README.md).
  if [[ -n "${CMUX_NEXT_AGENT_PANE_DEV_URL:-}" ]]; then
    TAG_LAUNCH_ENV+=(CMUX_NEXT_AGENT_PANE_DEV_URL="$CMUX_NEXT_AGENT_PANE_DEV_URL")
  fi
  # ... and every other page from the `bun run dev:pages` server (PageDevServer).
  if [[ -n "${CMUX_NEXT_PAGES_DEV_URL:-}" ]]; then
    TAG_LAUNCH_ENV+=(CMUX_NEXT_PAGES_DEV_URL="$CMUX_NEXT_PAGES_DEV_URL")
  elif [[ -n "$LIVE_WEB_URL" ]]; then
    # The live web UI above: one server for the pages and the agent chat. A page or chat opened
    # before it answers gets its bundled files, and the next open gets the server's.
    TAG_LAUNCH_ENV+=(CMUX_NEXT_PAGES_DEV_URL="$LIVE_WEB_URL")
    [[ -n "${CMUX_NEXT_AGENT_PANE_DEV_URL:-}" ]] || TAG_LAUNCH_ENV+=(CMUX_NEXT_AGENT_PANE_DEV_URL="$LIVE_WEB_URL")
  fi
  if [[ -n "$AUTH_CREDENTIALS_FILE" ]]; then
    TAG_LAUNCH_ENV+=(CMUX_AUTH_CREDENTIALS_FILE="$AUTH_CREDENTIALS_FILE")
  fi
  if [[ -n "$AUTH_PROFILE" ]]; then
    TAG_LAUNCH_ENV+=(
      CMUX_DEV_AUTH_PROFILE="$AUTH_PROFILE"
      CMUX_DEV_AUTH_REPLACE_SESSION=1
    )
  fi
  # nx-remote GUI jobs (cmuxterm-hq build-host/README.md): the tagged launch below
  # runs through `env -i`, so pass on the job's markers when the caller has them.
  # NX_REMOTE=1: the app asks for no notification permission (DesktopNotifier);
  # ACPMUX_AGENT_LAUNCH=deny: the app's acpmux starts no agent.
  for NX_PASS_VAR in NX_REMOTE ACPMUX_AGENT_LAUNCH; do
    if [[ -n "${!NX_PASS_VAR:-}" ]]; then
      TAG_LAUNCH_ENV+=("$NX_PASS_VAR=${!NX_PASS_VAR}")
    fi
  done

  LAUNCH_CMD=()
  LAUNCH_RETRY_CMD=()
  if [[ -n "${TAG_SLUG:-}" ]]; then
    # Launch tagged apps through an explicit one-shot launchd job. `launchctl
    # submit` infers KeepAlive for app executables, which relaunches the app after
    # the user chooses Quit. A loaded plist with KeepAlive=false still survives
    # the invoking terminal/automation process, while a normal exit stays exited.
    # It also avoids LaunchServices reusing stale LSEnvironment values.
    APP_EXECUTABLE="$APP_PATH/Contents/MacOS/${PRODUCT_APP_NAME}"
    if [[ ! -x "$APP_EXECUTABLE" ]]; then
      echo "error: tagged app executable not found: $APP_EXECUTABLE" >&2
      exit 1
    fi
    CMUX_TAG_LAUNCH_LOG_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/cmux-launch-${TAG_SLUG}.XXXXXX")"
    chmod 0700 "$CMUX_TAG_LAUNCH_LOG_DIRECTORY"
    TAG_LAUNCH_LOG="$CMUX_TAG_LAUNCH_LOG_DIRECTORY/launch.out"
    (umask 077 && : > "$TAG_LAUNCH_LOG")
    chmod 0600 "$TAG_LAUNCH_LOG"
    if [[ -n "${CMUX_SOCKET_PATH_VALUE:-}" ]]; then
      TAG_LAUNCH_ENV+=(
        CMUX_SOCKET_PATH="$CMUX_SOCKET_PATH_VALUE"
        CMUXD_UNIX_PATH="$CMUXD_SOCKET"
      )
    fi
    TAG_LAUNCH_PLIST="$CMUX_TAG_LAUNCH_LOG_DIRECTORY/$TAG_LAUNCHD_LABEL.plist"
    # A launchd job inherits the GUI domain environment even when the plist has
    # its own EnvironmentVariables dictionary. That domain can contain stale
    # test/socket overrides from another dev session. Run through `env -i` so
    # the app receives only the ordinary user context and this tag's explicit
    # values; `env` execs the app in place, so launchd still tracks its lifetime.
    # Write the full launchd plist in one python3 -I plistlib.dump call instead
    # of 10-25 sequential /usr/bin/plutil spawns and 3 `id -un` subshells.
    /usr/bin/python3 -I - \
      "$TAG_LAUNCH_PLIST" "$TAG_LAUNCHD_LABEL" "$TAG_LAUNCH_LOG" \
      "${HOME:-}" "${SHELL:-/bin/zsh}" "${TMPDIR:-/tmp}" "${SSH_AUTH_SOCK:-}" \
      ${TAG_LAUNCH_ENV[@]+"${TAG_LAUNCH_ENV[@]}"} "$APP_EXECUTABLE" <<'PY'
import os, plistlib, pwd, sys

plist_path, label, log_path, home_val, shell_val, tmpdir_val, ssh_sock = sys.argv[1:8]
tail_args = sys.argv[8:]
user_name = pwd.getpwuid(os.getuid()).pw_name
if not home_val:
    home_val = f"/Users/{user_name}"
prog_args = [
    "/usr/bin/env",
    "-i",
    f"HOME={home_val}",
    f"USER={user_name}",
    f"LOGNAME={user_name}",
    f"SHELL={shell_val}",
    "PATH=/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
    f"TMPDIR={tmpdir_val}",
]
if ssh_sock:
    prog_args.append(f"SSH_AUTH_SOCK={ssh_sock}")
prog_args.extend(tail_args)

payload = {
    "Label": label,
    "ProgramArguments": prog_args,
    "RunAtLoad": True,
    "KeepAlive": False,
    "ProcessType": "Interactive",
    "StandardOutPath": log_path,
    "StandardErrorPath": log_path,
}
fd = os.open(plist_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    with os.fdopen(fd, "wb") as f:
        plistlib.dump(payload, f, fmt=plistlib.FMT_XML)
    os.chmod(plist_path, 0o600)
except Exception:
    try:
        os.unlink(plist_path)
    except OSError:
        pass
    raise
PY
    if ! /bin/launchctl bootstrap "$TAG_LAUNCHD_DOMAIN" "$TAG_LAUNCH_PLIST"; then
      echo "error: failed to bootstrap one-shot tagged launch job: $TAG_LAUNCHD_LABEL" >&2
      exit 1
    fi
  else
    { echo "/tmp/cmux-debug.sock" > /tmp/cmux-last-socket-path; } 2>/dev/null || true
    { echo "/tmp/cmux-debug.log" > /tmp/cmux-last-debug-log-path; } 2>/dev/null || true
    if [[ -n "${CMUX_SOCKET_PATH_VALUE:-}" ]]; then
      # Ensure explicit socket paths win even if the caller has CMUX_* overrides.
      LAUNCH_CMD=("${OPEN_CLEAN_ENV[@]}" "${TAG_LAUNCH_ENV[@]}" CMUX_SOCKET_PATH="$CMUX_SOCKET_PATH_VALUE" CMUXD_UNIX_PATH="$CMUXD_SOCKET" open -g "$APP_PATH")
      LAUNCH_RETRY_CMD=("${OPEN_CLEAN_ENV[@]}" "${TAG_LAUNCH_ENV[@]}" CMUX_SOCKET_PATH="$CMUX_SOCKET_PATH_VALUE" CMUXD_UNIX_PATH="$CMUXD_SOCKET" open -n -g "$APP_PATH")
    else
      LAUNCH_CMD=("${OPEN_CLEAN_ENV[@]}" "${TAG_LAUNCH_ENV[@]}" open -g "$APP_PATH")
      LAUNCH_RETRY_CMD=("${OPEN_CLEAN_ENV[@]}" "${TAG_LAUNCH_ENV[@]}" open -n -g "$APP_PATH")
    fi
  fi

  if [[ "${#LAUNCH_CMD[@]}" -gt 0 ]] && ! ${LAUNCH_CMD[@]+"${LAUNCH_CMD[@]}"}; then
    echo "warning: open -g failed; retrying launch with open -n -g" >&2
    ${LAUNCH_RETRY_CMD[@]+"${LAUNCH_RETRY_CMD[@]}"}
  fi

  # Safety: ensure only one instance is running.
  sleep 0.2
  # macOS ships Bash 3.2 without mapfile/readarray; pgrep emits one PID per line.
  # shellcheck disable=SC2207
  PIDS=($(pgrep -f "${APP_PATH}/Contents/MacOS/" || true))
  if [[ -n "${TAG_SLUG:-}" && "${#PIDS[@]}" -eq 0 ]]; then
    echo "error: tagged app exited immediately after launch" >&2
    if [[ -n "${TAG_LAUNCH_LOG:-}" && -f "$TAG_LAUNCH_LOG" ]]; then
      echo "Launch log: $TAG_LAUNCH_LOG" >&2
      tail -n 80 "$TAG_LAUNCH_LOG" >&2 || true
    fi
    exit 1
  fi
  if [[ "${#PIDS[@]}" -gt 1 ]]; then
    NEWEST_PID=""
    NEWEST_AGE=999999
    for PID in "${PIDS[@]}"; do
      AGE="$(ps -o etimes= -p "$PID" | tr -d ' ')"
      if [[ -n "$AGE" && "$AGE" -lt "$NEWEST_AGE" ]]; then
        NEWEST_AGE="$AGE"
        NEWEST_PID="$PID"
      fi
    done
    for PID in "${PIDS[@]}"; do
      if [[ "$PID" != "$NEWEST_PID" ]]; then
        kill "$PID" 2>/dev/null || true
      fi
    done
  fi
  if [[ -n "${TAG_SLUG:-}" && -n "${CMUX_SOCKET_PATH_VALUE:-}" ]]; then
    SOCKET_READY=0
    for _ in {1..80}; do
      if [[ -S "$CMUX_SOCKET_PATH_VALUE" ]]; then
        SOCKET_READY=1
        break
      fi
      if ! pgrep -f "${APP_PATH}/Contents/MacOS/" >/dev/null 2>&1; then
        break
      fi
      sleep 0.1
    done
    if [[ "$SOCKET_READY" -ne 1 ]]; then
      echo "error: tagged app did not create socket: $CMUX_SOCKET_PATH_VALUE" >&2
      if [[ -n "${TAG_LAUNCH_LOG:-}" && -f "$TAG_LAUNCH_LOG" ]]; then
        echo "Launch log: $TAG_LAUNCH_LOG" >&2
        tail -n 80 "$TAG_LAUNCH_LOG" >&2 || true
      fi
      exit 1
    fi
  fi
fi

# The user-facing summary (success line, App path, CLI path/helpers, rehash
# hint, "pass --launch") is printed by the reload_finalize EXIT trap. The
# tag-cleanup reminder still runs here, but its output goes to $RELOAD_LOG
# (visible by tail -f or by inspecting the log path printed in the summary).
if [[ "${LIVE_CODE_DEV:-0}" -eq 1 && "$LAUNCH" -eq 1 && "${SOCKET_READY:-0}" -eq 1 ]]; then
  # Live from the first launch: each saved CmuxNext Swift file patches into this app.
  python3 "$SCRIPT_DIR/live-code/live-mode.py" adopt --tag "$TAG" --tree "$PWD" \
    --app "${TAG_APP_FINAL_PATH:-$APP_PATH}" --dev-dir "$LIVE_CODE_DEV_DIR" \
    || echo "warning: live code: the watcher did not start; cmux live start --swift starts it" >&2
fi

if [[ -n "${TAG_SLUG:-}" ]]; then
  print_tag_cleanup_reminder "$TAG_SLUG" "$DERIVED_DATA"
fi

# Best-effort, detached post-build disk housekeeping on developer Macs:
# prunes expired idle dev bundles/DerivedData older than CMUX_DEV_BUILD_TTL_HOURS
# (default 72h, keeping CMUX_DEV_BUILD_KEEP_NEWEST newest, default 3) and
# APFS clone-deduplicates remaining idle dev bundles against NIGHTLY and each
# other. Never runs in CI or --build-only mode; set CMUX_DEV_BUILD_AUTO_CLEANUP=0
# to disable.
if [[ "$BUILD_ONLY" -ne 1 && -z "${CI:-}" && -z "${CI_SHARED_CACHE_DIR:-${CMUX_CI_CACHE_DIR:-}}" && "${CMUX_DEV_BUILD_AUTO_CLEANUP:-1}" != "0" ]]; then
  if [[ -f "$SCRIPT_DIR/dev-build-dedup.py" ]]; then
    _hk_args=(
      housekeep --apply --detach
      --ttl-hours "${CMUX_DEV_BUILD_TTL_HOURS:-72}"
      --keep-newest "${CMUX_DEV_BUILD_KEEP_NEWEST:-3}"
    )
    if [[ -n "${TAG_SLUG:-}" ]]; then
      _hk_args+=(--keep "$TAG_SLUG")
    fi
    if [[ -n "${CMUX_DEV_BUILD_COMPRESS_COLD_HOURS:-}" ]]; then
      _hk_args+=(--compress-cold-hours "${CMUX_DEV_BUILD_COMPRESS_COLD_HOURS}")
    fi
    python3 "$SCRIPT_DIR/dev-build-dedup.py" "${_hk_args[@]}" </dev/null >/dev/null 2>&1 || true
  fi
fi
