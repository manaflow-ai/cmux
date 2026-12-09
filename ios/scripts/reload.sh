#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ios/scripts/reload.sh --tag <tag> [--simulator <name>] [--simulator-id <id>] [--no-launch]
       ios/scripts/reload.sh --tag <tag> --device [--device-id <id>] [--device-name <name>] [--team <team-id>] [--no-launch]
       ios/scripts/reload.sh --tag <tag> --device-only [--device-id <id>] [--device-name <name>] [--team <team-id>] [--no-launch]
       ios/scripts/reload.sh --tag <tag> --simulator-only
       ios/scripts/reload.sh --tag <tag> --review [--device-id <id>] [--workspace <pr-url>] [--wait <seconds>] [--no-auth] [--manual-pairing]

Build, install, and launch the cmux iOS app with an isolated tag.

--review is the end-of-task hand-off (AGENTS.md "Finishing a task"). One
command builds the same-tag Mac app and the iOS app on the build fleet, installs
the iOS app on EVERY connected iPhone of this Mac's person (not only the configured
default) through the authenticated install (scripts/verify-iphone-auth.sh must pass),
and registers a newly connected USB phone in ~/.config/cmux/iphone-device-ids. A phone
this Mac does not know that it reaches only over Wi-Fi (a teammate's) is skipped
(scripts/lib/iphone-review-targets.sh). It never
boots or installs a simulator on this Mac: the simulator check runs on a fleet
simulator worker (hq scripts/verify-remote.sh, signed in with the agent
account), whose screenshot and recording land locally. It ends with a "Review
ready" block: the Tag Opener link, the fleet simulator evidence and one result
line per iPhone. Builds run on the fleet when an hq checkout with
build-fleet/ios-reload.py is found (CMUX_HQ_ROOT, then `cmux-ci hq-root`);
otherwise they build locally and the simulator check is skipped. No connected
phone, or a phone that fails its install or auth gate, fails the command (exit
non-zero): it is a blocker to report, never something to skip. A fleet-built
dev app talks to hq's tailnet-only dev backend, so a phone off the tailnet
installs it but fails the auth gate; the app itself does not need Tailscale.

--review waits at most --wait seconds (default 1800) for the fleet jobs. Past
that it prints each job's state, its place in the queue and why it waits, and
the command that resumes it, then exits 75: the jobs keep their place, and the
rerun waits on the same jobs (it never resubmits). It also exits 75 when
cmux-ci status did not answer and a job has no terminal receipt (unread, not
failed). Another run already waiting on the tag's jobs exits 76. A branch with no pull request yet builds under the
task workspace ios-review/<tag>. --review refuses to run until this clone has
cmux's git hooks (scripts/install-git-hooks.sh), so its pushes run the checks.

--review --no-auth installs and launches with no sign-in, clearing the tag's stored
session on the phone first (the app's CMUX_UITEST_CLEAR_AUTH), to check the
never-signed-in experience. The flag itself is the explicit opt-out the
unauthenticated-install gate asks for; nothing else turns it on. hq's fleet
installer has no unauthenticated install, so it builds locally only (no cmux-ci);
with the fleet it stops and says so. --review --manual-pairing is accepted and
ignored: the classic app does not pair with a Mac by a code (it is for
cmux-next-ios/scripts/review.sh).

Verification default is simulator + iPhone: when a default iPhone is configured
(CMUX_IPHONE_DEVICE_ID or ~/.config/cmux/iphone-device-id), the device leg is
enabled automatically; --simulator-only opts out explicitly. Without a
configured default, this reloads only the simulator unless --device is given.
If the iPhone is unreachable, the signed build is parked in the offline install
queue (scripts/iphone-install-queue.sh) and auto-installs when the phone
reconnects. Unless a simulator is named explicitly, the simulator leg uses the
tag's own isolated device ("cmux-dev-<slug>"), created on demand.

When a trusted phone leg is enabled, the simulator app is installed but not
launched. The simulator's agent auto-pair would replace the phone's personal
Mac pairing; use --simulator-only for a connected simulator run.

Every device build requires the same-tag Mac dev build (the iOS app is unusable
without its Mac); when it is missing, the Mac tag is built first, and the reload
refuses to ship a phone-only build if that fails.

After install, the app is launched signed in (dogfood creds) and auto-paired to
the tagged Mac app. Opt out granularly:
  --no-sign-in   plain launch, no auto sign-in (implies no auto-pair)
  --no-attach    sign in, but do not auto-pair to the Mac
  --no-setup     plain install + launch (today's behavior)

  --prod-auth    sign this DEV build in against PRODUCTION auth (bakes
                 CMUXAuthEnvironment=production into Info.plist; the presence
                 worker and API base follow the channel in-app). Implies
                 --no-sign-in (dogfood auto-login creds are dev-channel);
                 sign in in-app with your real account and use the IN-APP
                 scanner.

Device signing uses the local Xcode account, or App Store Connect API
credentials from ASC_API_KEY_ID, ASC_API_ISSUER_ID, ASC_API_KEY_PATH, or
ios/Config/AppStoreConnect.local.plist. Set IOS_DEVELOPMENT_TEAM or pass
--team when the project cannot infer a team.
EOF
}

# Tag -> slug. Delegates to the shared helper (scripts/lib/mobile-attach.sh,
# sourced below) so the bundle id this builds/installs always matches the one
# scripts/mobile-dev-launch.sh later signs in / pairs against, including for edge
# tags that sanitize to empty. Do not reintroduce a local sanitizer here.
sanitize_tag() { cmux_attach__slug "$1"; }

require_option_value() {
  local option="$1"
  local value="${2:-}"
  if [[ -z "$value" || "$value" == --* ]]; then
    echo "Missing value for $option" >&2
    usage >&2
    exit 2
  fi
}

# Fresh tagged bundle IDs signed with an App Store Connect API key can be
# provisioned automatically, but ASC API-key auth cannot associate the concrete
# group.dev.cmux.ios App Group with a newly-created App ID. Always try the full
# Debug entitlements first so existing/pre-associated tags keep shared-container
# push behavior. A retry without the App Group is allowed only for this exact
# Debug + ASC API-key + provisioning-updates path.
cmux_ios_tagged_device_app_group_fallback_allowed() {
  local configuration="$1"
  local signing_backend="$2"
  local allow_provisioning_updates="$3"

  [[ "$configuration" == "Debug" \
    && "$signing_backend" == "asc-api-key" \
    && "$allow_provisioning_updates" == "1" ]]
}

cmux_ios_device_signing_backend() {
  local key_id="$1"
  local issuer_id="$2"
  local key_path="$3"

  if [[ -z "$key_id" && -z "$issuer_id" && -z "$key_path" ]]; then
    printf '%s' "xcode-account"
    return 0
  fi
  if [[ -n "$key_id" && -n "$issuer_id" && -n "$key_path" ]]; then
    printf '%s' "asc-api-key"
    return 0
  fi

  echo "error: incomplete App Store Connect API credentials for physical-device signing; set all of ASC_API_KEY_ID, ASC_API_ISSUER_ID, and ASC_API_KEY_PATH, or unset all three to use the local Xcode account" >&2
  return 2
}

cmux_ios_device_build_failed_for_app_group_entitlement() {
  local log_path="$1"

  # Require the App Group key and the profile-mismatch wording in the same
  # diagnostic line. Separate greps over the full log can misclassify an
  # unrelated entitlement mismatch when App Groups appear elsewhere in output.
  grep -Eiq "Provisioning profile .*doesn.t match the entitlements file.*com\\.apple\\.security\\.application-groups" "$log_path"
}

# Derive fallback entitlements from the checked-in Debug entitlement files at
# build time so every other capability stays in lockstep automatically. Refuse
# to remove anything except the one known App Group value.
cmux_ios_render_tagged_device_no_app_group_entitlements() {
  local output_dir="$1"
  mkdir -p "$output_dir"

  /usr/bin/python3 - \
    "$IOS_DIR/Config/cmux.entitlements" "$output_dir/cmux.entitlements" \
    "$IOS_DIR/Config/NotificationService.entitlements" "$output_dir/NotificationService.entitlements" <<'PY'
import plistlib
import sys
from pathlib import Path

expected_group = ["group.dev.cmux.ios"]
for source_raw, destination_raw in zip(sys.argv[1::2], sys.argv[2::2]):
    source = Path(source_raw)
    destination = Path(destination_raw)
    with source.open("rb") as handle:
        entitlements = plistlib.load(handle)
    groups = entitlements.pop("com.apple.security.application-groups", None)
    if groups != expected_group:
        raise SystemExit(
            f"refusing to derive fallback entitlements from {source}: "
            f"expected App Group {expected_group!r}, got {groups!r}"
        )
    with destination.open("wb") as handle:
        plistlib.dump(entitlements, handle, fmt=plistlib.FMT_XML, sort_keys=False)
PY
}

# cmux's git hooks are per clone (scripts/install-git-hooks.sh points core.hooksPath at the clone's
# cmux-git-hooks/), so a clone that never ran it pushes from every worktree with no checks (2026-11-16: a
# worktree's push returned in 3 s with no "pre-push: hook times" line). Refuse the hand-off until they run.
review_require_hooks() {
  local repo hooks common
  repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  hooks="$(git -C "$repo" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)" || hooks=""
  common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common=""
  if [[ -n "$hooks" && -x "$hooks/pre-push" ]] \
      && { [[ "$hooks" == "$common/cmux-git-hooks" ]] || grep -q 'cmux-git-hooks/pre-push' "$hooks/pre-push"; }; then
    return 0
  fi
  echo "error: this clone does not run cmux's git hooks (pre-push: ${hooks:-?}/pre-push), so a push from it skips the checks." >&2
  echo "error: install them once per clone (every worktree of the clone then runs them), then rerun:" >&2
  echo "error:   $repo/scripts/install-git-hooks.sh" >&2
  return 1
}

TAG=""
SIMULATOR_NAME="${IOS_SIMULATOR_NAME:-iPhone 17}"
SIMULATOR_ID="${IOS_SIMULATOR_ID:-}"
# Track whether the caller picked a simulator explicitly (flag or env); when
# not, the reload uses the tag's own isolated simulator instead of a shared one.
SIMULATOR_EXPLICIT=0
[[ -n "${IOS_SIMULATOR_NAME:-}" || -n "${IOS_SIMULATOR_ID:-}" ]] && SIMULATOR_EXPLICIT=1
DEVICE_ID="${IOS_DEVICE_ID:-}"
DEVICE_NAME="${IOS_DEVICE_NAME:-}"
DEVELOPMENT_TEAM="${IOS_DEVELOPMENT_TEAM:-}"
LAUNCH=1
RELOAD_SIMULATOR=1
RELOAD_DEVICE=0
SIMULATOR_ONLY=0
ALLOW_PROVISIONING_UPDATES=1
ALLOW_DEVICE_REGISTRATION=0
# Auto-setup: after install + launch, sign in (inject dogfood creds) and auto-pair
# to the tagged Mac app. Default ON; opt out granularly.
NO_SIGN_IN=0
NO_ATTACH=0
NO_SETUP=0
# A combined phone + simulator reload uses different auth profiles for each
# surface. Launching the simulator first would sign the shared tagged Mac into
# the agent account and invalidate the physical phone's personal pairing. Keep
# the simulator installed but unlaunched during a trusted phone reload; use
# --simulator-only for a connected simulator run.
SIMULATOR_LAUNCH=1
# Disable AArch64 GlobalISel codegen for this build. Xcode 26's Swift frontend
# can miscompile under -O/wholemodule on the GlobalISel path, surfacing as bogus
# "undefined symbol: _abort/_free/..." link failures. Mirrors scripts/reload.sh.
# Also honored via CMUX_SWIFT_FRONTEND_WORKAROUND=1.
SWIFT_FRONTEND_WORKAROUND="${CMUX_SWIFT_FRONTEND_WORKAROUND:-0}"
# --prod-auth: bake CMUXAuthEnvironment=production so the dev build signs in
# against the production Stack project.
PROD_AUTH=0
# --review: fleet build + authenticated install on every connected iPhone + a
# fleet simulator check; nothing runs in a simulator on this Mac (see usage).
REVIEW=0
REVIEW_WORKSPACE=""
# --review --no-auth: the explicit, per-run unauthenticated install (see usage).
REVIEW_NO_AUTH=0
REVIEW_MANUAL_PAIRING=0
# --review: seconds to wait for the fleet jobs before reporting them and exiting 75 (they keep their place).
REVIEW_WAIT=1800
REVIEW_WAIT_SET=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      require_option_value "$1" "${2:-}"
      TAG="${2:-}"
      shift 2
      ;;
    --simulator)
      require_option_value "$1" "${2:-}"
      SIMULATOR_NAME="${2:-}"
      SIMULATOR_EXPLICIT=1
      shift 2
      ;;
    --simulator-id)
      require_option_value "$1" "${2:-}"
      SIMULATOR_ID="${2:-}"
      SIMULATOR_EXPLICIT=1
      shift 2
      ;;
    --simulator-only|--sim-only)
      SIMULATOR_ONLY=1
      shift
      ;;
    --device)
      RELOAD_DEVICE=1
      shift
      ;;
    --device-only)
      RELOAD_DEVICE=1
      RELOAD_SIMULATOR=0
      shift
      ;;
    --device-id)
      require_option_value "$1" "${2:-}"
      DEVICE_ID="${2:-}"
      RELOAD_DEVICE=1
      shift 2
      ;;
    --device-name)
      require_option_value "$1" "${2:-}"
      DEVICE_NAME="${2:-}"
      RELOAD_DEVICE=1
      shift 2
      ;;
    --team)
      require_option_value "$1" "${2:-}"
      DEVELOPMENT_TEAM="${2:-}"
      shift 2
      ;;
    --no-provisioning-updates)
      ALLOW_PROVISIONING_UPDATES=0
      shift
      ;;
    --allow-device-registration)
      ALLOW_DEVICE_REGISTRATION=1
      shift
      ;;
    --no-launch)
      LAUNCH=0
      shift
      ;;
    --no-sign-in)
      NO_SIGN_IN=1
      shift
      ;;
    --no-attach)
      NO_ATTACH=1
      shift
      ;;
    --no-setup)
      NO_SETUP=1
      shift
      ;;
    --swift-frontend-workaround|--swift-workaround)
      SWIFT_FRONTEND_WORKAROUND=1
      shift
      ;;
    --prod-auth)
      PROD_AUTH=1
      shift
      ;;
    --review)
      REVIEW=1
      shift
      ;;
    --no-auth)
      REVIEW_NO_AUTH=1
      shift
      ;;
    --manual-pairing)
      REVIEW_MANUAL_PAIRING=1
      shift
      ;;
    --workspace)
      require_option_value "$1" "${2:-}"
      REVIEW_WORKSPACE="${2:-}"
      shift 2
      ;;
    --wait)
      require_option_value "$1" "${2:-}"
      REVIEW_WAIT="${2:-}"
      REVIEW_WAIT_SET=1
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unexpected argument $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -z "$TAG" ]]; then
  echo "error: --tag is required" >&2
  usage >&2
  exit 1
fi

if [[ "$SIMULATOR_ONLY" -eq 1 ]]; then
  # At this point RELOAD_DEVICE is 1 only via explicit --device* flags (the
  # configured-default device leg is applied later), so this is a real conflict.
  if [[ "$RELOAD_SIMULATOR" -eq 0 || "$RELOAD_DEVICE" -eq 1 ]]; then
    echo "error: --simulator-only conflicts with --device/--device-only/--device-id/--device-name" >&2
    usage >&2
    exit 1
  fi
fi

if [[ "$RELOAD_SIMULATOR" -eq 0 && "$RELOAD_DEVICE" -eq 0 ]]; then
  echo "error: nothing to reload" >&2
  usage >&2
  exit 1
fi

if [[ "$REVIEW" -eq 1 ]]; then
  # The review hand-off is always the authenticated install on every connected
  # iPhone, launched, plus the fleet simulator check.
  if [[ "$SIMULATOR_ONLY" -eq 1 || "$RELOAD_SIMULATOR" -eq 0 || "$LAUNCH" -eq 0 \
      || "$NO_SIGN_IN" -eq 1 || "$NO_ATTACH" -eq 1 || "$NO_SETUP" -eq 1 \
      || "$PROD_AUTH" -eq 1 || "$SIMULATOR_EXPLICIT" -eq 1 || -n "$DEVICE_NAME" ]]; then
    echo "error: --review always installs on every connected iPhone (authenticated) and checks the simulator on the fleet;" >&2
    echo "error: it takes only --tag, --device-id, --team, --workspace, --wait, --no-auth and --manual-pairing" >&2
    exit 2
  fi
  if [[ ! "$REVIEW_WAIT" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: --wait takes a positive number of seconds (got $REVIEW_WAIT)" >&2
    exit 2
  fi
  review_require_hooks || exit 2
  if [[ "$REVIEW_MANUAL_PAIRING" -eq 1 ]]; then
    echo "==> --manual-pairing: ignored; the classic app does not pair with a Mac by a code (cmux-next-ios/scripts/review.sh uses it)"
  fi
  if [[ "$REVIEW_NO_AUTH" -eq 1 ]]; then
    # Set after the check above, which refuses a plain --no-sign-in on --review.
    NO_SIGN_IN=1
  fi
  RELOAD_DEVICE=1
  # Nothing boots or installs in a simulator on this Mac: the simulator check runs on the fleet.
  RELOAD_SIMULATOR=0
  # xcode-select may point at the Command Line Tools, which have no simctl or
  # devicectl; use the installed Xcode then instead of failing mid-hand-off.
  if ! xcrun --find simctl >/dev/null 2>&1 && [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
elif [[ -n "$REVIEW_WORKSPACE" ]]; then
  echo "error: --workspace applies only to --review" >&2
  exit 2
elif [[ "$REVIEW_NO_AUTH" -eq 1 || "$REVIEW_MANUAL_PAIRING" -eq 1 ]]; then
  echo "error: --no-auth and --manual-pairing apply only to --review" >&2
  exit 2
elif [[ "$REVIEW_WAIT_SET" -eq 1 ]]; then
  echo "error: --wait applies only to --review" >&2
  exit 2
fi

if [[ "$ALLOW_DEVICE_REGISTRATION" -eq 1 && "$ALLOW_PROVISIONING_UPDATES" -eq 0 ]]; then
  echo "error: --allow-device-registration requires provisioning updates" >&2
  usage >&2
  exit 1
fi

# Extra xcodebuild settings to disable AArch64 GlobalISel when the workaround is
# requested. Expanded into the build invocations via the empty-array-safe idiom
# ${arr[@]+"${arr[@]}"} so it is a no-op (and set -u safe) when disabled.
SWIFT_WORKAROUND_ARGS=()
if [[ "$SWIFT_FRONTEND_WORKAROUND" == "1" ]]; then
  echo "==> Swift frontend workaround enabled (AArch64 GlobalISel disabled)"
  SWIFT_WORKAROUND_ARGS=(
    SWIFT_ENABLE_BATCH_MODE=NO
    DEBUG_INFORMATION_FORMAT=
    GCC_GENERATE_DEBUGGING_SYMBOLS=NO
    'OTHER_SWIFT_FLAGS=$(inherited) -Xllvm -aarch64-enable-global-isel-at-O=-1'
  )
fi

XCODEBUILD_PARALLEL_ARGS=()
if [[ -n "${CMUX_XCODEBUILD_JOBS:-}" ]]; then
  if [[ ! "$CMUX_XCODEBUILD_JOBS" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: CMUX_XCODEBUILD_JOBS must be a positive integer" >&2
    exit 1
  fi
  XCODEBUILD_PARALLEL_ARGS=(-jobs "$CMUX_XCODEBUILD_JOBS")
fi

# --prod-auth: point the build at the production auth channel for production
# account, registry, and API testing (https://github.com/manaflow-ai/cmux/issues/7145).
# The value lands in the CMUXAuthEnvironment Info.plist key (a tapped device
# build sees no shell env), read by MobileAuthComposition. Presence needs no
# URL here: PresenceClient.resolvedServiceBaseURL follows the resolved auth
# channel, so the worker URLs live only in Swift and cannot drift; an explicit
# CMUX_PRESENCE_BASE_URL still wins as before.
CMUX_IOS_AUTH_ENV_VALUE=""
if [[ "$PROD_AUTH" -eq 1 ]]; then
  CMUX_IOS_AUTH_ENV_VALUE="production"
  # The dogfood auto-login creds are dev-Stack-project accounts; against
  # production auth they cannot sign in. Launch plain and sign in in-app with
  # the same account as the Mac you want to pair with.
  if [[ "$NO_SETUP" -eq 0 && "$NO_SIGN_IN" -eq 0 ]]; then
    echo "==> --prod-auth: skipping auto sign-in/auto-pair (dogfood creds are dev-channel); sign in in the app"
    NO_SIGN_IN=1
  fi
fi

# Bake service origins because a launched iOS app does not inherit the tagged
# macOS process environment. A Simulator can reach the matching tag's localhost
# server. A physical device cannot: localhost is the phone itself, so Debug
# device builds use staging unless the caller supplies a reachable override.
# Production-auth builds retain production origins. Explicit overrides always
# win for Debug builds, including the shared CMUX_DEV_API_BASE_URL used by
# tagged Mac builds. --prod-auth is fail-closed: it cannot be combined with a
# staging/loopback origin.
cmux_ios_require_production_origin() {
  local label="$1"
  local value="$2"
  if [[ -n "$value" && "$value" != "https://cmux.com" ]]; then
    echo "error: --prod-auth cannot use $label '$value'; production builds must use https://cmux.com" >&2
    return 1
  fi
}

cmux_ios_resolve_api_base_url() {
  local target="$1"
  local explicit_base_url="${CMUX_IOS_API_BASE_URL:-${CMUX_DEV_API_BASE_URL:-}}"

  if [[ "$PROD_AUTH" -eq 1 ]]; then
    cmux_ios_require_production_origin "the API origin" "$explicit_base_url" || return 1
    printf '%s' "https://cmux.com"
    return 0
  fi

  if [[ -n "$explicit_base_url" ]]; then
    printf '%s' "$explicit_base_url"
  elif [[ -n "${CMUX_VM_API_BASE_URL:-}" ]]; then
    printf '%s' "$CMUX_VM_API_BASE_URL"
  elif [[ "$target" == "physical_device" ]]; then
    printf '%s' "https://cmux-staging.vercel.app"
  elif [[ "${CMUX_PORT:-}" =~ ^[0-9]+$ ]] \
      && (( 10#$CMUX_PORT >= 1 && 10#$CMUX_PORT <= 65535 )); then
    printf 'http://localhost:%d' "$((10#$CMUX_PORT))"
  else
    printf '%s' "http://localhost:3000"
  fi
}

# Iroh discovery and grants always use one shared broker. This is staging for
# Debug builds on both targets and production for --prod-auth builds.
cmux_ios_resolve_iroh_broker_base_url() {
  local explicit_base_url="${CMUX_IOS_IROH_BROKER_BASE_URL:-${CMUX_IROH_BROKER_BASE_URL:-}}"

  if [[ "$PROD_AUTH" -eq 1 ]]; then
    cmux_ios_require_production_origin "the Iroh broker origin" "$explicit_base_url" || return 1
    printf '%s' "https://cmux.com"
    return 0
  fi

  if [[ -n "$explicit_base_url" ]]; then
    printf '%s' "$explicit_base_url"
  else
    printf '%s' "https://cmux-staging.vercel.app"
  fi
}

if [[ "$PROD_AUTH" -eq 1 ]]; then
  cmux_ios_require_production_origin "the presence origin" "${CMUX_PRESENCE_BASE_URL:-}" || exit 1
  CMUX_PRESENCE_BASE_URL="https://presence.cmux.dev"
  export CMUX_PRESENCE_BASE_URL
fi

CMUX_IOS_SIMULATOR_API_BASE_URL_VALUE="$(cmux_ios_resolve_api_base_url simulator)"
CMUX_IOS_DEVICE_API_BASE_URL_VALUE="$(cmux_ios_resolve_api_base_url physical_device)"
CMUX_IOS_IROH_BROKER_BASE_URL_VALUE="$(cmux_ios_resolve_iroh_broker_base_url)"
CMUX_IROH_V2_ENVIRONMENT_VALUE="${CMUX_IROH_V2_ENVIRONMENT:-development}"
CMUX_IROH_V2_BASE_URL_VALUE="${CMUX_IROH_V2_BASE_URL:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IROH_RELAY_POLICY_BUILD_ARGS=()
if [[ "$PROD_AUTH" -eq 1 ]]; then
  IROH_RELAY_POLICY_BUILD_ARGS=(
    -xcconfig "$IOS_DIR/../config/IrohRelayPolicyProduction.xcconfig"
  )
fi
# Shared tag/identity + attach helpers; sanitize_tag() above delegates here so the
# built bundle id matches the signed-launch bundle id. Sourced before any
# sanitize_tag call below.
# shellcheck source=../../scripts/lib/mobile-attach.sh
source "$IOS_DIR/../scripts/lib/mobile-attach.sh"
# Fail before building if the tag would collide with a fallback/reserved identity
# or exceed the cloud presence limit.
if ! cmux_attach_validate_dev_tag "$TAG"; then
  exit 1
fi
WORKSPACE="$IOS_DIR/cmux.xcworkspace"
SCHEME="cmux-ios"
TAG_SLUG="$(sanitize_tag "$TAG")"
DISPLAY_NAME="cmux DEV $TAG"
BUNDLE_ID="dev.cmux.ios.$TAG_SLUG"
DERIVED_DATA="$HOME/Library/Developer/Xcode/DerivedData/cmux-ios-$TAG_SLUG"
QUEUE_SCRIPT="$IOS_DIR/../scripts/iphone-install-queue.sh"

# Enforced verification default: simulator + iPhone. When a default device id
# is configured (CMUX_IPHONE_DEVICE_ID or ~/.config/cmux/iphone-device-id) and
# the caller made no explicit device/simulator-only choice, enable the device
# leg automatically so agent verification never silently stops at sim-only.
DEFAULT_DEVICE_ID=""
if [[ -x "$QUEUE_SCRIPT" ]]; then
  DEFAULT_DEVICE_ID="$("$QUEUE_SCRIPT" default-device 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
fi
if [[ "$SIMULATOR_ONLY" -eq 0 && "$RELOAD_DEVICE" -eq 0 && -n "$DEFAULT_DEVICE_ID" ]]; then
  RELOAD_DEVICE=1
  echo "==> default iPhone configured; reloading simulator + phone (opt out with --simulator-only)"
fi
# --review reports a missing explicit phone as a blocker, a missing default as a notice.
REQUESTED_DEVICE_ID="$DEVICE_ID"
if [[ "$RELOAD_DEVICE" -eq 1 && -z "$DEVICE_ID" && -z "$DEVICE_NAME" && -n "$DEFAULT_DEVICE_ID" ]]; then
  DEVICE_ID="$DEFAULT_DEVICE_ID"
fi

# iPhone auth gate: installed-but-signed-out is a failed install. Build-only
# staging (--no-launch) still runs the personal auth-contract preflight because
# mobile-dev-launch performs the signed launch immediately afterward, or the
# offline queue performs it when the phone reconnects. Only flags that actually
# skip that launcher (--no-sign-in, --no-setup, --no-attach) require a HUMAN
# setting CMUX_ALLOW_UNAUTHENTICATED_INSTALL=1 (agents never set it; same
# convention as CMUX_ALLOW_LOCAL_XCODEBUILD). --prod-auth is exempt: its
# sign-in is inherently manual and announced above.
if [[ "$RELOAD_DEVICE" -eq 1 && "$PROD_AUTH" -eq 0 ]] \
    && [[ "$NO_SIGN_IN" -eq 1 || "$NO_SETUP" -eq 1 || "$NO_ATTACH" -eq 1 ]] \
    && [[ "${CMUX_ALLOW_UNAUTHENTICATED_INSTALL:-0}" != "1" && "$REVIEW_NO_AUTH" -ne 1 ]]; then
  echo "error: refusing an unauthenticated iPhone install: --no-sign-in/--no-setup/--no-attach skip the signed-in+paired auth gate" >&2
  echo "error: retry without the opt-out flag(s): ios/scripts/reload.sh --tag $TAG --device${DEVICE_ID:+ --device-id $DEVICE_ID}  (humans only: CMUX_ALLOW_UNAUTHENTICATED_INSTALL=1 to skip)" >&2
  exit 2
fi

# Isolated per-tag simulator by default: unless the caller explicitly picked a
# simulator (flag or IOS_SIMULATOR_NAME/IOS_SIMULATOR_ID), resolve or create
# "cmux-dev-<slug>" so concurrent agent sessions never share a simulator.
if [[ "$RELOAD_SIMULATOR" -eq 1 && "$SIMULATOR_EXPLICIT" -eq 0 ]]; then
  # shellcheck source=../../scripts/lib/ios-sim-isolate.sh
  source "$IOS_DIR/../scripts/lib/ios-sim-isolate.sh"
  SIMULATOR_ID="$(cmux_ios_isolated_sim_udid "$TAG_SLUG")"
  [[ -n "$SIMULATOR_ID" ]] || { echo "error: could not resolve the isolated simulator for tag $TAG" >&2; exit 1; }
  SIMULATOR_NAME="$(cmux_ios_isolated_sim_name "$TAG_SLUG")"
fi

DESTINATION="platform=iOS Simulator,name=$SIMULATOR_NAME"
if [[ -n "$SIMULATOR_ID" ]]; then
  DESTINATION="platform=iOS Simulator,id=$SIMULATOR_ID"
fi
MOBILE_DEV_LAUNCH="$IOS_DIR/../scripts/mobile-dev-launch.sh"
DEVICE_PROCESS_HELPER="$IOS_DIR/../scripts/ios-device-process.sh"
GHOSTTYKIT_ENSURE="$IOS_DIR/../scripts/ensure-ghosttykit.sh"
DEVICE_AUTH_PROFILE="personal"
DEVICE_AUTH_CREDENTIALS_FILE="${CMUX_IOS_DOGFOOD_CREDENTIALS_FILE:-$HOME/.secrets/cmuxterm-dev.env}"
DEVICE_AUTH_ACCOUNT=""
DEVICE_AUTH_REQUIRED=0
if [[ "$RELOAD_DEVICE" -eq 1 && "$PROD_AUTH" -eq 0 \
    && "$NO_SETUP" -eq 0 && "$NO_SIGN_IN" -eq 0 && "$NO_ATTACH" -eq 0 ]]; then
  DEVICE_AUTH_REQUIRED=1
  [[ -x "$MOBILE_DEV_LAUNCH" ]] \
    || { echo "error: $MOBILE_DEV_LAUNCH is required for authenticated iPhone setup" >&2; exit 1; }
  auth_contract_output="$(
    "$MOBILE_DEV_LAUNCH" \
      --check-auth-contract \
      --auth-profile "$DEVICE_AUTH_PROFILE" \
      --credentials-file "$DEVICE_AUTH_CREDENTIALS_FILE"
  )" || exit $?
  DEVICE_AUTH_ACCOUNT="$(printf '%s\n' "$auth_contract_output" \
    | awk -F= '$1 == "CMUX_DEV_AUTH_ACCOUNT" { print substr($0, index($0, "=") + 1); exit }')"
  [[ -n "$DEVICE_AUTH_ACCOUNT" ]] \
    || { echo "error: iPhone auth preflight returned no selected account" >&2; exit 2; }
  echo "==> iPhone auth contract: $DEVICE_AUTH_PROFILE ($DEVICE_AUTH_ACCOUNT)"
fi

# --- --review -----------------------------------------------------------------
# The fleet installer (cmuxterm-hq build-fleet/ios-reload.py) builds the Mac and
# iOS apps for the pushed HEAD on the build fleet, installs the Mac app at the
# Tag Opener path, signs the iOS app on this Mac, installs it on the phone, runs
# scripts/verify-iphone-auth.sh and publishes the Mac build to HQ. --review runs it
# with --device-only: nothing boots or installs in a simulator on this Mac. The
# simulator check runs on the fleet instead (review_fleet_simulator).
review_cmux_ci() {
  local cmux_ci="${CMUX_CI:-}"
  [[ -n "$cmux_ci" ]] || cmux_ci="$(command -v cmux-ci 2>/dev/null || true)"
  [[ -z "$cmux_ci" && -x "$HOME/.local/bin/cmux-ci" ]] && cmux_ci="$HOME/.local/bin/cmux-ci"
  printf '%s' "$cmux_ci"
}

# The fleet iOS installer and the fleet simulator check, each from the first
# place that has it:
#  1. CMUX_HQ_ROOT, a cmuxterm-hq checkout the caller chose.
#  2. cmux-ios-dev, hq's installed iOS workflow (scripts/install-ios-workflow.py):
#     an immutable copy of ios-reload.py and every helper it runs, so it never
#     depends on an old or pruned hq checkout.
#  3. `cmux-ci hq-root`: the hq checkout or installed hq-tools release it names
#     (the release ships verify-remote.sh but not ios-reload.py).
# Sets REVIEW_IOS_RELOAD (the installer command) and REVIEW_VERIFY_REMOTE.
REVIEW_IOS_RELOAD=()
REVIEW_VERIFY_REMOTE=""
review_resolve_fleet_tools() {
  local cmux_ci candidate candidates=() ios_dev
  cmux_ci="$(review_cmux_ci)"
  [[ -n "${CMUX_HQ_ROOT:-}" ]] && candidates+=("$CMUX_HQ_ROOT")
  if [[ -n "$cmux_ci" ]]; then
    while IFS=$'\t' read -r candidate _; do
      [[ -n "$candidate" ]] && candidates+=("$candidate")
    done < <("$cmux_ci" hq-root 2>/dev/null || true)
  fi
  ios_dev="$(command -v cmux-ios-dev 2>/dev/null || true)"
  [[ -z "$ios_dev" && -x "$HOME/.local/bin/cmux-ios-dev" ]] && ios_dev="$HOME/.local/bin/cmux-ios-dev"
  if [[ -n "${CMUX_HQ_ROOT:-}" && -f "$CMUX_HQ_ROOT/build-fleet/ios-reload.py" ]]; then
    REVIEW_IOS_RELOAD=(/usr/bin/python3 "$CMUX_HQ_ROOT/build-fleet/ios-reload.py")
  elif [[ -n "$ios_dev" ]]; then
    REVIEW_IOS_RELOAD=("$ios_dev")
  else
    for candidate in ${candidates[@]+"${candidates[@]}"}; do
      if [[ -f "$candidate/build-fleet/ios-reload.py" ]]; then
        REVIEW_IOS_RELOAD=(/usr/bin/python3 "$candidate/build-fleet/ios-reload.py")
        break
      fi
    done
  fi
  review_resolve_verify_remote ${candidates[@]+"${candidates[@]}"}
  [[ "${#REVIEW_IOS_RELOAD[@]}" -gt 0 ]]
}

# verify-remote.sh from the first candidate that has it. An installed hq-tools release is named by its stable
# `current` link, not its versioned directory: hq-tools updates prune old versions, and a --review run waits on
# the fleet for up to 30 min per phone, so a versioned path taken at the start was gone by the simulator check
# (ws-cellular-fix, 2026-12-08: ".../hq-tools/versions/0990212.../scripts/verify-remote.sh: No such file").
review_resolve_verify_remote() {
  local candidate stable
  REVIEW_VERIFY_REMOTE=""
  for candidate in "$@"; do
    if [[ "$candidate" == */hq-tools/versions/* ]]; then
      stable="${candidate%%/versions/*}/current"
      if [[ -x "$stable/scripts/verify-remote.sh" ]]; then
        REVIEW_VERIFY_REMOTE="$stable/scripts/verify-remote.sh"
        return 0
      fi
    fi
    if [[ -x "$candidate/scripts/verify-remote.sh" ]]; then
      REVIEW_VERIFY_REMOTE="$candidate/scripts/verify-remote.sh"
      return 0
    fi
  done
  return 1
}

# Re-resolve verify-remote.sh right before it runs when the path found at the start is gone.
review_refresh_verify_remote() {
  [[ -n "$REVIEW_VERIFY_REMOTE" && -x "$REVIEW_VERIFY_REMOTE" ]] && return 0
  local cmux_ci candidate candidates=()
  cmux_ci="$(review_cmux_ci)"
  [[ -n "${CMUX_HQ_ROOT:-}" ]] && candidates+=("$CMUX_HQ_ROOT")
  if [[ -n "$cmux_ci" ]]; then
    while IFS=$'\t' read -r candidate _; do
      [[ -n "$candidate" ]] && candidates+=("$candidate")
    done < <("$cmux_ci" hq-root 2>/dev/null || true)
  fi
  review_resolve_verify_remote ${candidates[@]+"${candidates[@]}"}
}

REVIEW_SIM_STATUS=""
REVIEW_PHONE_STATUS=""
REVIEW_MAC_STATUS=""

# The phones (review_phone_result, review_connected_phones, review_register_phone,
# review_resolve_phones): scripts/lib/iphone-review-targets.sh, shared with cmux-next-ios/scripts/review.sh.
REVIEW_PHONES_FILE="${CMUX_CONFIG_DIR:-$HOME/.config/cmux}/iphone-device-ids"
REVIEW_TARGETS=()
REVIEW_FAILED=0
# shellcheck source=scripts/lib/iphone-review-targets.sh
source "$IOS_DIR/../scripts/lib/iphone-review-targets.sh"

review_report() {
  cat <<EOF
==> Review ready (tag: $TAG)
Fleet jobs:
  Mac build: $REVIEW_CMUX_LINE
  iOS build: $REVIEW_IOS_LINE
Mac dev build:
  http://127.0.0.1:17320/$TAG  ($REVIEW_MAC_STATUS)
Simulator:
  $REVIEW_SIM_STATUS
iPhone:
  $REVIEW_PHONE_STATUS
EOF
  if [[ "$REVIEW_WAITING" -eq 1 ]]; then
    printf 'Resume (waits on the same jobs, never resubmits):\n  %s\n' "$(review_resume_command)"
  fi
}

# The exact command that resumes this hand-off: the same tag, phone, workspace and wait.
review_resume_command() {
  local command
  command="ios/scripts/reload.sh --review --tag $(printf '%q' "$TAG")"
  [[ -n "${REQUESTED_DEVICE_ID:-}" ]] && command+=" --device-id $(printf '%q' "$REQUESTED_DEVICE_ID")"
  [[ -n "$REVIEW_WORKSPACE" ]] && command+=" --workspace $(printf '%q' "$REVIEW_WORKSPACE")"
  [[ "$REVIEW_WAIT_SET" -eq 1 ]] && command+=" --wait $REVIEW_WAIT"
  printf '%s' "$command"
}

# The workspace the fleet builds go under: --workspace, else the branch's PR, else this task's own name. A branch
# without a PR is the normal state before review (2026-11-16: `gh pr view` failing on one ended the hand-off).
review_default_workspace() {
  local url=""
  url="$(cd "$IOS_DIR/.." && gh pr view --json url --jq .url 2>/dev/null </dev/null || true)"
  printf '%s' "${url:-ios-review/$TAG}"
}

# The fleet installer's saved jobs for this head (build-fleet/ios-reload.py writes <kind>-submit.json before it
# waits, and <kind>-terminal.json when the job ends).
review_state_dir() {
  printf '%s' "$HOME/Library/Application Support/cmux-dev/ios-builds/$TAG/$(git -C "$IOS_DIR/.." rev-parse HEAD)"
}

# The real state of both fleet jobs: a live one from one `cmux-ci status --ids` read, else its terminal receipt.
# Sets REVIEW_<KIND>_JOB, _STATE (none, queued, leased, running, artifact_pending, done, failed, cancelled,
# unread: `cmux-ci status` failed and the job has no terminal receipt, unknown: status answered without the job)
# and _LINE ("job <id>: <state>[ on <worker>]; place in queue: N ...; waiting because: ...").
REVIEW_CMUX_JOB="" REVIEW_CMUX_STATE="none" REVIEW_CMUX_LINE="not submitted"
REVIEW_IOS_JOB="" REVIEW_IOS_STATE="none" REVIEW_IOS_LINE="not submitted"
REVIEW_JOBS_PY='
import json, os, re, subprocess, sys
state, ci = sys.argv[1], sys.argv[2]
jobs = {}
for kind in ("cmux", "ios"):
    try:
        jobs[kind] = json.load(open(os.path.join(state, kind + "-submit.json")))["id"]
    except (OSError, ValueError, KeyError):
        pass
live = {}
read = False
if ci and jobs:
    try:
        result = subprocess.run([ci, "status", "--ids", ",".join(jobs.values())], capture_output=True, text=True,
                                timeout=60, stdin=subprocess.DEVNULL)
        listed = json.loads(result.stdout or "[]") if result.returncode == 0 else None
        if isinstance(listed, (list, dict)):
            live = {j.get("id"): j for j in (listed if isinstance(listed, list) else listed.get("jobs", []))
                    if isinstance(j, dict)}
            read = True
    except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
        live = {}
for kind in ("cmux", "ios"):
    job_id = jobs.get(kind)
    if not job_id:
        print(kind + "\t-\tnone\tnot submitted")
        continue
    job = live.get(job_id)
    if job is None:
        try:
            job = json.load(open(os.path.join(state, kind + "-terminal.json")))
        except (OSError, ValueError):
            # No answer from cmux-ci status (a transient failure) is not a state: resume and ask again.
            job = {"state": "unknown" if read else "unread"}
    status = job.get("state") or "unknown"
    line = "job " + job_id + ": " + status
    if job.get("worker"):
        line += " on " + job["worker"]
    if status == "queued":
        why = job.get("placement_wait") or ""
        ahead = re.search(r"(\d+) older queued job\(s\) ask for the same labels", why)
        line += "; place in queue: %d among jobs for the same labels" % ((int(ahead.group(1)) + 1) if ahead else 1)
        if why:
            line += "; waiting because: " + why
    elif status in ("failed", "cancelled"):
        line += "; see cmux-ci log " + job_id
    elif status == "unknown":
        line += " (cmux-ci status " + job_id + ")"
    elif status == "unread":
        line += ": cmux-ci status did not answer; not failed, resume to read it again"
    print(kind + "\t" + job_id + "\t" + status + "\t" + line.replace("\t", " ").replace("\n", " "))
'
review_read_jobs() {
  local rows kind job_id job_state line
  rows="$(/usr/bin/python3 -c "$REVIEW_JOBS_PY" "$(review_state_dir)" "$(review_cmux_ci)" 2>/dev/null)" || rows=""
  while IFS=$'\t' read -r kind job_id job_state line; do
    [[ "$job_id" == - ]] && job_id=""
    case "$kind" in
      cmux) REVIEW_CMUX_JOB="$job_id"; REVIEW_CMUX_STATE="$job_state"; REVIEW_CMUX_LINE="$line" ;;
      ios) REVIEW_IOS_JOB="$job_id"; REVIEW_IOS_STATE="$job_state"; REVIEW_IOS_LINE="$line" ;;
    esac
  done <<<"$rows"
}

# The Mac line from the Mac job's real state. ios-reload.py publishes the Mac build after a phone passes; when no
# phone did, a finished Mac job is published here (its phones may still be waiting on the iOS job).
review_mac_status() {
  local sha cmux_ci
  sha="$(git -C "$IOS_DIR/.." rev-parse HEAD)"
  case "$REVIEW_CMUX_STATE" in
    done)
      if [[ "${#REVIEW_INSTALLED[@]}" -gt 0 ]]; then
        REVIEW_MAC_STATUS="fleet job $REVIEW_CMUX_JOB, head ${sha:0:12}, published to HQ"
        return 0
      fi
      cmux_ci="$(review_cmux_ci)"
      if [[ -n "$cmux_ci" ]] && "$cmux_ci" publish-hq "$REVIEW_CMUX_JOB" >/dev/null; then
        REVIEW_MAC_STATUS="fleet job $REVIEW_CMUX_JOB, head ${sha:0:12}, published to HQ"
      else
        REVIEW_MAC_STATUS="BLOCKED: fleet job $REVIEW_CMUX_JOB is done, but cmux-ci publish-hq $REVIEW_CMUX_JOB failed"
        return 1
      fi
      ;;
    queued|leased|running|artifact_pending)
      REVIEW_MAC_STATUS="in progress: fleet job $REVIEW_CMUX_JOB is $REVIEW_CMUX_STATE; published when it is done"
      ;;
    failed|cancelled)
      REVIEW_MAC_STATUS="BLOCKED: fleet job $REVIEW_CMUX_JOB $REVIEW_CMUX_STATE; see cmux-ci log $REVIEW_CMUX_JOB"
      return 1
      ;;
    none)
      REVIEW_MAC_STATUS="not submitted: the hand-off stopped before it submitted the fleet jobs (see the error above)"
      return 1
      ;;
    unread)
      # cmux-ci status failed (a controller restart, a network blip) and the job left no terminal receipt: its
      # state is unread, not failed. Resumable (75), like a deadline.
      REVIEW_WAITING=1
      REVIEW_MAC_STATUS="state not read: cmux-ci status did not answer for fleet job $REVIEW_CMUX_JOB; not failed, resume to read it again"
      ;;
    *)
      REVIEW_MAC_STATUS="state unknown: fleet job $REVIEW_CMUX_JOB (cmux-ci status $REVIEW_CMUX_JOB)"
      return 1
      ;;
  esac
}

# The simulator check of this tag's fleet iOS build, on a fleet simulator worker
# (hq scripts/verify-remote.sh): it installs the build in a throwaway simulator,
# signs in with the shared agent account, records it, takes a screenshot, deletes
# the simulator and prints the local evidence directory. Nothing opens on this Mac.
review_fleet_simulator() {
  review_refresh_verify_remote
  local verify="$REVIEW_VERIFY_REMOTE" evidence
  if [[ -z "$verify" ]]; then
    REVIEW_SIM_STATUS="BLOCKED: no verify-remote.sh found (CMUX_HQ_ROOT, or the hq checkout or hq-tools release cmux-ci hq-root names)"
    return 1
  fi
  echo "==> --review: verifying the iOS build in a fleet simulator ($verify)"
  if ! evidence="$("$verify" ios --tag "$TAG" --sign-in agent --record-secs 15 | tail -n 1)" || [[ ! -d "$evidence" ]]; then
    REVIEW_SIM_STATUS="BLOCKED: the fleet simulator check failed (see the error above); retry: $verify ios --tag $TAG --sign-in agent --record-secs 15"
    return 1
  fi
  REVIEW_SIM_STATUS="fleet simulator, signed in (agent account): $evidence (screenshot.png and the recording)"
}

# What one phone's fleet run ended in, by ios-reload.py's exit code: 0 ready, 2 installation pending (the phone
# was offline or locked: the signed build is queued for it), 75 the --wait deadline passed with a job still queued
# or running, 76 another run of this tag holds its jobs. Only a real failure is "failed".
REVIEW_WAITING=0
REVIEW_OBSERVED=0
review_phone_outcome() {
  local label="$1" rc="$2"
  case "$rc" in
    0)
      REVIEW_INSTALLED+=("$label")
      review_phone_result "$label: installed, signed in (verify-iphone-auth PASS)"
      ;;
    2)
      review_phone_result "$label: BLOCKED, installation pending: the signed build is queued for this phone (unlock and connect it; scripts/iphone-install-queue.sh list); resume: $(review_resume_command)"
      REVIEW_FAILED=1
      ;;
    75)
      REVIEW_WAITING=1
      review_phone_result "$label: waiting, not failed: the fleet jobs are still queued or running after ${REVIEW_WAIT}s (see Fleet jobs); resume: $(review_resume_command)"
      ;;
    76)
      REVIEW_WAITING=1
      REVIEW_OBSERVED=1
      review_phone_result "$label: in progress: another run is waiting on this tag's fleet jobs (see Fleet jobs); resume after it exits: $(review_resume_command)"
      ;;
    *)
      echo "error: $label: the fleet hand-off failed (exit $rc); this is a blocker to report" >&2
      review_phone_result "$label: BLOCKED, the fleet hand-off failed (exit $rc; see the error above); resume: $(review_resume_command)"
      REVIEW_FAILED=1
      ;;
  esac
}

# The installed cmux-ios-dev predates hq's self-refresh when its ios-reload.py has none: it keeps the checks it was
# installed with (2026-11-16: a copy from before hq#11064 failed every feat-cmux-next preflight).
review_warn_stale_ios_dev() {
  local program target
  program="${REVIEW_IOS_RELOAD[0]:-}"
  [[ "$(basename "$program")" == cmux-ios-dev && -f "$program" ]] || return 0
  target="$(grep -o "[^' ]*/build-fleet/ios-reload\.py" "$program" | head -n 1)"
  [[ -n "$target" && -f "$target" ]] || return 0
  grep -q 'def refresh_installed_workflow' "$target" && return 0
  echo "warning: $program runs an iOS workflow installed before hq's self-refresh ($target)." >&2
  echo "warning: refresh it once from an hq checkout on main: python3 <cmuxterm-hq>/scripts/install-ios-workflow.py" >&2
}

REVIEW_INSTALLED=()
review_finish() {
  if [[ "${#REVIEW_IOS_RELOAD[@]}" -eq 0 ]]; then
    REVIEW_SIM_STATUS="not run: no build fleet (cmux-ci is not installed)"
  elif [[ "$REVIEW_IOS_STATE" == done ]]; then
    review_fleet_simulator || REVIEW_FAILED=1
  elif [[ "$REVIEW_IOS_STATE" == none ]]; then
    REVIEW_SIM_STATUS="not run: no iOS fleet build of this head was submitted (see the error above)"
    REVIEW_FAILED=1
  elif [[ "$REVIEW_IOS_STATE" == failed || "$REVIEW_IOS_STATE" == cancelled ]]; then
    REVIEW_SIM_STATUS="BLOCKED: the iOS fleet build (job $REVIEW_IOS_JOB) $REVIEW_IOS_STATE; see cmux-ci log $REVIEW_IOS_JOB"
    REVIEW_FAILED=1
  elif [[ "$REVIEW_IOS_STATE" == unread ]]; then
    REVIEW_WAITING=1
    REVIEW_SIM_STATUS="not run yet: cmux-ci status did not answer for the iOS fleet build (job $REVIEW_IOS_JOB); it runs on resume"
  else
    REVIEW_SIM_STATUS="not run yet: the iOS fleet build (job $REVIEW_IOS_JOB) is $REVIEW_IOS_STATE; it runs on resume"
  fi
  review_report
}

# The fleet hand-off: every phone through the fleet installer, then the real state of each job, the Mac build,
# the fleet simulator and the report. Returns 0 ready, 1 a blocker, 75 still waiting on the fleet, 76 another run
# is waiting on the same jobs.
REVIEW_WORKSPACE_USED=""
review_fleet_handoff() {
  local target udid label fleet_rc
  local fleet_args=()
  [[ -n "$REVIEW_WORKSPACE" ]] || REVIEW_WORKSPACE_USED="$(review_default_workspace)"
  echo "==> --review: building on the fleet through ${REVIEW_IOS_RELOAD[*]} (workspace ${REVIEW_WORKSPACE:-$REVIEW_WORKSPACE_USED}; waits up to ${REVIEW_WAIT}s)"
  review_warn_stale_ios_dev
  # The first phone's run waits for the fleet jobs; later runs reuse the same saved jobs and the installed Mac
  # app, and only sign and install. A deadline or another run's wait stops the loop: the later phones would wait
  # on the same jobs.
  for target in "${REVIEW_TARGETS[@]}"; do
    udid="${target%%$'\t'*}"; label="${target#*$'\t'}"
    if [[ "$REVIEW_WAITING" -eq 1 ]]; then
      review_phone_result "$label: not started: waiting on the same fleet jobs; resume: $(review_resume_command)"
      continue
    fi
    echo "==> --review: iPhone $label"
    fleet_args=(--tag "$TAG" --checkout "$(cd "$IOS_DIR/.." && pwd)" --device-id "$udid" --device-only
                --workspace "${REVIEW_WORKSPACE:-$REVIEW_WORKSPACE_USED}" --wait "$REVIEW_WAIT")
    fleet_rc=0
    CMUX_IOS_RELOAD_RESUME="$(review_resume_command)" "${REVIEW_IOS_RELOAD[@]}" "${fleet_args[@]}" || fleet_rc=$?
    review_phone_outcome "$label" "$fleet_rc"
  done
  review_read_jobs
  review_mac_status || REVIEW_FAILED=1
  review_finish
  if [[ "$REVIEW_FAILED" -ne 0 ]]; then
    return 1
  elif [[ "$REVIEW_OBSERVED" -eq 1 ]]; then
    return 76
  elif [[ "$REVIEW_WAITING" -eq 1 ]]; then
    return 75
  fi
  return 0
}

if [[ "$REVIEW" -eq 1 ]]; then
  review_resolve_phones || exit 1
  echo "==> --review: installing on ${#REVIEW_TARGETS[@]} connected iPhone(s)"
  if [[ "$REVIEW_NO_AUTH" -eq 1 ]] && review_resolve_fleet_tools; then
    # ios-reload.py always signs the phone in (its install ends in verify-iphone-auth.sh).
    echo "error: --review --no-auth: hq's fleet iOS installer (${REVIEW_IOS_RELOAD[*]}) has no unauthenticated install," >&2
    echo "error: and agents never build on this Mac; the classic app's --no-auth runs only where cmux-ci is not installed" >&2
    exit 2
  fi
  if review_resolve_fleet_tools; then
    review_rc=0
    review_fleet_handoff || review_rc=$?
    exit "$review_rc"
  fi
  if [[ -n "$(review_cmux_ci)" ]]; then
    # A team machine: builds run on the fleet only, never on this Mac.
    echo "error: --review found no fleet iOS installer, and agents never build on this Mac." >&2
    echo "error: install hq's iOS workflow from a current cmuxterm-hq main checkout:" >&2
    echo "error:   python3 <cmuxterm-hq>/scripts/install-ios-workflow.py   (installs ~/.local/bin/cmux-ios-dev)" >&2
    echo "error: or set CMUX_HQ_ROOT to a current cmuxterm-hq main checkout, then rerun." >&2
    exit 2
  fi
  echo "==> --review: cmux-ci is not installed (no build fleet); building locally"
fi

# Keep the linked xcframework synchronized with the checked-out Ghostty
# submodule before Xcode builds either target. Without this, a local cloud
# fallback can reuse a stale GhosttyKit symlink and compile against an older C
# header even though the Swift sources target the current submodule API.
if [[ ! -x "$GHOSTTYKIT_ENSURE" ]]; then
  echo "error: $GHOSTTYKIT_ENSURE not found or not executable" >&2
  exit 1
fi
"$GHOSTTYKIT_ENSURE"

# Best-effort user notification (mirrors the queue script's notify).
reload_device_notify() {
  local title="$1" body="$2" cmux_bin
  cmux_bin="$(command -v cmux 2>/dev/null || true)"
  [[ -z "$cmux_bin" && -x "$HOME/.local/bin/cmux" ]] && cmux_bin="$HOME/.local/bin/cmux"
  [[ -n "$cmux_bin" ]] || return 0
  "$cmux_bin" notify --title "$title" --body "$body" >/dev/null 2>&1 || true
}

# Auto-setup launch: relaunch the just-installed app signed in (dogfood creds
# injected), gated by the app's own signed-in receipt. Delegates
# to scripts/mobile-dev-launch.sh so there is ONE signed-launch path. Returns
# non-zero on any failure so callers can warn + leave the app installed (75
# passes through mobile-dev-launch's phone-offline/locked deferred-delivery
# code). $1 = device|simulator, $2 = device install id (device only).
auto_setup_launch() {
  local kind="$1" id="${2:-}"
  local args=(--tag "$TAG")
  if [[ "$kind" == "device" ]]; then
    args+=(--device)
    [[ -n "$id" ]] && args+=(--device-id "$id")
    if [[ "$DEVICE_AUTH_REQUIRED" -eq 1 ]]; then
      args+=(
        --auth-profile "$DEVICE_AUTH_PROFILE"
        --expected-account "$DEVICE_AUTH_ACCOUNT"
        --credentials-file "$DEVICE_AUTH_CREDENTIALS_FILE"
      )
    fi
  else
    # --detach: do not attach the simulator console (would block this script).
    # Pass the exact resolved UDID so the launch targets the sim we installed
    # onto, not just the first booted sim sharing the name.
    args+=(--simulator "$SIMULATOR_NAME" --detach)
    [[ -n "$id" ]] && args+=(--simulator-id "$id")
    args+=(--auth-profile agent)
  fi
  # The app's own signed-in receipt is the gate (auto readiness reads its
  # app-receipt-v1 from CMUX_INSTALLED_APP_PATH); no Mac takes part, so there
  # is nothing to pair. A human --no-attach opt-out is still forwarded.
  if [[ "$NO_ATTACH" -eq 1 ]]; then
    args+=(--no-attach)
  fi
  if [[ ! -x "$MOBILE_DEV_LAUNCH" ]]; then
    echo "warning: $MOBILE_DEV_LAUNCH not found/executable; cannot auto-sign-in" >&2
    return 1
  fi
  local installed_app_path="${APP_PATH:-${device_app_path:-}}"
  CMUX_INSTALLED_APP_PATH="$installed_app_path" \
    "$MOBILE_DEV_LAUNCH" "${args[@]}"
}

# Dev-build identity baked into the app's Info.plist (CMUXGitSHA / CMUXDevTag),
# surfaced in-app under Settings > About so a dogfood build is tellable. The
# short SHA marks "+" when the working tree is dirty. Use `git status --porcelain`
# (not `git diff HEAD`) so an UNTRACKED new source file also flips the marker:
# SwiftPM/Xcode compile untracked files under Sources, so a build that contains
# uncommitted local work must never read as a clean committed SHA. These default
# empty in Shared.xcconfig, so a TestFlight/release build shows a clean "1.0.0"
# while a reload shows "1.0.0 (123) · <tag> · <sha>".
GIT_SHA="$(git -C "$IOS_DIR" rev-parse --short HEAD 2>/dev/null || true)"
if [[ -n "$GIT_SHA" && -n "$(git -C "$IOS_DIR" status --porcelain 2>/dev/null)" ]]; then
  GIT_SHA="$GIT_SHA+"
fi

LOCAL_ASC_CONFIG="$IOS_DIR/Config/AppStoreConnect.local.plist"
if [[ -f "$LOCAL_ASC_CONFIG" ]]; then
  ASC_API_KEY_ID="${ASC_API_KEY_ID:-$(/usr/libexec/PlistBuddy -c 'Print :ASC_API_KEY_ID' "$LOCAL_ASC_CONFIG" 2>/dev/null || true)}"
  ASC_API_ISSUER_ID="${ASC_API_ISSUER_ID:-$(/usr/libexec/PlistBuddy -c 'Print :ASC_API_ISSUER_ID' "$LOCAL_ASC_CONFIG" 2>/dev/null || true)}"
  ASC_API_KEY_PATH="${ASC_API_KEY_PATH:-$(/usr/libexec/PlistBuddy -c 'Print :ASC_API_KEY_PATH' "$LOCAL_ASC_CONFIG" 2>/dev/null || true)}"
fi

XCODE_AUTH_ARGS=()
DEVICE_SIGNING_BACKEND="xcode-account"
if [[ "$RELOAD_DEVICE" -eq 1 ]]; then
  if ! DEVICE_SIGNING_BACKEND="$(cmux_ios_device_signing_backend \
      "${ASC_API_KEY_ID:-}" "${ASC_API_ISSUER_ID:-}" "${ASC_API_KEY_PATH:-}")"; then
    exit 2
  fi
  if [[ "$DEVICE_SIGNING_BACKEND" == "asc-api-key" ]]; then
    if [[ ! -f "$ASC_API_KEY_PATH" || ! -r "$ASC_API_KEY_PATH" ]]; then
      echo "error: ASC_API_KEY_PATH must be a readable file: $ASC_API_KEY_PATH" >&2
      exit 2
    fi
    XCODE_AUTH_ARGS=(
      -authenticationKeyPath "$ASC_API_KEY_PATH"
      -authenticationKeyID "$ASC_API_KEY_ID"
      -authenticationKeyIssuerID "$ASC_API_ISSUER_ID"
    )
    echo "==> Device signing backend: App Store Connect API key"
  else
    echo "==> Device signing backend: local Xcode account"
  fi
fi

run_and_capture() {
  local log_path="$1"
  shift

  set +e
  "$@" 2>&1 | tee "$log_path"
  local status="${PIPESTATUS[0]}"
  set -e

  return "$status"
}

print_device_build_failure() {
  local log_path="$1"

  if grep -Eiq "No Accounts|No profiles|requires a development team|requires a provisioning profile|provisioning profile|Automatic signing|Signing for .* requires|No signing certificate|doesn't include the selected device|requires a signing certificate" "$log_path"; then
    cat >&2 <<EOF
error: physical device reload needs local iOS signing setup.

Xcode could not sign the tagged app for a connected device. Set up an Apple
Developer account in Xcode or provide App Store Connect API credentials through
ASC_API_KEY_ID, ASC_API_ISSUER_ID, and ASC_API_KEY_PATH, make sure the device is
registered for the team, then retry with either:

  IOS_DEVELOPMENT_TEAM=<TEAM_ID> ios/scripts/reload.sh --tag $TAG --device
  ios/scripts/reload.sh --tag $TAG --device --team <TEAM_ID>

The script does not store signing credentials or hardcode team ids.
Build log:
  $log_path
EOF
  elif grep -Eiq "developer disk image could not be mounted|Timed out waiting for all destinations|destination specifier|not eligible" "$log_path"; then
    cat >&2 <<EOF
error: physical device reload needs the connected device to be ready for Xcode.

Xcode could not prepare the selected iPhone/iPad as a build destination. Make
sure the device is unlocked, trusted, in Developer Mode, and supported by the
installed Xcode device support files.
Build log:
  $log_path
EOF
  else
    cat >&2 <<EOF
error: physical device build failed.
Build log:
  $log_path
EOF
  fi
}

select_device() {
  IOS_DEVICE_ID_REQUEST="$DEVICE_ID" IOS_DEVICE_NAME_REQUEST="$DEVICE_NAME" /usr/bin/python3 - <<'PY'
import json
import os
import subprocess
import sys
import tempfile

requested_id = os.environ.get("IOS_DEVICE_ID_REQUEST", "")
requested_name = os.environ.get("IOS_DEVICE_NAME_REQUEST", "")

with tempfile.NamedTemporaryFile() as output:
    result = subprocess.run(
        ["xcrun", "devicectl", "list", "devices", "--json-output", output.name],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    if result.returncode != 0:
        print(result.stderr, file=sys.stderr, end="")
        raise SystemExit(result.returncode)
    output.seek(0)
    data = json.load(output)

devices = []
for device in data.get("result", {}).get("devices", []):
    hardware = device.get("hardwareProperties", {})
    connection = device.get("connectionProperties", {})
    properties = device.get("deviceProperties", {})
    if hardware.get("platform") != "iOS":
        continue
    if hardware.get("reality") != "physical":
        continue
    if connection.get("pairingState") != "paired":
        continue

    coredevice_id = str(device.get("identifier") or "")
    hardware_udid = str(hardware.get("udid") or "")
    destination_id = hardware_udid or coredevice_id
    install_id = coredevice_id or hardware_udid
    if not destination_id or not install_id:
        continue

    name = properties.get("name") or destination_id
    ids = {
        coredevice_id,
        hardware_udid,
        str(hardware.get("serialNumber") or ""),
        str(hardware.get("ecid") or ""),
    }
    boot_state = str(properties.get("bootState") or "")
    transport = str(connection.get("transportType") or "")
    tunnel_state = str(connection.get("tunnelState") or "")
    has_modern_coredevice_status = bool(properties.get("developerModeStatus"))
    available = (
        boot_state.lower() == "booted"
        or (
            transport == "localNetwork"
            and tunnel_state != "unavailable"
            and has_modern_coredevice_status
        )
    )
    devices.append({
        "identifier": destination_id,
        "install_identifier": install_id,
        "name": name,
        "ids": ids,
        "available": available,
        "boot": properties.get("bootState") or "unknown",
        "tunnel": connection.get("tunnelState") or "unknown",
    })

if requested_id:
    exact_matches = [
        device for device in devices
        if any(requested_id == candidate for candidate in device["ids"])
    ]
    partial_matches = [
        device for device in devices
        if any(requested_id in candidate for candidate in device["ids"])
    ]
    matches = exact_matches or partial_matches
    if len(matches) > 1:
        print(f"error: device id is ambiguous: {requested_id}", file=sys.stderr)
        for device in matches:
            print(f"  {device['name']} ({device['identifier']})", file=sys.stderr)
        raise SystemExit(1)
    if matches:
        device = matches[0]
        if not device["available"]:
            print(
                f"error: requested device is not available: {device['name']} ({device['identifier']}), "
                f"boot={device['boot']}, tunnel={device['tunnel']}",
                file=sys.stderr,
            )
            raise SystemExit(1)
        print(f"{device['identifier']}\t{device['install_identifier']}\t{device['name']}")
        raise SystemExit(0)
    print(f"error: requested device id not found: {requested_id}", file=sys.stderr)
    raise SystemExit(1)

if requested_name:
    matches = [device for device in devices if device["name"] == requested_name]
    if not matches:
        matches = [device for device in devices if requested_name.lower() in device["name"].lower()]
    if len(matches) > 1:
        print(f"error: device name is ambiguous: {requested_name}", file=sys.stderr)
        for device in matches:
            print(f"  {device['name']} ({device['identifier']})", file=sys.stderr)
        raise SystemExit(1)
    if matches:
        device = matches[0]
        if not device["available"]:
            print(
                f"error: requested device is not available: {device['name']} ({device['identifier']}), "
                f"boot={device['boot']}, tunnel={device['tunnel']}",
                file=sys.stderr,
            )
            raise SystemExit(1)
        print(f"{device['identifier']}\t{device['install_identifier']}\t{device['name']}")
        raise SystemExit(0)
    print(f"error: requested device name not found: {requested_name}", file=sys.stderr)
    raise SystemExit(1)

for device in devices:
    if device["available"]:
        print(f"{device['identifier']}\t{device['install_identifier']}\t{device['name']}")
        raise SystemExit(0)

print("error: no available paired physical iPhone/iPad found", file=sys.stderr)
if devices:
    print("Connected paired physical iOS devices:", file=sys.stderr)
    for device in devices:
        print(
            f"  {device['name']} ({device['identifier']}), boot={device['boot']}, tunnel={device['tunnel']}",
            file=sys.stderr,
        )
raise SystemExit(1)
PY
}

reload_simulator() {
  echo "==> Building simulator app (tag: $TAG, simulator: $SIMULATOR_NAME${SIMULATOR_ID:+, id: $SIMULATOR_ID})"

  # Build the Swift package + app target with -O / wholemodule even on
  # Debug. The VT parser + snapshot rehydration runs on every push from
  # the Mac (potentially >60Hz with the frame-driven event path); -O0
  # compiled Swift is fast enough to compile but produces materially
  # slower runtime code. Keep Debug configuration so codesigning and
  # debug info still work, but force the compiler to optimize.
  xcodebuild \
    ${XCODEBUILD_PARALLEL_ARGS[@]+"${XCODEBUILD_PARALLEL_ARGS[@]}"} \
    -workspace "$WORKSPACE" \
    -scheme "$SCHEME" \
    -configuration Debug \
    -destination "$DESTINATION" \
    -derivedDataPath "$DERIVED_DATA" \
    ${IROH_RELAY_POLICY_BUILD_ARGS[@]+"${IROH_RELAY_POLICY_BUILD_ARGS[@]}"} \
    CMUX_APP_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
    CMUX_HOST_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
    PRODUCT_DISPLAY_NAME="$DISPLAY_NAME" \
    CMUX_GIT_SHA="$GIT_SHA" \
    CMUX_DEV_TAG="$TAG" \
    CMUX_PRESENCE_BASE_URL="${CMUX_PRESENCE_BASE_URL:-}" \
    CMUX_IOS_AUTH_ENV="$CMUX_IOS_AUTH_ENV_VALUE" \
    CMUX_API_BASE_URL="$CMUX_IOS_SIMULATOR_API_BASE_URL_VALUE" \
    CMUX_IROH_BROKER_BASE_URL="$CMUX_IOS_IROH_BROKER_BASE_URL_VALUE" \
    CMUX_IROH_V2_ENVIRONMENT="$CMUX_IROH_V2_ENVIRONMENT_VALUE" \
    CMUX_IROH_V2_BASE_URL="$CMUX_IROH_V2_BASE_URL_VALUE" \
    EXCLUDED_SOURCE_FILE_NAMES=Info.plist \
    CODE_SIGNING_ALLOWED=NO \
    SWIFT_OPTIMIZATION_LEVEL=-O \
    SWIFT_COMPILATION_MODE=wholemodule \
    GCC_OPTIMIZATION_LEVEL=s \
    ${SWIFT_WORKAROUND_ARGS[@]+"${SWIFT_WORKAROUND_ARGS[@]}"} \
    build

  APP_PATH="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/cmux.app"
  if [[ ! -d "$APP_PATH" ]]; then
    echo "error: built app not found at $APP_PATH" >&2
    exit 1
  fi

  if [[ -n "$SIMULATOR_ID" ]]; then
    SIM_ID="$SIMULATOR_ID"
  else
    SIM_ID="$(SIMULATOR_NAME="$SIMULATOR_NAME" /usr/bin/python3 - <<'PY'
import json
import os
import subprocess
import sys

name = os.environ["SIMULATOR_NAME"]
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))
for runtimes in data.get("devices", {}).values():
    for device in runtimes:
        if device.get("name") == name and device.get("isAvailable", True):
            print(device["udid"])
            raise SystemExit(0)
print(f"error: simulator not found: {name}", file=sys.stderr)
raise SystemExit(1)
PY
    )"
  fi

  xcrun simctl boot "$SIM_ID" >/dev/null 2>&1 || true
  xcrun simctl install "$SIM_ID" "$APP_PATH"

  if [[ "$LAUNCH" -eq 1 && "$SIMULATOR_LAUNCH" -eq 1 ]]; then
    xcrun simctl terminate "$SIM_ID" "$BUNDLE_ID" >/dev/null 2>&1 || true
    if [[ "$NO_SETUP" -eq 1 || "$NO_SIGN_IN" -eq 1 ]]; then
      xcrun simctl launch "$SIM_ID" "$BUNDLE_ID" >/dev/null
    elif ! auto_setup_launch simulator "$SIM_ID"; then
      echo "error: installed $BUNDLE_ID, but signed setup failed; refusing an unpaired fallback launch" >&2
      echo "error: repair the tagged Mac/Iroh route, or pass --no-attach, --no-sign-in, or --no-setup explicitly" >&2
      return 1
    fi
  elif [[ "$LAUNCH" -eq 1 ]]; then
    echo "==> simulator installed but not launched because the trusted phone reload owns the tagged Mac pairing"
  fi

  cat <<EOF
==> iOS simulator reload succeeded
App path:
  $APP_PATH
Bundle id:
  $BUNDLE_ID
Simulator:
  $SIMULATOR_NAME ($SIM_ID)
EOF
  if [[ "$PROD_AUTH" -eq 1 ]]; then
    cat <<EOF
Auth environment:
  production (--prod-auth): sign in in-app with your real account, then pair
  with the Mac DEV build that has tag $TAG.
EOF
  fi
}

# Every phone build ships with the same-tag Mac dev build (the iOS app is
# unusable without its Mac). Build the Mac tag first when missing; refuse to
# ship a phone-only build when that fails.
mac_app_present() {
  [[ -d "$(cmux_attach_mac_app_path "$TAG")" ]] && return 0
  compgen -G "$HOME/Library/Developer/Xcode/DerivedData/cmux-$TAG/Build/Products/Debug/cmux DEV*.app" >/dev/null 2>&1
}

ensure_mac_build() {
  mac_app_present && return 0
  if [[ "${CMUX_IOS_SKIP_MAC_BUILD_CHECK:-0}" == "1" ]]; then
    echo "warning: same-tag Mac dev build missing (CMUX_IOS_SKIP_MAC_BUILD_CHECK=1; shipping phone-only at your own risk)" >&2
    return 0
  fi
  local repo_root mac_reload
  repo_root="$(cd "$IOS_DIR/.." && pwd)"
  if [[ -x "$repo_root/scripts/reload-cloud.sh" ]]; then
    mac_reload="$repo_root/scripts/reload-cloud.sh"
  else
    mac_reload="$repo_root/scripts/reload.sh"
  fi
  echo "==> same-tag Mac dev build missing for '$TAG'; building it first ($mac_reload)"
  if ! ( cd "$repo_root" && "$mac_reload" --tag "$TAG" ); then
    echo "error: Mac tagged build failed; refusing to ship a phone-only iOS build (the iOS app is unusable without its Mac)." >&2
    echo "error: build it manually (./scripts/reload-cloud.sh --tag $TAG or ./scripts/reload.sh --tag $TAG), then re-run." >&2
    exit 1
  fi
  if ! mac_app_present; then
    echo "error: Mac build finished but no tagged Mac app was found; refusing a phone-only iOS build." >&2
    exit 1
  fi
}

reload_device() {
  local selection
  local selected_device_id
  local selected_device_install_id
  local selected_device_name
  local selection_remainder
  local device_destination
  local device_app_path
  local build_log
  local tab
  local build_args
  local configuration="Debug"
  local fallback_entitlements_dir
  local fallback_build_log
  local queue_mode=0
  local queued_device_id=""

  ensure_mac_build

  # Reachability uses ONE probe implementation (the queue script's), so the
  # local and cloud reload paths agree on what "unreachable" means, including
  # the CMUX_IPHONE_QUEUE_FORCE_UNREACHABLE test hook. select_device still owns
  # name/ambiguity resolution for reachable devices, and its failure is treated
  # as unreachable too (the phone can drop between probe and selection).
  # A --device-name target never falls back to the DEFAULT device id: queueing
  # a build for a different phone than the one named would install it on the
  # wrong device.
  local probe_id="$DEVICE_ID"
  if [[ -z "$probe_id" && -z "$DEVICE_NAME" ]]; then
    probe_id="$DEFAULT_DEVICE_ID"
  fi
  local device_unreachable=0
  if [[ -n "$probe_id" && -x "$QUEUE_SCRIPT" ]] \
      && ! "$QUEUE_SCRIPT" probe --device-id "$probe_id" >/dev/null 2>&1; then
    device_unreachable=1
  elif ! selection="$(select_device)"; then
    device_unreachable=1
  fi

  if [[ "$device_unreachable" -eq 1 ]]; then
    # The target iPhone is unreachable. Build anyway and park the signed app in
    # the offline install queue so it auto-installs when the phone reconnects,
    # instead of silently shipping simulator-only.
    queued_device_id="$probe_id"
    if [[ "$ALLOW_DEVICE_REGISTRATION" -eq 1 ]]; then
      echo "error: --allow-device-registration needs the device connected; cannot queue" >&2
      exit 1
    fi
    if [[ -z "$queued_device_id" ]]; then
      if [[ -n "$DEVICE_NAME" ]]; then
        echo "error: device '$DEVICE_NAME' is unreachable and name targets cannot be queued (the queue needs a stable id); pass --device-id instead" >&2
      else
        echo "error: iPhone unreachable and no device id to queue for (pass --device-id, set CMUX_IPHONE_DEVICE_ID, or write ~/.config/cmux/iphone-device-id)" >&2
      fi
      exit 1
    fi
    if [[ ! -x "$QUEUE_SCRIPT" ]]; then
      echo "error: iPhone unreachable and $QUEUE_SCRIPT is missing; cannot queue the build" >&2
      exit 1
    fi
    queue_mode=1
    selected_device_name="(unreachable, queueing for $queued_device_id)"
    echo "==> iPhone unreachable; the signed build will be QUEUED for auto-install on reconnect"
  else
    tab=$'\t'
    selected_device_id="${selection%%"$tab"*}"
    selection_remainder="${selection#*"$tab"}"
    selected_device_install_id="${selection_remainder%%"$tab"*}"
    selected_device_name="${selection_remainder#*"$tab"}"
  fi
  device_destination="generic/platform=iOS"
  if [[ "$queue_mode" -eq 0 && "$ALLOW_DEVICE_REGISTRATION" -eq 1 ]]; then
    device_destination="platform=iOS,id=$selected_device_id"
  fi
  device_app_path="$DERIVED_DATA/Build/Products/Debug-iphoneos/cmux.app"
  build_log="${TMPDIR:-/tmp}/cmux-ios-device-build-$TAG_SLUG.log"

  echo "==> Building physical device app (tag: $TAG, device: $selected_device_name)"

  build_args=(
    xcodebuild
    ${XCODEBUILD_PARALLEL_ARGS[@]+"${XCODEBUILD_PARALLEL_ARGS[@]}"}
    -workspace "$WORKSPACE"
    -scheme "$SCHEME"
    -configuration "$configuration"
    -destination "$device_destination"
    -derivedDataPath "$DERIVED_DATA"
  )
  build_args+=(${IROH_RELAY_POLICY_BUILD_ARGS[@]+"${IROH_RELAY_POLICY_BUILD_ARGS[@]}"})

  if [[ "$ALLOW_PROVISIONING_UPDATES" -eq 1 ]]; then
    build_args+=(-allowProvisioningUpdates)
  fi

  if [[ "$ALLOW_DEVICE_REGISTRATION" -eq 1 ]]; then
    build_args+=(-allowProvisioningDeviceRegistration)
  fi

  # bash 3.2 + set -u errors on expanding an empty array; guard the expansion.
  build_args+=(${XCODE_AUTH_ARGS[@]+"${XCODE_AUTH_ARGS[@]}"})

  build_args+=(
    CMUX_APP_BUNDLE_IDENTIFIER="$BUNDLE_ID"
    CMUX_HOST_BUNDLE_IDENTIFIER="$BUNDLE_ID"
    PRODUCT_DISPLAY_NAME="$DISPLAY_NAME"
    CMUX_GIT_SHA="$GIT_SHA"
    CMUX_DEV_TAG="$TAG"
    CMUX_PRESENCE_BASE_URL="${CMUX_PRESENCE_BASE_URL:-}"
    CMUX_IOS_AUTH_ENV="$CMUX_IOS_AUTH_ENV_VALUE"
    CMUX_API_BASE_URL="$CMUX_IOS_DEVICE_API_BASE_URL_VALUE"
    CMUX_IROH_BROKER_BASE_URL="$CMUX_IOS_IROH_BROKER_BASE_URL_VALUE"
    CMUX_IROH_V2_ENVIRONMENT="$CMUX_IROH_V2_ENVIRONMENT_VALUE"
    CMUX_IROH_V2_BASE_URL="$CMUX_IROH_V2_BASE_URL_VALUE"
    EXCLUDED_SOURCE_FILE_NAMES=Info.plist
    CODE_SIGNING_ALLOWED=YES
    CODE_SIGN_STYLE=Automatic
    # Force Swift -O / wholemodule on Debug. See the same flags on the
    # simulator path for why.
    SWIFT_OPTIMIZATION_LEVEL=-O
    SWIFT_COMPILATION_MODE=wholemodule
    GCC_OPTIMIZATION_LEVEL=s
  )

  if [[ "${#SWIFT_WORKAROUND_ARGS[@]}" -gt 0 ]]; then
    build_args+=("${SWIFT_WORKAROUND_ARGS[@]}")
  fi

  if [[ -n "$DEVELOPMENT_TEAM" ]]; then
    build_args+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
  fi

  # First attempt always uses the configured full entitlements. Existing tagged
  # App IDs whose provisioning profiles already grant group.dev.cmux.ios keep
  # shared-container push behavior with no special case.
  if ! run_and_capture "$build_log" "${build_args[@]}" build; then
    if cmux_ios_tagged_device_app_group_fallback_allowed \
        "$configuration" "$DEVICE_SIGNING_BACKEND" "$ALLOW_PROVISIONING_UPDATES" \
        && cmux_ios_device_build_failed_for_app_group_entitlement "$build_log"; then
      fallback_entitlements_dir="$DERIVED_DATA/TaggedDeviceEntitlements/no-app-group"
      fallback_build_log="${TMPDIR:-/tmp}/cmux-ios-device-build-$TAG_SLUG-no-app-group.log"
      cmux_ios_render_tagged_device_no_app_group_entitlements "$fallback_entitlements_dir"
      echo "==> ASC API-key profile cannot grant group.dev.cmux.ios; retrying tagged Debug device signing without the App Group"
      if ! run_and_capture "$fallback_build_log" "${build_args[@]}" \
          "CMUX_APP_CODE_SIGN_ENTITLEMENTS=$fallback_entitlements_dir/cmux.entitlements" \
          "CMUX_NOTIFICATION_SERVICE_CODE_SIGN_ENTITLEMENTS=$fallback_entitlements_dir/NotificationService.entitlements" \
          build; then
        print_device_build_failure "$fallback_build_log"
        exit 1
      fi
    else
      print_device_build_failure "$build_log"
      exit 1
    fi
  fi

  if [[ ! -d "$device_app_path" ]]; then
    echo "error: built device app not found at $device_app_path" >&2
    exit 1
  fi

  if [[ "$queue_mode" -eq 1 ]]; then
    local enqueue_args
    enqueue_args=(enqueue --tag "$TAG" --app "$device_app_path" \
      --device-id "$queued_device_id" --checkout "$(cd "$IOS_DIR/.." && pwd)")
    if [[ "$DEVICE_AUTH_REQUIRED" -eq 1 ]]; then
      enqueue_args+=(
        --auth-profile "$DEVICE_AUTH_PROFILE"
        --expected-account "$DEVICE_AUTH_ACCOUNT"
        --credentials-file "$DEVICE_AUTH_CREDENTIALS_FILE"
      )
    elif [[ "$NO_ATTACH" -eq 1 || "$NO_SIGN_IN" -eq 1 || "$NO_SETUP" -eq 1 ]]; then
      # The preflight above permits this branch only after a human explicitly
      # opted out of the iPhone auth gate. Keep that intent visible in the
      # persistent queue entry instead of relying only on the opt-out flags.
      enqueue_args+=(--allow-unauthenticated)
    else
      echo "error: cannot queue a physical iPhone build without its personal auth contract" >&2
      echo "error: provide the personal profile, or use --prod-auth for a manual in-app sign-in after the phone reconnects" >&2
      return 1
    fi
    [[ "$NO_ATTACH" -eq 1 ]] && enqueue_args+=(--no-attach)
    [[ "$NO_SIGN_IN" -eq 1 ]] && enqueue_args+=(--no-sign-in)
    [[ "$NO_SETUP" -eq 1 ]] && enqueue_args+=(--no-setup)
    [[ "$LAUNCH" -eq 0 ]] && enqueue_args+=(--no-launch)
    "$QUEUE_SCRIPT" "${enqueue_args[@]}"
    # Queued is NOT installed: report it truthfully with a distinct exit code
    # (75 = delivery deferred), notify so the human can unlock/reconnect, and
    # exit promptly instead of retrying or watching.
    reload_device_notify "iPhone offline: $TAG build queued" \
      "Reconnect/unlock the iPhone to receive the '$TAG' dev build (auto-installs on reconnect). Manual retry: scripts/iphone-install-queue.sh drain"
    echo "==> queued; unlock/reconnect the iPhone to receive. Retry: scripts/iphone-install-queue.sh drain (then scripts/verify-iphone-auth.sh --tag $TAG --device-id $queued_device_id)"
    return 75
  fi

  echo "==> Installing physical device app"
  if [[ ! -x "$DEVICE_PROCESS_HELPER" ]]; then
    echo "error: $DEVICE_PROCESS_HELPER not found or not executable" >&2
    exit 1
  fi
  "$DEVICE_PROCESS_HELPER" terminate-installed \
    --device-id "$selected_device_install_id" \
    --bundle-id "$BUNDLE_ID"
  # CMUX_SANCTIONED_IPHONE_INSTALL marks this install as coming from the
  # sanctioned wrapper flow, so the cmuxterm-hq local-build-guards devicectl
  # interceptor lets it through while refusing raw agent installs (which skip
  # sign-in). Inert on machines without the guards.
  CMUX_SANCTIONED_IPHONE_INSTALL=1 \
    xcrun devicectl device install app --device "$selected_device_install_id" "$device_app_path"

  local device_auth_status
  if [[ "$DEVICE_AUTH_REQUIRED" -eq 1 ]]; then
    device_auth_status="staged (--no-launch; authenticated mobile-dev-launch runs separately or on queue reconnect)"
  else
    device_auth_status="not launched (--no-launch; auth gate skipped by explicit opt-out)"
  fi
  if [[ "$LAUNCH" -eq 1 ]]; then
    if [[ "$NO_SETUP" -eq 1 || "$NO_SIGN_IN" -eq 1 ]]; then
      # Plain launch (no sign-in / no pair); reachable only via --prod-auth or
      # the human-only CMUX_ALLOW_UNAUTHENTICATED_INSTALL=1. A launch failure
      # (most commonly a LOCKED device) must not fail the whole reload here.
      # --review --no-auth: the first launch also drops the tag's stored session (CMUX_UITEST_CLEAR_AUTH).
      local clear_auth=()
      [[ "$REVIEW_NO_AUTH" -eq 1 ]] && clear_auth=(env DEVICECTL_CHILD_CMUX_UITEST_CLEAR_AUTH=1)
      if ! ${clear_auth[@]+"${clear_auth[@]}"} xcrun devicectl device process launch --terminate-existing --device "$selected_device_install_id" "$BUNDLE_ID" >/dev/null 2>&1; then
        echo "warning: installed but could not launch $BUNDLE_ID (device locked? unlock the iPhone and tap the app)" >&2
      fi
      if [[ "$PROD_AUTH" -eq 1 ]]; then
        device_auth_status="manual (--prod-auth): sign in in-app, then pair with the tagged Mac"
      else
        device_auth_status="UNVERIFIED (explicit opt-out): NOT signed in; verify later with scripts/verify-iphone-auth.sh --tag $TAG --device-id $selected_device_install_id"
      fi
    else
      local setup_rc=0
      auto_setup_launch device "$selected_device_install_id" || setup_rc=$?
      if [[ "$setup_rc" -eq 75 ]]; then
        # Phone went offline or is LOCKED mid-delivery: park the already-built
        # signed app in the install queue so it lands on unlock/reconnect,
        # notify, and exit promptly with the deferred-delivery code. Never
        # watch for unlock here. Only claim "queued" if the enqueue succeeded.
        # Preserve the caller's --no-attach so the queued drain honors the
        # human-authorized unpaired intent instead of escalating to ensure-mac
        # (this branch only runs with NO_SETUP=0 and NO_SIGN_IN=0).
        local deferred_enqueue_args
        deferred_enqueue_args=(enqueue --tag "$TAG" --app "$device_app_path" \
          --device-id "$selected_device_install_id" --checkout "$(cd "$IOS_DIR/.." && pwd)")
        if [[ "$DEVICE_AUTH_REQUIRED" -eq 1 ]]; then
          deferred_enqueue_args+=(
            --auth-profile "$DEVICE_AUTH_PROFILE"
            --expected-account "$DEVICE_AUTH_ACCOUNT"
            --credentials-file "$DEVICE_AUTH_CREDENTIALS_FILE"
          )
        else
          # This can only be reached for a human-authorized opt-out, as
          # reload's iPhone auth preflight rejects every other no-auth path.
          deferred_enqueue_args+=(--allow-unauthenticated)
        fi
        [[ "$NO_ATTACH" -eq 1 ]] && deferred_enqueue_args+=(--no-attach)
        if ! "$QUEUE_SCRIPT" "${deferred_enqueue_args[@]}"; then
          echo "error: iPhone is locked/offline AND the build could NOT be queued; nothing will auto-install" >&2
          echo "error: retry after unlocking: scripts/mobile-dev-launch.sh --tag $TAG --device --device-id $selected_device_install_id --readiness app-receipt --auth-profile personal" >&2
          return 1
        fi
        reload_device_notify "iPhone locked/offline: $TAG build queued" \
          "Unlock/reconnect the iPhone to receive the '$TAG' dev build (auto-installs via the queue). Manual retry: scripts/iphone-install-queue.sh drain"
        echo "==> queued; unlock to receive. Retry: scripts/iphone-install-queue.sh drain (then scripts/verify-iphone-auth.sh --tag $TAG --device-id $selected_device_install_id)"
        return 75
      elif [[ "$setup_rc" -ne 0 ]]; then
        # A plain fallback can reuse stale pairing state and look dogfood-ready
        # while the matching tagged Iroh route is absent. Fail closed unless the
        # caller explicitly requested a plain launch above.
        echo "error: installed $BUNDLE_ID, but the iPhone auth gate failed; refusing an unpaired fallback launch" >&2
        echo "error: retry: scripts/mobile-dev-launch.sh --tag $TAG --device --device-id $selected_device_install_id --readiness app-receipt --auth-profile personal" >&2
        return 1
      elif [[ "$NO_ATTACH" -eq 1 ]]; then
        # Signed launch without pairing (human-authorized opt-out): the auth
        # gate never ran, so this install must not be reported as verified.
        device_auth_status="UNVERIFIED (--no-attach opt-out): sign-in attempted but not proven; check with scripts/verify-iphone-auth.sh --tag $TAG --device-id $selected_device_install_id"
      else
        device_auth_status="verified signed in + paired (iPhone auth gate PASS; re-check: scripts/verify-iphone-auth.sh --tag $TAG --device-id $selected_device_install_id)"
      fi
    fi
  fi

  cat <<EOF
==> iOS physical device reload succeeded
App path:
  $device_app_path
Bundle id:
  $BUNDLE_ID
Device:
  $selected_device_name ($selected_device_id)
Auth:
  $device_auth_status
EOF
  if [[ "$PROD_AUTH" -eq 1 ]]; then
    cat <<EOF
Auth environment:
  production (--prod-auth): sign in in-app with your real account, then pair
  with the Mac DEV build that has tag $TAG.
EOF
  fi
}

echo "==> iOS reload starting (tag: $TAG)"

if [[ "$RELOAD_DEVICE" -eq 1 && "$LAUNCH" -eq 1 && "$NO_SETUP" -eq 0 && "$NO_SIGN_IN" -eq 0 && "$NO_ATTACH" -eq 0 ]]; then
  SIMULATOR_LAUNCH=0
  echo "==> combined phone reload will install but not launch the simulator to preserve the personal Mac pairing"
fi

if [[ "$RELOAD_SIMULATOR" -eq 1 ]]; then
  reload_simulator
fi

if [[ "$REVIEW" -eq 1 ]]; then
  REVIEW_MAC_STATUS="local build"
  REVIEW_CMUX_LINE="not used: built on this Mac (no build fleet)"
  REVIEW_IOS_LINE="$REVIEW_CMUX_LINE"
  for target in "${REVIEW_TARGETS[@]}"; do
    DEVICE_ID="${target%%$'\t'*}"
    # `( f ) || rc=$?` would run f with set -e off, so a failed install could fall
    # through to launching an older build of the tag and pass its gate.
    set +e
    ( set -e; reload_device )
    device_rc=$?
    set -e
    if [[ "$device_rc" -eq 0 ]]; then
      REVIEW_INSTALLED+=("$target")
      if [[ "$REVIEW_NO_AUTH" -eq 1 ]]; then
        review_phone_result "${target#*$'\t'}: installed, not signed in (--no-auth)"
      else
        review_phone_result "${target#*$'\t'}: installed, signed in (iPhone auth gate PASS)"
      fi
    else
      review_phone_result "${target#*$'\t'}: BLOCKED, install or auth gate failed (exit $device_rc)"
      REVIEW_FAILED=1
    fi
  done
  review_finish
  [[ "$REVIEW_FAILED" -eq 0 ]] || exit 1
elif [[ "$RELOAD_DEVICE" -eq 1 ]]; then
  reload_device
fi
