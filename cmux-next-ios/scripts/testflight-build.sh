#!/usr/bin/env bash
# App Store build of cmux-next-ios: archive -> export an App Store IPA -> verify
# -> validate with Apple. Nothing is uploaded unless --upload is passed.
#
# By default it builds for App Store Connect app "cmux INTERNAL" (bundle
# dev.cmux.app.internal, ASC app id 6791408425), the TestFlight lane
# (.github/workflows/ios-internal-nightly.yml). `--config AppStore` with the
# production identity (--app-id, --bundle-id com.cmux.app, --app-name and the
# App Store profile names, or the CMUX_MOBILE_* variables below) builds the
# public App Store app, the record the classic ios/ app used, at the AppStore
# configuration's own MARKETING_VERSION (1.0.0; the INTERNAL lane keeps the base
# one). main's .github/workflows/ios-app-store.yml still builds the classic ios/
# app; `--config AppStore` runs by hand or from the one-off rc/ upload workflow
# (ios-appstore-next-review.yml on rc/cnx-ios-appstore-review), which archives
# with --unsigned --no-asc and signs with --from-archive. The bundle id must be the one
# project.yml gives the configuration, and the App Store Connect record must
# have exactly that name and bundle id, or nothing is built. `--config Beta`
# (bundle com.cmux.app.beta, App Store Connect app "cmux β") is the public
# TestFlight beta: AppStore's production build under its own identity, a
# TestFlight build (never --submittable), built from the dispatch-only RC
# workflow .github/workflows/ios-beta-testflight.yml (verify/public-beta.md).
#
# usage: cmux-next-ios/scripts/testflight-build.sh [--ref <git ref>] [--marketing-version X.Y.Z]
#          [--build-number N] [--internal-only | --submittable] [--allow-backend-down]
#          [--unsigned] [--skip-validate] [--upload]
#          [--no-asc] [--from-archive <CmuxMobileApp.xcarchive>]
#          [--config TestFlight|TestFlightStaging|AppStore|Beta]
#          [--app-id <ASC app id>] [--bundle-id <id>] [--app-name <ASC record name>]
#          [--what-to-test <text>]
#
#   --ref                 commit to build (default HEAD); build only source recorded at this commit
#   --marketing-version   CFBundleShortVersionString (default: project.yml MARKETING_VERSION, the
#                         configuration's own when it sets one); must be >= every version
#                         already uploaded to the app record
#   --build-number        CFBundleVersion (default: 14-digit UTC timestamp, like the
#                         ios/ INTERNAL lane); must be above the latest INTERNAL build
#   --internal-only       testFlightInternalTestingOnly: the build can never go to
#                         external groups (e.g. "cmux family")
#   --submittable         a build App Review may take (any --config, e.g. the cmux INTERNAL
#                         record's TestFlight build): refuses --internal-only and checks the
#                         version against the record's last approved App Store version, as
#                         --config AppStore always does (ios-internal-nightly.yml `submittable`)
#   --allow-backend-down  archive even if the production Worker's /v1/health is not
#                         live with only the production Stack project (never with --upload)
#   --unsigned            no distribution identity needed: archive unsigned and run the
#                         binary checks only (no export, no validation)
#   --skip-validate       skip `altool --validate-app` (with --upload: --internal-only only;
#                         the upload validates the same)
#   --upload              upload the validated IPA to cmux INTERNAL (off by default)
#   --no-asc              build host without App Store Connect access: skip every ASC
#                         call; needs --unsigned, --marketing-version and --build-number
#   --config              TestFlight (default: production) or TestFlightStaging (the same app
#                         record and signing, with the development Stack project, the dev
#                         cmux-mobile-api Worker and cloud-api-staging; project.yml), or
#                         AppStore (production, bundle com.cmux.app: pass the production
#                         identity below), or Beta (production, bundle com.cmux.app.beta,
#                         "cmux β": the public TestFlight beta, never --submittable)
#   --app-id              App Store Connect app id (default 6791408425, cmux INTERNAL;
#                         env CMUX_MOBILE_ASC_APP_ID)
#   --bundle-id           the app's bundle id (default dev.cmux.app.internal; env
#                         CMUX_MOBILE_BUNDLE_ID); the extensions are <it>.notification-content
#                         and <it>.notification-service
#   --app-name            the App Store Connect record's name (default "cmux INTERNAL"; env
#                         CMUX_MOBILE_APP_NAME)
#   --what-to-test        with --upload: the build's en-US "What to Test" note
#   --from-archive        sign, check, validate (and with --upload, upload) an unsigned
#                         CmuxMobileApp.xcarchive made on a build host with --unsigned --no-asc;
#                         --ref must name the commit it was built from. Version and build
#                         number come from the archive and are checked against ASC.
#
# Environment:
#   CMUX_MOBILE_PROD_API_BASE   production Worker URL (default: project.yml)
#   CMUX_SENTRY_DSN             the iPhone Sentry project's DSN, stamped into Info.plist (CmuxSentryDSN); unset builds
#                       with Sentry off. Never committed (docs/OBSERVABILITY.md, "Sentry")
#   SENTRY_AUTH_TOKEN, SENTRY_ORG, SENTRY_PROJECT
#                       with sentry-cli on the PATH: upload the archive's dSYMs after an archive; skipped when unset
#   CMUX_MOBILE_PROFILE_PATH    use this .mobileprovision instead of downloading CMUX_MOBILE_PROFILE_NAME (CI)
#   CMUX_MOBILE_PROFILE_NAME    App Store profile for the bundle id (default
#                       "cmux Internal Distribution")
#   CMUX_MOBILE_CONTENT_EXTENSION_PROFILE_PATH, CMUX_MOBILE_CONTENT_EXTENSION_PROFILE_NAME
#                       the same for the notification content extension
#                       (<bundle id>.notification-content; default
#                       "cmux Internal Distribution Notification Content")
#   CMUX_MOBILE_SERVICE_EXTENSION_PROFILE_PATH, CMUX_MOBILE_SERVICE_EXTENSION_PROFILE_NAME
#                       the same for the notification service extension
#                       (<bundle id>.notification-service; default
#                       "cmux Internal Distribution Notification Service")
#   CMUX_MOBILE_SHARE_EXTENSION_PROFILE_PATH, CMUX_MOBILE_SHARE_EXTENSION_PROFILE_NAME
#                       the same for the Share extension (<bundle id>.share; default
#                       "<the app's profile name> Share"), read only when the built commit's
#                       project.yml ships it in this configuration (CMUX_MOBILE_SHARE_EXTENSION)
#   CMUX_MOBILE_SIGN_IDENTITY   SHA-1 of the distribution identity (default: the first one in
#                       the keychain that the profile authorizes)
#   CMUX_MOBILE_BUILDS_ROOT     output root (default ~/cmux-mobile-builds)
#   CMUX_MOBILE_SPM_CACHE       Swift package clones, kept between builds (default <root>/.cache/spm)
#   CMUX_MOBILE_COMPILATION_CACHE=1  Xcode's compilation cache for the archive: the managed fleet CAS on a
#                       fleet Mac (scripts/ci/fleet-compilation-cache.sh), else CMUX_MOBILE_COMPILATION_CACHE_DIR
#   CMUX_MOBILE_COMPILATION_CACHE_DIR  the local compilation cache, kept between builds (default
#                       <root>/.cache/compilation-cache; Xcode caps it at COMPILATION_CACHE_LIMIT_SIZE, 3 GiB)
#   CMUX_MOBILE_XCFRAMEWORK     use this CmuxMobileLinkFFI.xcframework instead of the cache or a build
#
#   CMUX_MOBILE_CI_ASC=1        CI only (.github/workflows/ios-internal-nightly.yml): App Store
#                       Connect credentials come from ASC_KEY_ID, ASC_ISSUER_ID and
#                       ASC_PRIVATE_KEY_PATH (the release environment's key) instead
#                       of the local asc profile; the app record is still checked.
#
# Credentials: locally, App Store Connect calls use only the shared profile
# "cmux-shared Team Key" (key RUML2V4CW7) via `asc --strict-auth`. altool needs
# the key as a file: it is copied from the asc keychain item into a private
# temp directory for the one call and removed on exit; it is never printed.
#
# Output: ~/cmux-mobile-builds/<UTC date>-<shortsha>-testflight/
#   CmuxMobileApp.xcarchive, CmuxMobileApp.ipa, ExportOptions.plist, MANIFEST.md, logs/
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

# --- Identity: cmux INTERNAL unless the caller names another record ---------
# Flags win over the environment; both are checked below against project.yml
# and the App Store Connect record before anything is built.
app_id=${CMUX_MOBILE_ASC_APP_ID:-6791408425}
app_name=${CMUX_MOBILE_APP_NAME:-cmux INTERNAL}
bundle_id=${CMUX_MOBILE_BUNDLE_ID:-dev.cmux.app.internal}
team=7WLXT3NR37
asc_profile="cmux-shared Team Key"
asc_key_id=RUML2V4CW7
asc_issuer=94d76068-119d-45cd-8700-86eb7a1a6235
profile_name=${CMUX_MOBILE_PROFILE_NAME:-cmux Internal Distribution}
# The notification extensions' profiles (verify/rich-push.md "Extensions and signing").
ext_profile_name=${CMUX_MOBILE_CONTENT_EXTENSION_PROFILE_NAME:-cmux Internal Distribution Notification Content}
svc_profile_name=${CMUX_MOBILE_SERVICE_EXTENSION_PROFILE_NAME:-cmux Internal Distribution Notification Service}
# The Share extension's (verify/share-extension.md).
share_profile_name=${CMUX_MOBILE_SHARE_EXTENSION_PROFILE_NAME:-$profile_name Share}
prod_stack_project=9790718f-14cd-4f7e-824d-eaf527a82b82
dev_stack_project=454ecd03-1db2-4050-845e-4ce5b0cd9895
config=TestFlight what_to_test=""
# CFBundleVersion: all digits (the UTC timestamp every lane but one stamps), or digits.digits: cmux's
# continuous TestFlight lane (.github/workflows/ios-cmux-testflight.yml) stamps <timestamp>.1 in its own
# version train. An all-digit build floors on every all-digit build of the record, so this lane's builds never
# block an App Store upload; a digits.digits build floors on its own train only (below, `latest build`).
build_number_re='^[0-9]+(\.[0-9]+)?$'

ref=HEAD marketing="" build_number="" internal_only=false submittable=0 allow_backend_down=0
unsigned=0 skip_validate=0 upload=0 no_asc=0 from_archive=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref) ref=$2; shift 2 ;;
    --marketing-version) marketing=$2; shift 2 ;;
    --build-number) build_number=$2; shift 2 ;;
    --internal-only) internal_only=true; shift ;;
    --submittable) submittable=1; shift ;;
    --allow-backend-down) allow_backend_down=1; shift ;;
    --allow-package-drift) shift ;;  # accepted for old callers: Packages/iOS live in feat-cmux-next (2026-11-11)
    --unsigned) unsigned=1; shift ;;
    --skip-validate) skip_validate=1; shift ;;
    --upload) upload=1; shift ;;
    --no-asc) no_asc=1; shift ;;
    --config) config=$2; shift 2 ;;
    --what-to-test) what_to_test=$2; shift 2 ;;
    --from-archive) from_archive=$2; shift 2 ;;
    --app-id) app_id=$2; shift 2 ;;
    --bundle-id) bundle_id=$2; shift 2 ;;
    --app-name) app_name=$2; shift 2 ;;
    -h|--help) sed -n '2,76p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ $upload == 1 && ( $allow_backend_down == 1 || $unsigned == 1 ) ]]; then
  echo "error: --upload cannot be combined with --allow-backend-down or --unsigned" >&2
  exit 2
fi
# `altool --upload-app` runs Apple's same validation and refuses an invalid IPA, so an internal
# upload may skip the separate --validate-app pass (41-64 s of the signer, runs 46232340084 and
# 46218004146, 2026-11-29). A build App Review may take still validates first.
if [[ $upload == 1 && $skip_validate == 1 && $internal_only != true ]]; then
  echo "error: --upload --skip-validate needs --internal-only (a submittable build validates first)" >&2
  exit 2
fi
# production: the production Worker (its address may be overridden with
# CMUX_MOBILE_PROD_API_BASE and is stamped into the build).
case "$config" in
  TestFlight|AppStore|Beta)
                     stack_project=$prod_stack_project cloud_api_base=https://cloud-api.cmux.dev
                     api_key=CMUX_MOBILE_PROD_API_BASE stack_env="" binary_mode=--shipping production=1 ;;
  TestFlightStaging) stack_project=$dev_stack_project cloud_api_base=https://cloud-api-staging.cmux.dev
                     api_key=CMUX_MOBILE_STAGING_API_BASE stack_env=development binary_mode=--staging-shipping production=0 ;;
  *) echo "error: --config must be TestFlight, TestFlightStaging, AppStore or Beta" >&2; exit 2 ;;
esac
[[ "$app_id" =~ ^[0-9]+$ ]] || { echo "error: app id '$app_id' is not an App Store Connect app id" >&2; exit 2; }
[[ "$bundle_id" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "error: bundle id '$bundle_id' is not a bundle id" >&2; exit 2; }
[[ -n "$app_name" ]] || { echo "error: --app-name is empty" >&2; exit 2; }
# An App Store build, or one made --submittable, must be able to reach App Review.
[[ $config == AppStore ]] && submittable=1
if [[ $submittable == 1 && $internal_only == true ]]; then
  echo "error: --internal-only would keep an App Store build out of App Review" >&2
  exit 2
fi
ext_bundle_id=$bundle_id.notification-content
svc_bundle_id=$bundle_id.notification-service
share_bundle_id=$bundle_id.share
share_group=group.$bundle_id
if [[ $no_asc == 1 && ( $unsigned == 0 || -z "$marketing" || -z "$build_number" || -n "$from_archive" ) ]]; then
  echo "error: --no-asc needs --unsigned, --marketing-version and --build-number, and no --from-archive" >&2
  exit 2
fi
if [[ -n "$from_archive" ]]; then
  [[ $unsigned == 0 ]] || { echo "error: --from-archive signs; it cannot be --unsigned" >&2; exit 2; }
  [[ -d "$from_archive/Products/Applications/CmuxMobileApp.app" ]] || { echo "error: $from_archive has no Products/Applications/CmuxMobileApp.app" >&2; exit 2; }
  [[ -z "$marketing$build_number" ]] || { echo "error: --from-archive takes the version and build number from the archive" >&2; exit 2; }
  from_archive=$(cd "$from_archive" && pwd)
  marketing=$(plutil -extract CFBundleShortVersionString raw "$from_archive/Products/Applications/CmuxMobileApp.app/Info.plist")
  build_number=$(plutil -extract CFBundleVersion raw "$from_archive/Products/Applications/CmuxMobileApp.app/Info.plist")
fi

ci_asc=${CMUX_MOBILE_CI_ASC:-0}
if [[ $ci_asc == 1 ]]; then
  [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" && -f "${ASC_PRIVATE_KEY_PATH:-}" ]] \
    || { echo "error: CMUX_MOBILE_CI_ASC=1 needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_PRIVATE_KEY_PATH" >&2; exit 2; }
  asc_key_id=$ASC_KEY_ID asc_issuer=$ASC_ISSUER_ID
  asc_cmd=(asc)
else
  asc_cmd=(asc --profile "$asc_profile" --strict-auth)
fi
# The asc command line; set-test-notes.sh runs it in a child process, where a function is not visible.
asc_() { "${asc_cmd[@]}" "$@"; }
log() { printf '\n==> %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }
json() { python3 -I -c "$1" 2>/dev/null; }  # reads one JSON document on stdin (asc may append warnings)
notes=()

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(git -C "$script_dir" rev-parse --show-toplevel)
sha=$(git -C "$repo" rev-parse --verify "$ref^{commit}")
short=${sha:0:10}
root=${CMUX_MOBILE_BUILDS_ROOT:-$HOME/cmux-mobile-builds}
name="$(date -u +%Y%m%d)-$short-testflight"
out="$root/$name"
work="$root/.work/$name"
cache="$root/.cache"
spm_cache=${CMUX_MOBILE_SPM_CACHE:-$cache/spm}
private=$(mktemp -d); chmod 700 "$private"
trap 'rm -rf "$private"' EXIT

# --- The configuration's identity in project.yml ------------------------------
project_yml=$(git -C "$repo" show "$sha:cmux-next-ios/project.yml") || die "$sha has no cmux-next-ios/project.yml"
# A value of the `settings: configs: <config>:` block of project.yml at $sha.
config_setting() {  # <key>
  awk -v c="    $config:" -v k="      $1:" '
    $0 == c { inside = 1; next }
    inside { match($0, /^ */); if (RLENGTH <= 4 && length($0) > RLENGTH) exit }
    inside && index($0, k) == 1 { sub(/^[^:]*:[ ]*/, ""); print; exit }' <<<"$project_yml"
}
grep -qx "  $config: release" <<<"$project_yml" || die "$sha has no $config configuration in cmux-next-ios/project.yml"
config_bundle_id=$(config_setting CMUX_MOBILE_APP_BUNDLE_ID)
[[ "$config_bundle_id" == "$bundle_id" ]] \
  || die "$config builds bundle '${config_bundle_id:-none}' (project.yml at $sha), not $bundle_id (--bundle-id)"
display_name=$(config_setting CMUX_MOBILE_DISPLAY_NAME)
[[ -n "$display_name" ]] || die "$config sets no CMUX_MOBILE_DISPLAY_NAME in project.yml at $sha"
# Whether $sha ships the Share extension in this configuration: its own value, else the base one, else NO
# (a commit older than the extension). The builder branch's copy of this script signs commits of either kind.
# >>> share extension (tests/test_ios_embedded_extensions.py runs this block)
share_extension=$(config_setting CMUX_MOBILE_SHARE_EXTENSION | tr -d '"')
[[ -n "$share_extension" ]] || share_extension=$(awk '/^    CMUX_MOBILE_SHARE_EXTENSION:/{gsub(/"/, ""); print $2; exit}' <<<"$project_yml")
[[ -n "$share_extension" ]] || share_extension=NO
signed_appexes=(CmuxMobileNotificationContent CmuxMobileNotificationService)
[[ "$share_extension" != YES ]] || signed_appexes+=(CmuxMobileShareExtension)
# <<< share extension

# --- App Store Connect: credentials and the exact app record ----------------
max_marketing="not checked (--no-asc)" max_build="not checked (--no-asc)" floor_kind="no App Store Connect check for"
if [[ $no_asc == 0 ]]; then
log "App Store Connect: profile, app record"
[[ $ci_asc == 1 ]] || asc_ auth status --validate --output json | json '
import json,sys
d=json.JSONDecoder().raw_decode(sys.stdin.read())[0]
ok=d.get("profile")=="cmux-shared Team Key" and any(
    c["name"]=="cmux-shared Team Key" and c["keyId"]=="RUML2V4CW7" and c.get("validation")=="works"
    for c in d["credentials"])
sys.exit(0 if ok else 1)' || die "asc profile \"$asc_profile\" is missing, invalid, or not key $asc_key_id"
record=$(asc_ apps view --id "$app_id" --output json | json '
import json,sys
a=json.JSONDecoder().raw_decode(sys.stdin.read())[0]["data"]["attributes"]
print(a["name"]+"|"+a["bundleId"])')
[[ "$record" == "$app_name|$bundle_id" ]] || die "app $app_id is \"$record\", expected \"$app_name|$bundle_id\""
echo "app $app_id = $app_name ($bundle_id), key $asc_key_id"

# --- Versions above everything already in the app record -------------------
# TestFlight lanes: at or above the highest pre-release version (TestFlight
# orders builds by it first). AppStore, and any --submittable build: above the last App Store version Apple
# approved, the only floor App Store Connect enforces; the record keeps
# pre-release trains (classic's 1.0.4, an earlier 1.2.0 upload) above the
# App Store version 1.0.0, and a build of a lower open train still uploads.
log "versions"
if [[ $submittable == 1 ]]; then
  floor_kind="the last approved App Store version of" floor_op=gt floor_fail="is not above"
  max_marketing=$(asc_ versions list --app "$app_id" --platform IOS --paginate --output json | json '
import json,sys
d=json.JSONDecoder().raw_decode(sys.stdin.read())[0].get("data") or []  # an empty list may come back as null
approved={"ACCEPTED","PENDING_APPLE_RELEASE","PENDING_DEVELOPER_RELEASE","PROCESSING_FOR_APP_STORE",
          "PROCESSING_FOR_DISTRIBUTION","READY_FOR_DISTRIBUTION","READY_FOR_SALE","PREORDER_READY_FOR_SALE",
          "REPLACED_WITH_NEW_VERSION","REMOVED_FROM_SALE","DEVELOPER_REMOVED_FROM_SALE"}
def state(a): return a.get("appVersionState") or a.get("appStoreState") or ""
v=[tuple(map(int,x["attributes"]["versionString"].split("."))) for x in d if state(x["attributes"]) in approved]
print(".".join(map(str,max(v))) if v else "0")') \
    || die "could not read $app_name's App Store versions from App Store Connect"
else
  floor_kind="the highest version in" floor_op=ge floor_fail="is below"
  max_marketing=$(asc_ testflight pre-release list --app "$app_id" --paginate --output json | json '
import json,sys
d=json.JSONDecoder().raw_decode(sys.stdin.read())[0].get("data") or []  # a record with no train: null
v=[tuple(map(int,x["attributes"]["version"].split("."))) for x in d]
print(".".join(map(str,max(v))) if v else "0")') \
    || die "could not read $app_name's TestFlight versions from App Store Connect"
fi
[[ -n "$marketing" ]] || marketing=$(config_setting MARKETING_VERSION)
[[ -n "$marketing" ]] || marketing=$(awk '/^    MARKETING_VERSION:/{print $2; exit}' <<<"$project_yml")
[[ "$marketing" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "marketing version '$marketing' is not X.Y.Z"
python3 -I -c 'import sys; op,a,b=sys.argv[1],*(tuple(map(int,x.split("."))) for x in sys.argv[2:]); sys.exit(0 if (a>b if op=="gt" else a>=b) else 1)' \
    "$floor_op" "$marketing" "$max_marketing" \
  || die "marketing version $marketing $floor_fail $max_marketing, $floor_kind $app_name"
[[ -n "$build_number" ]] || build_number=$(date -u +%Y%m%d%H%M%S)
[[ "$build_number" =~ $build_number_re ]] || die "build number '$build_number' must be digits (the INTERNAL lane uses UTC timestamps), or digits.digits (cmux's TestFlight lane)"
if [[ "$build_number" == *.* ]]; then
  # cmux's TestFlight lane: above every build of its own version train, the order App Store Connect keeps.
  # Another lane's upload to another train never refuses it: run 47481054744 stamped 20261205045428.1 for
  # 1.0.1, then App Review's 20261205045900 (1.0.0) landed before its upload and the record-wide floor refused it.
  build_scope="$app_name build of version $marketing"
  max_build=$(asc_ builds list --app "$app_id" --version "$marketing" --processing-state all --paginate --output json | json '
import json,re,sys
d=json.JSONDecoder().raw_decode(sys.stdin.read())[0].get("data") or []
v=[tuple(map(int,x["attributes"]["version"].split("."))) for x in d if re.fullmatch(r"[0-9]+(\.[0-9]+)*",x["attributes"]["version"])]
print(".".join(map(str,max(v))) if v else 0)') \
    || die "could not read the builds of $app_name $marketing from App Store Connect"
else
  build_scope="$app_name build"
  max_build=$(asc_ builds list --app "$app_id" --paginate --output json | json '
import json,sys
d=json.JSONDecoder().raw_decode(sys.stdin.read())[0].get("data") or []
v=[int(x["attributes"]["version"]) for x in d if x["attributes"]["version"].isdigit()]
print(max(v) if v else 0)') \
    || die "could not read $app_name's builds from App Store Connect"
fi
# Compared part by part, as TestFlight orders them: 20261205031500.1 is above 20261205031500.
python3 -I -c 'import sys; v=lambda s: tuple(map(int, s.split("."))); sys.exit(0 if v(sys.argv[1])>v(sys.argv[2]) else 1)' "$build_number" "$max_build" \
  || die "build number $build_number is not above $max_build, the latest $build_scope"
echo "version $marketing ($build_number); floor $max_marketing ($floor_kind $app_name), latest build $max_build"
else
  log "App Store Connect: skipped (--no-asc)"
  [[ "$marketing" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "marketing version '$marketing' is not X.Y.Z"
  [[ "$build_number" =~ $build_number_re ]] || die "build number '$build_number' must be digits or digits.digits"
  notes+=("Built with --no-asc: version and build number were not checked against App Store Connect here; --from-archive checks them before upload.")
fi

# --- Backend (production, or staging for TestFlightStaging) ----------------
api_base=$(git -C "$repo" show "$sha:cmux-next-ios/project.yml" | awk -v k="    $api_key:" 'index($0,k)==1{print $2; exit}' | sed 's#\$()##')
[[ $production == 0 || -z "${CMUX_MOBILE_PROD_API_BASE:-}" ]] || api_base=$CMUX_MOBILE_PROD_API_BASE
[[ -n "$api_base" ]] || die "$sha has no $api_key in project.yml"
log "$config Worker $api_base"
health=$(curl -fsS -m 15 "$api_base/v1/health" 2>/dev/null || true)
if echo "$health" | python3 -I -c '
import json,sys
d=json.load(sys.stdin)
p=d.get("stackProjects") or []
ok=p==[sys.argv[1]] if sys.argv[2]=="1" else sys.argv[1] in p
sys.exit(0 if d.get("ok") and ok else 1)' "$stack_project" "$production" 2>/dev/null; then
  echo "live: $health"
elif [[ $allow_backend_down == 1 ]]; then
  echo "WARNING: $api_base/v1/health is not a live production Worker (${health:-no response}); continuing (--allow-backend-down)" >&2
  notes+=("The production Worker \`$api_base\` was not live at build time (\`/v1/health\`: ${health:-no response}). Do not distribute this build.")
else
  die "$api_base/v1/health is not a live $config Worker for Stack project $stack_project (got: ${health:-no response})."
fi
cloud_health=$(curl -fsS -m 15 "$cloud_api_base/v1/health" 2>/dev/null || true)
if [[ "$cloud_health" == *'"ok":true'* ]]; then
  echo "Cloud service $cloud_api_base live: $cloud_health"
else
  [[ $allow_backend_down == 1 ]] || die "Cloud service $cloud_api_base/v1/health is not live (got: ${cloud_health:-no response})"
fi

# --- Signing material -------------------------------------------------------
profile_path="" profile_uuid="" identity="" ext_profile_path="" ext_profile_uuid="" svc_profile_path="" svc_profile_uuid="" share_profile_path="" share_profile_uuid=""
associated_domains=NO
if [[ $unsigned == 0 ]]; then
  log "signing: profile \"$profile_name\", distribution identity"
  # fetch_profile <bundle id> <profile name> <CI file or ""> <out base>: the
  # ACTIVE App Store profile, checked and installed; prints its UUID.
  fetch_profile() {
    local bid=$1 name=$2 file=$3 dest=$4 pid uuid expiry d
    if [[ -n "$file" ]]; then
      # CI: the release environment's copy of the profile (the one that lists
      # CI's distribution certificate), not App Store Connect's current version.
      [[ -f "$file" ]] || die "$file is not a file"
      cp "$file" "$dest.mobileprovision"
      pid="file"
    else
      pid=$(asc_ bundle-ids list --paginate --output json | BID="$bid" json '
import json,os,sys
d=json.JSONDecoder().raw_decode(sys.stdin.read())[0]
print(next(b["id"] for b in d["data"] if b["attributes"]["identifier"]==os.environ["BID"]))' \
        | { read -r id; asc_ bundle-ids profiles list --id "$id" --output json; } | CMUX_MOBILE_PROFILE_NAME="$name" json '
import json,os,sys
d=json.JSONDecoder().raw_decode(sys.stdin.read())[0]
p=[p for p in d["data"] if p["attributes"]["name"]==os.environ["CMUX_MOBILE_PROFILE_NAME"]
   and p["attributes"]["profileType"]=="IOS_APP_STORE" and p["attributes"]["profileState"]=="ACTIVE"]
print(p[0]["id"] if p else "")')
      [[ -n "$pid" ]] || die "no ACTIVE IOS_APP_STORE profile \"$name\" for $bid"
      asc_ profiles download --id "$pid" --output "$dest.mobileprovision" >/dev/null
    fi
    security cms -D -i "$dest.mobileprovision" > "$dest.plist"
    uuid=$(plutil -extract UUID raw "$dest.plist")
    expiry=$(plutil -extract ExpirationDate raw "$dest.plist")
    [[ "$(date -u +%Y-%m-%dT%H:%M:%SZ)" < "$expiry" ]] || die "profile $uuid expired $expiry"
    [[ "$(plutil -extract Entitlements.application-identifier raw "$dest.plist")" == "$team.$bid" ]] \
      || die "profile $pid is not for $team.$bid"
    # Xcode 16+ reads profiles from UserData; older tools from MobileDevice.
    for d in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" "$HOME/Library/MobileDevice/Provisioning Profiles"; do
      mkdir -p "$d"; cp "$dest.mobileprovision" "$d/$uuid.mobileprovision"
    done
    echo "$uuid"
  }
  profile_uuid=$(fetch_profile "$bundle_id" "$profile_name" "${CMUX_MOBILE_PROFILE_PATH:-}" "$private/profile")
  ext_profile_uuid=$(fetch_profile "$ext_bundle_id" "$ext_profile_name" "${CMUX_MOBILE_CONTENT_EXTENSION_PROFILE_PATH:-}" "$private/ext-profile")
  profile_path="$private/profile.mobileprovision"
  ext_profile_path="$private/ext-profile.mobileprovision"
  svc_profile_uuid=$(fetch_profile "$svc_bundle_id" "$svc_profile_name" "${CMUX_MOBILE_SERVICE_EXTENSION_PROFILE_PATH:-}" "$private/svc-profile")
  svc_profile_path="$private/svc-profile.mobileprovision"
  if [[ "$share_extension" == YES ]]; then
    share_profile_uuid=$(fetch_profile "$share_bundle_id" "$share_profile_name" "${CMUX_MOBILE_SHARE_EXTENSION_PROFILE_PATH:-}" "$private/share-profile")
    share_profile_path="$private/share-profile.mobileprovision"
    # Without the App Group in both profiles the extension could not hand anything to the app.
    for p in profile share-profile; do
      python3 -I -c '
import plistlib,sys
sys.exit(0 if sys.argv[2] in plistlib.load(open(sys.argv[1],"rb"))["Entitlements"].get("com.apple.security.application-groups",[]) else 1)' \
        "$private/$p.plist" "$share_group" \
        || die "the $p for $bundle_id lacks the App Group $share_group: assign it to $bundle_id and $share_bundle_id, then regenerate their profiles (verify/share-extension.md)"
    done
  fi
  # One identity signs both: the extension's profile must allow it too.
  ext_authorized=$(python3 -I -c '
import plistlib,hashlib,sys
p=plistlib.load(open(sys.argv[1],"rb"))
print("\n".join(hashlib.sha1(c).hexdigest().upper() for c in p["DeveloperCertificates"]))' "$private/ext-profile.plist")
  svc_authorized=$(python3 -I -c '
import plistlib,hashlib,sys
p=plistlib.load(open(sys.argv[1],"rb"))
print("\n".join(hashlib.sha1(c).hexdigest().upper() for c in p["DeveloperCertificates"]))' "$private/svc-profile.plist")
  share_authorized=""
  [[ "$share_extension" != YES ]] || share_authorized=$(python3 -I -c '
import plistlib,hashlib,sys
p=plistlib.load(open(sys.argv[1],"rb"))
print("\n".join(hashlib.sha1(c).hexdigest().upper() for c in p["DeveloperCertificates"]))' "$private/share-profile.plist")
  keychain_ids=$(security find-identity -v -p codesigning | awk '/[0-9A-F]{40}/{print $2}')
  authorized=$(python3 -I -c '
import plistlib,hashlib,sys
p=plistlib.load(open(sys.argv[1],"rb"))
print("\n".join(hashlib.sha1(c).hexdigest().upper() for c in p["DeveloperCertificates"]))' "$private/profile.plist")
  if [[ -n "${CMUX_MOBILE_SIGN_IDENTITY:-}" ]]; then
    identity=$CMUX_MOBILE_SIGN_IDENTITY
  else
    identity=$(grep -Fx -f <(echo "$authorized") <<<"$keychain_ids" | head -1 || true)
  fi
  if [[ -z "$identity" ]] || ! grep -qx "$identity" <<<"$keychain_ids" || ! grep -qx "$identity" <<<"$authorized"; then
    die "no distribution identity in this keychain that \"$profile_name\" authorizes. The profile allows these certificate SHA-1s:
$(sed 's/^/  /' <<<"$authorized")
Import one of their .p12 files into the login keychain (see verify/testflight-readiness.md), or rerun with --unsigned for an unsigned archive."
  fi
  grep -qx "$identity" <<<"$ext_authorized" || die "\"$ext_profile_name\" does not authorize identity $identity (the app's); regenerate it with the same certificates as \"$profile_name\""
  grep -qx "$identity" <<<"$svc_authorized" || die "\"$svc_profile_name\" does not authorize identity $identity (the app's); regenerate it with the same certificates as \"$profile_name\""
  [[ "$share_extension" != YES ]] || grep -qx "$identity" <<<"$share_authorized" \
    || die "\"$share_profile_name\" does not authorize identity $identity (the app's); regenerate it with the same certificates as \"$profile_name\""
  echo "profile $profile_uuid, extension profiles $ext_profile_uuid $svc_profile_uuid${share_profile_uuid:+ $share_profile_uuid}, identity $identity"
  # Entitlements beyond the base set, decided by the app's profile (a key the
  # profile lacks fails signing or the upload). Time Sensitive notifications
  # are required: the TestFlight entitlements files carry the key, asks are
  # sent time-sensitive, and both App IDs have the capability. cmux's
  # universal links (the list in App/CmuxMobileApp-TestFlight-Links.entitlements)
  # are signed in only when the profile carries Associated Domains: the build
  # then gets CMUX_MOBILE_ASSOCIATED_DOMAINS=YES (project.yml), and
  # check_entitlements and the --from-archive signing expect exactly this set.
  read -r profile_time_sensitive profile_associated_domains < <(python3 -I -c '
import plistlib,sys
have=plistlib.load(open(sys.argv[1],"rb")).get("Entitlements",{})
print(int("com.apple.developer.usernotifications.time-sensitive" in have), int("com.apple.developer.associated-domains" in have))' \
    "$private/profile.plist") || die "could not read the capabilities of \"$profile_name\""
  [[ "$profile_time_sensitive" == 1 ]] || die "\"$profile_name\" lacks Time Sensitive notifications. Turn on USERNOTIFICATIONS_TIMESENSITIVE for $bundle_id (scripts/asc_ensure_signing.py does it for the App Store profile) and regenerate the profile."
  if [[ "$profile_associated_domains" == 1 ]]; then
    associated_domains=YES
    echo "ok: profile carries Associated Domains; signing in cmux's universal links"
  else
    echo "::warning::\"$profile_name\" lacks Associated Domains: https cmux links open Safari, not this build. Turn on ASSOCIATED_DOMAINS for $bundle_id and regenerate the profile (verify/deep-links.md)." >&2
    notes+=("Signed without universal links: \"$profile_name\" lacks the Associated Domains capability.")
  fi
  python3 -I - "$script_dir/../App/CmuxMobileApp-TestFlight-Links.entitlements" "$associated_domains" \
      "$private/optional-ent.plist" "$share_extension" "$share_group" <<'PY' || die "could not write the optional entitlements"
import plistlib,sys
out={"com.apple.developer.usernotifications.time-sensitive":True}
if sys.argv[2]=="YES":
    out["com.apple.developer.associated-domains"]=plistlib.load(open(sys.argv[1],"rb"))["com.apple.developer.associated-domains"]
if sys.argv[4]=="YES":  # the group the Share extension hands shares to the app through
    out["com.apple.security.application-groups"]=[sys.argv[5]]
plistlib.dump(out,open(sys.argv[3],"wb"))
PY
fi

if [[ -n "$from_archive" ]]; then
  built_from=$(plutil -extract CmuxMobileSourceCommit raw "$from_archive/Products/Applications/CmuxMobileApp.app/Info.plist" 2>/dev/null || true)
  [[ "$built_from" == "$sha" ]] || die "$from_archive was built from '${built_from:-unknown}', not $sha (--ref)"
  case "$from_archive/" in
    "$out/"*|"$work/"*) ditto "$from_archive" "$private/CmuxMobileApp.xcarchive"; from_archive="$private/CmuxMobileApp.xcarchive" ;;
  esac
fi
rm -rf "$out" "$work"
mkdir -p "$out/logs" "$work/src" "$cache"
if [[ -n "$from_archive" ]]; then
  log "cmux-next-ios $config: sign the archive $from_archive ($sha) -> $out"
  archive=$from_archive
  # The Sentry DSN reaches the app here, on the signer, before it signs: the archive job builds a dispatched sha's
  # code on a shared Mac and holds no secret (tests/test_supplychain_security.py), so it builds with CmuxSentryDSN
  # empty and the signer, which holds the release environment, stamps the DSN into the unsigned bundle.
  if [[ -n ${CMUX_SENTRY_DSN:-} ]]; then
    plutil -replace CmuxSentryDSN -string "$CMUX_SENTRY_DSN" "$archive/Products/Applications/CmuxMobileApp.app/Info.plist"
    log "sentry DSN: stamped into the signed app's Info.plist"
  fi
else
log "cmux-next-ios $config archive $sha -> $out"

# --- Source (the commit only) ----------------------------------------------
# A Swift package plugin's repo inputs (Plugins/*/*.swift `repo.appending`) belong here too:
# #43444's device-glyph generator reads scripts/ and webviews/ files, and every INTERNAL archive
# failed on them (run 46235967832). tests/test_ios_archive_inputs.py checks this list and ARCHIVE_PATHS.
paths=(cmux-next-ios Packages vendor/stack-auth-swift-sdk-prerelease AppIcon.icon
       cmux-tui schemas backend/catalog backend/packages plans/cmux-next skills mux samples
       scripts/cmux-next/gen-device-glyph-swift.py webviews/src/ui/deviceGlyphKinds.json)
if [[ ${CMUX_INTERNAL_SPARSE_ARCHIVE:-0} == 1 ]]; then
  # git archive can prefetch excluded blobs in a partial clone. Materialize
  # the tracked build inputs from this commit, even if the worktree is dirty.
  (
    export GIT_INDEX_FILE="$private/source.index"
    git -C "$repo" -c core.sparseCheckout=false read-tree "$sha"
    git -C "$repo" ls-files --error-unmatch -z -- "${paths[@]}" ':(exclude)cmux-next-ios/verify' |
      git -C "$repo" checkout-index --prefix="$work/src/" -z --stdin
  )
else
  git -C "$repo" archive --format=tar "$sha" "${paths[@]}" | tar -x -C "$work/src"
fi

# --- CmuxMobileLinkFFI.xcframework (gitignored; same cache key as demo-build.sh) ------
key=$(printf '%s\n' "$(git -C "$repo" rev-parse "$sha:cmux-next-ios/rust")" \
  "$(git -C "$repo" rev-parse "$sha:cmux-tui/crates/cmux-wg")" \
  "$(git -C "$repo" rev-parse "$sha:cmux-tui/crates/cmux-transport")" \
  "$(git -C "$repo" rev-parse "$sha:cmux-tui/vendor/smoltcp")" | shasum | cut -c1-16)
xcf_dest="$work/src/cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework"
mkdir -p "$(dirname "$xcf_dest")"
# The R2 seed (2026-11-29, Leo: "and faster testflight publishes?"). Every INTERNAL archive on a runner without
# this cache built the xcframework cold, 255 s of the archive job (run 46206375568), though
# ios-link-ffi-cache-seed.yml had already put the build of the same inputs in R2: every feat-cmux-next push seeds
# cmux-next-ios-link-ffi-xcf-fleet-v1-<scripts/ci/ios_link_ffi_key.py>, the git object ids of every input
# build-xcframework.sh reads, the checked-in Swift bindings among them, computed here at $sha. Only that workflow's
# r2 job writes there (feat-cmux-next pushes, the next-cache-writer environment); the read is the public URL. A
# missing object, a slow download (past 150 s) or any failure builds as before. CMUX_MOBILE_FFI_SEED=0 skips it.
#
# The seed is often still in flight when the archive asks (2026-11-29, Leo: "why dwould testflight each one take an
# hour anyways?"): run 46234731244 built 2e3a1ec4, whose FFI inputs changed at 06:40:19Z; it asked R2 at 06:45:46Z
# (404) and built for 6 min, and that key is in R2 now. A seed that builds takes 5-20 min (p90 291 s, max 1198 s over
# 54 runs). So a miss starts the build and keeps asking R2 (a HEAD every CMUX_MOBILE_FFI_SEED_POLL s, default 20)
# while it runs: a seed that lands first replaces the build, which is stopped. Never slower than building.
#
# A hit, seeded or built, is also kept by its exact key in CMUX_MOBILE_FFI_KEPT (default
# ~/Library/Caches/cmux-mobile-ffi, outside the builds root, which is $RUNNER_TEMP on hosted fallback and so gone
# every job), the newest CMUX_MOBILE_FFI_KEPT_N (default 6) entries: the next archive of the same inputs on this
# host copies it.
ffi_kept=${CMUX_MOBILE_FFI_KEPT:-$HOME/Library/Caches/cmux-mobile-ffi}
ffi_key() {  # sets $narrow (32 hex) or "" when the key script cannot run at $sha
  local py=python3
  narrow=""
  # ios_link_ffi_key.py needs tomllib (3.11+); a Mac's python3 may be the system 3.9 beside Homebrew's.
  python3 -I -c 'import tomllib' 2>/dev/null || py=/opt/homebrew/bin/python3
  # The key script as of $sha (scripts/ is not in the archived source).
  git -C "$repo" show "$sha:scripts/ci/ios_link_ffi_key.py" >"$private/ios_link_ffi_key.py" 2>/dev/null || return 0
  narrow=$(cd "$repo" && "$py" -I "$private/ios_link_ffi_key.py" --ref "$sha" 2>/dev/null) || narrow=""
  [[ $narrow =~ ^[0-9a-f]{32}$ ]] || narrow=""
}
ffi_key
seed_url="${CMUX_MOBILE_FFI_SEED_URL:-https://ci-cache-next.cmux.com/v1/any/objects}/cmux-next-ios-link-ffi-xcf-fleet-v1-$narrow.tar.zst"
seed_on() { [[ ${CMUX_MOBILE_FFI_SEED:-1} != 0 && -n $narrow ]] && command -v zstd >/dev/null 2>&1; }
seed_ffi() {  # <dest> [quiet]: download and unpack the seed into <dest>; 1 on any miss
  local dest=$1 quiet=${2:-} tmp started=$SECONDS
  seed_on || { [[ -n $quiet ]] || log "xcframework: no R2 seed (off, no key, or no zstd)"; return 1; }
  tmp=$(mktemp -d "$private/ffi-seed.XXXXXX")
  if curl --fail --silent --show-error --location --max-time 150 -o "$tmp/seed.tar.zst" "$seed_url" 2>"$tmp/curl.err" &&
      mkdir "$tmp/xcf" && zstd -q -dc "$tmp/seed.tar.zst" | tar -xf - -C "$tmp/xcf" &&
      [[ -f "$tmp/xcf/Info.plist" ]] &&
      [[ -z $(find "$tmp/xcf" ! -type f ! -type d -print -quit) ]]; then
    rm -rf "$dest"
    mv "$tmp/xcf" "$dest"
    rm -rf "$tmp"
    log "xcframework: R2 seed hit $narrow in $((SECONDS - started)) s"
    notes+=("CmuxMobileLinkFFI.xcframework came from the R2 seed $narrow (ios-link-ffi-cache-seed.yml's build of the same inputs).")
    return 0
  fi
  [[ -n $quiet ]] || log "xcframework: no R2 seed $narrow ($(head -c 200 "$tmp/curl.err" 2>/dev/null)); building, and asking R2 again while it builds"
  rm -rf "$tmp"
  return 1
}
keep_ffi() {  # store $xcf_dest under both keys; prune the kept dir to its newest N
  rm -rf "$cache/xcframework/$key"; mkdir -p "$cache/xcframework/$key"
  cp -R "$xcf_dest" "$cache/xcframework/$key/"
  [[ -n $narrow ]] || return 0
  mkdir -p "$ffi_kept" 2>/dev/null || return 0
  local part="$ffi_kept/.$narrow.$$"
  rm -rf "$part"; mkdir -p "$part" && cp -R "$xcf_dest" "$part/" && rm -rf "$ffi_kept/$narrow" && mv "$part" "$ffi_kept/$narrow" ||
    { rm -rf "$part"; return 0; }
  touch "$ffi_kept/$narrow"
  # shellcheck disable=SC2012  # names are 32 hex
  ls -1t "$ffi_kept" | grep -E '^[0-9a-f]{32}$' | tail -n "+$(( ${CMUX_MOBILE_FFI_KEPT_N:-6} + 1 ))" |
    while read -r old; do rm -rf "${ffi_kept:?}/$old"; done
}
if [[ -n "${CMUX_MOBILE_XCFRAMEWORK:-}" ]]; then
  cp -R "$CMUX_MOBILE_XCFRAMEWORK" "$xcf_dest"
  notes+=("CmuxMobileLinkFFI.xcframework came from CMUX_MOBILE_XCFRAMEWORK, not built from this SHA.")
elif [[ -n $narrow && -f "$ffi_kept/$narrow/CmuxMobileLinkFFI.xcframework/Info.plist" ]]; then
  log "xcframework: kept on this host $narrow"
  rm -rf "$xcf_dest"; cp -R "$ffi_kept/$narrow/CmuxMobileLinkFFI.xcframework" "$xcf_dest"
  touch "$ffi_kept/$narrow"
elif [[ -d "$cache/xcframework/$key/CmuxMobileLinkFFI.xcframework" ]]; then
  echo "xcframework: cache hit $key"
  cp -R "$cache/xcframework/$key/CmuxMobileLinkFFI.xcframework" "$xcf_dest"
elif seed_ffi "$xcf_dest"; then
  keep_ffi
else
  log "xcframework: building (key $key)"
  mkdir -p "$cache/cmux-mobile-rust-target"
  ln -s "$cache/cmux-mobile-rust-target" "$work/src/cmux-next-ios/rust/target"
  # Bounded. A cold build takes 4.6 min on a 6-vCPU Blacksmith Mac (run 45871646299), but on fleet Macs the
  # step before "xcodebuild archive" ran 65-70 min (runs 45752138226, 45760129544) and run 45875722526 sat
  # 70+ min, holding every later INTERNAL dispatch behind the builder's one-run concurrency group until the
  # job's 90 min limit. Past the bound the build is stopped and its log tail printed, so a slow Mac fails in
  # minutes and says where it stalled. The build runs in its own process group so cargo dies with it.
  xcf_minutes=${CMUX_MOBILE_XCFRAMEWORK_MINUTES:-20}
  set -m
  JOBS=${JOBS:-8} bash "$work/src/cmux-next-ios/rust/scripts/build-xcframework.sh" > "$out/logs/xcframework.log" 2>&1 &
  xcf_pid=$!
  set +m
  xcf_start=$SECONDS
  seed_poll=${CMUX_MOBILE_FFI_SEED_POLL:-20}
  seed_asked=$SECONDS
  seeded=""
  while kill -0 "$xcf_pid" 2>/dev/null; do
    if (( SECONDS - xcf_start > xcf_minutes * 60 )); then
      kill -TERM -- "-$xcf_pid" 2>/dev/null || true
      sleep 5
      kill -KILL -- "-$xcf_pid" 2>/dev/null || true
      wait "$xcf_pid" 2>/dev/null || true
      tail -40 "$out/logs/xcframework.log"
      die "xcframework build passed its ${xcf_minutes} min bound on $(hostname -s) (a cold build takes about 5 min; CMUX_MOBILE_XCFRAMEWORK_MINUTES raises it)"
    fi
    if seed_on && (( seed_poll > 0 && SECONDS - seed_asked >= seed_poll )); then
      seed_asked=$SECONDS
      if curl --fail --silent --head --location --max-time 10 -o /dev/null "$seed_url" 2>/dev/null &&
          seed_ffi "$private/seeded.xcframework" quiet; then
        kill -TERM -- "-$xcf_pid" 2>/dev/null || true
        sleep 2
        kill -KILL -- "-$xcf_pid" 2>/dev/null || true
        wait "$xcf_pid" 2>/dev/null || true
        rm -rf "$xcf_dest"; mv "$private/seeded.xcframework" "$xcf_dest"
        # A stopped build may leave its patched Cargo.lock or a half-copied generated Swift file: the commit's own.
        bash "$work/src/cmux-next-ios/rust/scripts/restore-ios-patch-lock.sh" >/dev/null 2>&1 || true
        ffi_swift=cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift
        git -C "$repo" show "$sha:$ffi_swift" >"$work/src/$ffi_swift" ||
          die "could not restore $ffi_swift at $short after stopping the xcframework build"
        log "xcframework: the R2 seed landed $((SECONDS - xcf_start)) s into the build; stopped the build"
        seeded=1
        break
      fi
    fi
    sleep 5
  done
  [[ -n $seeded ]] || wait "$xcf_pid" || { tail -30 "$out/logs/xcframework.log"; exit 1; }
  keep_ffi
fi

# --- Archive ----------------------------------------------------------------
cd "$work/src/cmux-next-ios"
xcodegen generate -q
grep -q "^  $config: release" project.yml || die "$sha has no $config configuration"
archive="$out/CmuxMobileApp.xcarchive"
args=(-project CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration "$config"
      -destination 'generic/platform=iOS' -archivePath "$archive"
      -derivedDataPath "$work/dd" -clonedSourcePackagesDirPath "$spm_cache"
      MARKETING_VERSION="$marketing" CURRENT_PROJECT_VERSION="$build_number"
      CMUX_MOBILE_SOURCE_COMMIT="$sha")
[[ $production == 0 ]] || args+=(CMUX_MOBILE_PROD_API_BASE="$api_base")
# The iPhone Sentry project's DSN (Info.plist CmuxSentryDSN), from the environment: the repository holds none, and a
# build given none links Sentry but never starts it (docs/OBSERVABILITY.md, "Sentry").
[[ -z ${CMUX_SENTRY_DSN:-} ]] || args+=(CMUX_SENTRY_DSN="$CMUX_SENTRY_DSN")
if [[ $unsigned == 1 ]]; then
  args+=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=$team)
else
  # Per target (project.yml): a global PROVISIONING_PROFILE_SPECIFIER would
  # give the extension the app's profile.
  args+=(CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=$team CODE_SIGN_IDENTITY="$identity"
         CMUX_MOBILE_APP_PROFILE="$profile_uuid" CMUX_MOBILE_CONTENT_EXTENSION_PROFILE="$ext_profile_uuid"
         CMUX_MOBILE_SERVICE_EXTENSION_PROFILE="$svc_profile_uuid"
         CMUX_MOBILE_ASSOCIATED_DOMAINS="$associated_domains")
  # This route signs with project.yml's entitlements files, whose App Group choice also covers the
  # notification content extension; --from-archive signs each bundle with exactly its own set.
  [[ "$share_extension" != YES ]] || die "$config ships the Share extension: archive with --unsigned, then sign with --from-archive"
fi
# Swift packages: resolve on their own, with bounded backoff, then archive with
# no package fetch. On 11-26 GitHub answered a fleet Mac's clones of
# apple/swift-asn1 and swift-crypto with 403 (runs 45733165601, 45752138226),
# so the archive failed after its 65 min xcframework build. A 403 or 429 there
# refuses the machine's address for a while; it says nothing about the commit.
# The clones stay in $spm_cache between builds (the INTERNAL builder points a fleet Mac's at a
# directory under its home, not the job's temp), so a build whose pins are already cloned
# resolves from them with no GitHub fetch (-skipPackageUpdates). A pin the clones lack fails
# that read and the bounded network resolve below runs. Every git transfer SwiftPM starts aborts
# after 60 s under 1 KiB/s instead of hanging on a reset stream (curl 92, early EOF).
mkdir -p "$spm_cache"
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=http.lowSpeedLimit GIT_CONFIG_VALUE_0=1024 \
  GIT_CONFIG_KEY_1=http.lowSpeedTime GIT_CONFIG_VALUE_1=60
log "swift packages: resolve ($spm_cache)"
resolve_waits=(0 60 180 300)
kept_resolved=0
if [[ -d "$spm_cache/repositories" ]] && [[ -n "$(ls -A "$spm_cache/repositories" 2>/dev/null)" ]] \
   && xcodebuild -resolvePackageDependencies -project CmuxMobileApp.xcodeproj -scheme CmuxMobileApp \
        -clonedSourcePackagesDirPath "$spm_cache" -skipPackageUpdates > "$out/logs/resolve.log" 2>&1; then
  echo "swift packages: resolved from the kept clones, no fetch"
  kept_resolved=1
fi
for i in "${!resolve_waits[@]}"; do
  [[ $kept_resolved == 0 ]] || break
  [[ ${resolve_waits[$i]} == 0 ]] || { echo "swift packages: GitHub refused the fetch; trying again in ${resolve_waits[$i]} s"; sleep "${resolve_waits[$i]}"; }
  if xcodebuild -resolvePackageDependencies -project CmuxMobileApp.xcodeproj -scheme CmuxMobileApp \
       -clonedSourcePackagesDirPath "$spm_cache" > "$out/logs/resolve.log" 2>&1; then
    break
  fi
  # A dead loopback git proxy (a fleet Mac's 127.0.0.1:18434, http.https://github.com/.proxy in its global
  # git config) refuses every SwiftPM clone at once: run 46063492254 (2026-11-27) failed here with "Failed to
  # connect to 127.0.0.1 port 18434" after its xcframework build. The job's git shim goes direct for its own
  # calls, but SwiftPM's clones read the global config. Every later try goes direct, with no wait
  # (hq docs/handbook/proxy-accepts-connect-never-answers.md).
  if [[ ${resolve_direct:-0} == 0 ]] && grep -Eq "Failed to connect to (127\.0\.0\.1|localhost)|Proxy CONNECT|CONNECT tunnel failed|Received HTTP code [0-9]+ from proxy" "$out/logs/resolve.log"; then
    echo "swift packages: the git proxy is down; resolving direct"
    resolve_direct=1
    export GIT_CONFIG_COUNT=4 GIT_CONFIG_KEY_2=http.proxy GIT_CONFIG_VALUE_2= \
      GIT_CONFIG_KEY_3=http.https://github.com/.proxy GIT_CONFIG_VALUE_3=
    unset HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy
    if xcodebuild -resolvePackageDependencies -project CmuxMobileApp.xcodeproj -scheme CmuxMobileApp \
         -clonedSourcePackagesDirPath "$spm_cache" > "$out/logs/resolve.log" 2>&1; then
      break
    fi
  fi
  if ! grep -Eq "returned error: (403|429|5[0-9][0-9])|badResponseStatusCode\((403|429|5[0-9][0-9])\)|Could not resolve host|Connection (reset|refused|timed out)|Failed to connect|early EOF|RPC failed|Operation too slow|curl 92" "$out/logs/resolve.log" \
     || (( i == ${#resolve_waits[@]} - 1 )); then
    grep -E "error:|fatal:" "$out/logs/resolve.log" | sort -u | head -20
    die "swift package resolve failed (logs/resolve.log)"
  fi
done
args+=(-disableAutomaticPackageResolution)
# Xcode's compilation cache (2026-11-29, Leo: "speaking of. can we do faster iphone builds?"). Every INTERNAL
# archive compiled every module cold: DerivedData lives in this build's own $work, and on a fleet Mac the whole root
# is the job's temp. The compile was ~150 s of a ~12 min build (28 runs, 11-28 to 11-29). CMUX_MOBILE_COMPILATION_CACHE=1
# turns the cache on: content-addressed, so a hit is the output of the same inputs, never a stale incremental state.
# On a fleet Mac scripts/ci/fleet-compilation-cache.sh hands out the managed fleet CAS (the macOS nightly's Release
# build reads the same one), with prefix mapping so another checkout root still hits; elsewhere the cache is
# CMUX_MOBILE_COMPILATION_CACHE_DIR (INTERNAL keeps it under ~/Library/Caches, since its root is the job's temp).
# A build that fails on the fleet cache runs once more on the local one
# (lib/fleet-cache-fallback.sh, the nightly's rule).
fleet_cache_lib="$repo/scripts/ci/lib/fleet-cache-fallback.sh"
local_compilation_cache=${CMUX_MOBILE_COMPILATION_CACHE_DIR:-$cache/compilation-cache}
compilation_cache=0
if [[ ${CMUX_MOBILE_COMPILATION_CACHE:-0} == 1 && -f "$fleet_cache_lib" && -f "$repo/scripts/ci/fleet-compilation-cache.sh" ]]; then
  compilation_cache=1
  # shellcheck disable=SC1091
  source "$fleet_cache_lib"
fi
archive_build() {
  local settings=() setting
  if [[ $compilation_cache == 1 ]]; then
    settings=(COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_LIMIT_SIZE=3221225472)
    # DerivedData's own root ($work/dd, the archive's -derivedDataPath) maps too, so a hit holds across builds.
    while IFS= read -r setting; do settings+=("$setting"); done < <(
      CMUX_FLEET_CAS_DERIVED_DATA="$work/dd" bash "$repo/scripts/ci/fleet-compilation-cache.sh")
    [[ " ${settings[*]} " == *" COMPILATION_CACHE_CAS_PATH="* ]] || settings+=(COMPILATION_CACHE_CAS_PATH="$local_compilation_cache")
  fi
  xcodebuild archive "${args[@]}" ${settings[@]+"${settings[@]}"}
}
# Bounded, like the xcframework build above (2026-12-01, Leo: "TestFlight should be 8 minutes if it isn't it means
# our optimizations haven't landed"). "xcodebuild archive" takes 3-6 min, but in run 46581962749 it sat 35 min on
# a fleet Mac with no output until the step's 40 min limit, and the builder's one-run concurrency group held the next
# dispatch (46585916372) 13.3 min before any of its jobs started. Past the bound the archive is stopped (its own
# process group, so xcodebuild's compilers die with it) and fails with status 124: on the fleet cache that is a
# failure lib/fleet-cache-fallback.sh retries once on the local cache, so a hung fleet CAS still ships.
archive_minutes=${CMUX_MOBILE_ARCHIVE_MINUTES:-15}
archive_bound_seconds=$((archive_minutes * 60))
# >>> bounded_archive_build (tests/test_ios_testflight_archive_bound.py runs this block)
bounded_archive_build() {
  local pid started=$SECONDS status=0
  set -m
  archive_build &
  pid=$!
  set +m
  while kill -0 "$pid" 2>/dev/null; do
    if (( SECONDS - started >= archive_bound_seconds )); then
      kill -TERM -- "-$pid" 2>/dev/null || true
      sleep 5
      kill -KILL -- "-$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      echo "error: xcodebuild archive passed its ${archive_minutes} min bound on $(hostname -s) (it takes 3-6 min; CMUX_MOBILE_ARCHIVE_MINUTES raises it)"
      return 124
    fi
    sleep "${CMUX_MOBILE_ARCHIVE_POLL:-5}"
  done
  wait "$pid" || status=$?
  return "$status"
}
# <<< bounded_archive_build
log "xcodebuild archive"
archive_started=$SECONDS
if [[ $compilation_cache == 1 ]]; then
  cmux_fleet_cache_in_use "$repo/scripts/ci" && echo "compilation cache: managed fleet CAS" || echo "compilation cache: local ($local_compilation_cache)"
  cmux_fleet_cache_build "$repo/scripts/ci" "$out/logs/archive.log" bounded_archive_build > /dev/null \
    || { grep -hE "error:|ARCHIVE FAILED" "$out/logs/archive.log"* | sort -u | head -20; die "archive failed (logs/archive.log)"; }
  # Xcode's own tally ("N hits / M cacheable tasks"; release-build-summary.sh reads the same line).
  last_log="$out/logs/archive.log"; [[ ! -f "$last_log.retry" ]] || last_log="$last_log.retry"
  tally=$(grep -oE '[0-9]+ *(hits? *)?/ *[0-9]+ +cacheable tasks?' "$last_log" | tail -n 1 || true)
  echo "compilation cache: ${tally:-no hits line}; archive $((SECONDS - archive_started)) s"
else
  bounded_archive_build > "$out/logs/archive.log" 2>&1 \
    || { grep -E "error:|ARCHIVE FAILED" "$out/logs/archive.log" | sort -u | head -20; die "archive failed (logs/archive.log)"; }
  echo "compilation cache: off; archive $((SECONDS - archive_started)) s"
fi
fi
archived_app="$archive/Products/Applications/CmuxMobileApp.app"
if [[ -z "$from_archive" && $unsigned == 1 ]]; then
  # The same asset catalog inputs ship the same Assets.car bytes: actool names
  # the icon's generated renditions at random (stable-assets-car.sh). Only
  # unsigned archives, which --from-archive signs later, so no seal breaks.
  "$script_dir/stable-assets-car.sh" "$archived_app" "$cache/assets-car" \
    "config=$config" \
    "icon=$(git -C "$repo" rev-parse "$sha:AppIcon.icon" 2>/dev/null)" \
    "alternates=$(git -C "$repo" rev-parse "$sha:cmux-next-ios/AppIcons" 2>/dev/null)" \
    "catalog=$(git -C "$repo" rev-parse "$sha:cmux-next-ios/App/Assets.xcassets" 2>/dev/null)" \
    "settings=$(grep -E 'ASSETCATALOG|DEPLOYMENT_TARGET|DEVICE_FAMILY|^    iOS:' <<<"$project_yml" | shasum -a 256)" \
    | tee -a "$out/logs/assets-car.log" || true
fi
# Sentry symbolication: upload the archive's dSYMs so a crash from this build reads as source lines. Only with
# SENTRY_AUTH_TOKEN (an org auth token with project:releases/org:read; 1Password, never the repository),
# SENTRY_ORG and SENTRY_PROJECT in the environment and sentry-cli on the PATH; otherwise skipped with a line in the
# log. A failed upload warns and never fails the build: the build must still reach TestFlight (re-run this command by
# hand on the archive's dSYMs folder: docs/OBSERVABILITY.md, "Sentry"). The CI archive job holds no Sentry token, so it
# skips; the signer (--from-archive, the release environment) uploads the same archive's dSYMs.
if [[ -z ${SENTRY_AUTH_TOKEN:-} || -z ${SENTRY_ORG:-} || -z ${SENTRY_PROJECT:-} ]]; then
  echo "sentry dSYMs: skipped (SENTRY_AUTH_TOKEN, SENTRY_ORG or SENTRY_PROJECT not set)"
elif ! command -v sentry-cli >/dev/null 2>&1; then
  echo "sentry dSYMs: skipped (sentry-cli is not installed)"
elif [[ ! -d "$archive/dSYMs" ]]; then
  echo "warning: sentry dSYMs: $archive/dSYMs does not exist"
else
  log "sentry dSYMs: upload ($SENTRY_ORG/$SENTRY_PROJECT)"
  sentry-cli debug-files upload --org "$SENTRY_ORG" --project "$SENTRY_PROJECT" --include-sources "$archive/dSYMs" \
    > "$out/logs/sentry-dsyms.log" 2>&1 \
    && echo "sentry dSYMs: uploaded (logs/sentry-dsyms.log)" \
    || echo "warning: sentry dSYMs: upload failed (logs/sentry-dsyms.log); crashes of this build will not symbolicate"
fi
if [[ -z "$from_archive" && -n "${CMUX_MOBILE_SIMULATOR_APP:-}" ]]; then
  # A simulator app of the same commit and configuration, for the fleet
  # simulator check (scripts/verify-remote.sh ios --client-app). Signed ad hoc
  # with the configuration's entitlements (Xcode's simulated entitlements, no
  # team): an unsigned app has no keychain group, so its Keychain writes fail
  # (-34018) and it can neither keep a session nor make pairing keys.
  log "xcodebuild build (iphonesimulator) -> $CMUX_MOBILE_SIMULATOR_APP"
  sim_args=(-project CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -configuration "$config"
            -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/dd-sim"
            -clonedSourcePackagesDirPath "$spm_cache"
            MARKETING_VERSION="$marketing" CURRENT_PROJECT_VERSION="$build_number" CMUX_MOBILE_SOURCE_COMMIT="$sha"
            CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=)
  [[ $production == 0 ]] || sim_args+=(CMUX_MOBILE_PROD_API_BASE="$api_base")
  xcodebuild build "${sim_args[@]}" > "$out/logs/simulator.log" 2>&1 \
    || { grep -E "error:" "$out/logs/simulator.log" | sort -u | head -20; die "simulator build failed (logs/simulator.log)"; }
  mkdir -p "$(dirname "$CMUX_MOBILE_SIMULATOR_APP")"
  rm -rf "$CMUX_MOBILE_SIMULATOR_APP"
  ditto "$work/dd-sim/Build/Products/$config-iphonesimulator/CmuxMobileApp.app" "$CMUX_MOBILE_SIMULATOR_APP"
fi

# --- Checks on any app bundle ------------------------------------------------
# The binary and review-rule checkers are the built commit's, not this script's: the
# INTERNAL builder runs this script from rc/cnx-ios-builder, which moves only when an
# admin fast-forwards it, so its own copies fall behind the code they judge. From
# 2026-11-24 every nightly failed signing because the builder's copy still forbade the
# App Review demo's MockTerminalSession, which #47190 ships and #53308 allowed.
built_checker() {  # <path in the repo> -> a copy from $sha (this checkout's when $sha lacks it)
  local rel=$1 dst="$work/checkers/$1"
  mkdir -p "$(dirname "$dst")"
  if git -C "$repo" show "$sha:$rel" > "$dst" 2>/dev/null; then echo "$dst"; else echo "$repo/$rel"; fi
}
check_app() {  # <CmuxMobileApp.app>
  local app=$1 info="$1/Info.plist" bad=()
  bash "$(built_checker cmux-next-ios/scripts/check-production-binary.sh)" "$app" "$bundle_id" "$binary_mode"
  # What App Store Connect rejects only after the upload (ITMS-90626, 90683, ...).
  python3 -I "$(built_checker scripts/cmux-next/check-app-store-rules.py)" --app "$app" || die "$app breaks an App Store review rule"
  [[ "$(plutil -extract CmuxMobileStackEnvironment raw "$info" 2>/dev/null)" == "$stack_env" ]] || bad+=("CmuxMobileStackEnvironment (want '$stack_env')")
  [[ "$(plutil -extract CFBundleShortVersionString raw "$info")" == "$marketing" ]] || bad+=("CFBundleShortVersionString")
  [[ "$(plutil -extract CFBundleVersion raw "$info")" == "$build_number" ]] || bad+=("CFBundleVersion")
  [[ "$(plutil -extract CFBundleDisplayName raw "$info")" == "$display_name" ]] || bad+=("CFBundleDisplayName (want '$display_name')")
  [[ "$(plutil -extract CmuxMobileAPIBase raw "$info")" == "$api_base" ]] || bad+=("CmuxMobileAPIBase")
  [[ "$(plutil -extract CmuxMobileCloudAPIBase raw "$info" 2>/dev/null)" == "$cloud_api_base" ]] || bad+=("CmuxMobileCloudAPIBase (want $cloud_api_base)")
  [[ "$(plutil -extract CmuxMobileSourceCommit raw "$info" 2>/dev/null)" == "$sha" ]] || bad+=("CmuxMobileSourceCommit (want $sha)")
  [[ "$(plutil -extract ITSAppUsesNonExemptEncryption raw "$info")" == false ]] || bad+=("ITSAppUsesNonExemptEncryption (project.yml explains false)")
  # Which purpose strings the app needs follows its code (I56 took the microphone's out of Release), so
  # the built commit's checker says, not this script's copy (the builder's stale copy failed every
  # INTERNAL nightly from 2026-12-04 21:47Z demanding the microphone purpose string).
  local k usage
  usage=$(bash "$(built_checker cmux-next-ios/scripts/check-usage-strings.sh)" "$app") || die "$app: the purpose-string check could not run"
  while IFS= read -r k; do [[ -n $k ]] && bad+=("$k"); done <<< "$usage"
  plutil -extract CFBundleIcons.CFBundlePrimaryIcon xml1 -o /dev/null "$info" 2>/dev/null || bad+=("CFBundleIcons (app icon)")
  [[ -f "$app/Assets.car" ]] || bad+=("Assets.car")
  plutil -lint -s "$app/PrivacyInfo.xcprivacy" 2>/dev/null || bad+=("PrivacyInfo.xcprivacy")
  [[ ${#bad[@]} == 0 ]] || { printf '  - %s\n' "${bad[@]}" >&2; die "$app fails the TestFlight checks"; }
  echo "ok: Info.plist, icon, launch screen, privacy manifest, usage strings"
}

# Entitlements of a signed app must be exactly what TestFlight needs.
check_entitlements() {  # <CmuxMobileApp.app>
  codesign --verify --strict --deep "$1"
  codesign -d --entitlements - --xml "$1" 2>/dev/null > "$private/ent.plist"
  python3 -I - "$private/ent.plist" "$team" "$bundle_id" "$private/optional-ent.plist" <<'PY'
import plistlib,sys
e=plistlib.load(open(sys.argv[1],"rb")); team,bid=sys.argv[2],sys.argv[3]
want={"application-identifier":f"{team}.{bid}","com.apple.developer.team-identifier":team,
      "aps-environment":"production","get-task-allow":False,"beta-reports-active":True,
      "com.apple.developer.applesignin":["Default"],"keychain-access-groups":[f"{team}.{bid}",f"{team}.{bid}.push"]}
want.update(plistlib.load(open(sys.argv[4],"rb")))
bad=[f"{k}: {e.get(k)!r} != {v!r}" for k,v in want.items() if e.get(k)!=v]
extra=sorted(set(e)-set(want))
if bad or extra:
    print("\n".join(["  - "+b for b in bad]+["  - unexpected "+x for x in extra]),file=sys.stderr); sys.exit(1)
print("ok: entitlements "+", ".join(sorted(e)))
PY
}

# The notification content extension: embedded, its own id and version, and
# only the shared push keychain group beyond the profile's basics.
check_extension() {  # <CmuxMobileApp.app> [signed]
  local appex="$1/PlugIns/CmuxMobileNotificationContent.appex" info
  info="$appex/Info.plist"
  [[ -d "$appex" ]] || die "$1 has no notification content extension"
  [[ "$(plutil -extract CFBundleIdentifier raw "$info")" == "$ext_bundle_id" ]] || die "extension bundle id is not $ext_bundle_id"
  [[ "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$info")" == com.apple.usernotifications.content-extension ]] \
    || die "the extension is not a notification content extension"
  [[ "$(plutil -extract CFBundleShortVersionString raw "$info")" == "$marketing" ]] || die "the extension's version differs from the app's"
  [[ "$(plutil -extract CFBundleVersion raw "$info")" == "$build_number" ]] || die "the extension's build number differs from the app's"
  [[ "${2:-}" == signed ]] || { echo "ok: notification content extension ($ext_bundle_id)"; return 0; }
  [[ "$(plutil -extract CmuxMobileKeychainGroup raw "$info")" == "$team.$bundle_id.push" ]] \
    || die "the extension's CmuxMobileKeychainGroup is not $team.$bundle_id.push"
  codesign -d --entitlements - --xml "$appex" 2>/dev/null > "$private/ext-ent-check.plist"
  python3 -I -c '
import plistlib,sys
e=plistlib.load(open(sys.argv[1],"rb")); team,bid,app=sys.argv[2],sys.argv[3],sys.argv[4]
want={"application-identifier":f"{team}.{bid}","com.apple.developer.team-identifier":team,
      "get-task-allow":False,"beta-reports-active":True,"keychain-access-groups":[f"{team}.{app}.push"]}
bad=[f"{k}: {e.get(k)!r} != {v!r}" for k,v in want.items() if e.get(k)!=v]
extra=sorted(set(e)-set(want))
if bad or extra:
    print("\n".join(["  - "+b for b in bad]+["  - unexpected "+x for x in extra]),file=sys.stderr); sys.exit(1)
print("ok: extension entitlements "+", ".join(sorted(e)))' "$private/ext-ent-check.plist" "$team" "$ext_bundle_id" "$bundle_id" \
    || die "$appex has the wrong entitlements"
}

# The notification service extension: embedded, its own id and version, and
# only the shared push keychain group beyond the profile's basics.
check_service_extension() {  # <CmuxMobileApp.app> [signed]
  local appex="$1/PlugIns/CmuxMobileNotificationService.appex" info
  info="$appex/Info.plist"
  [[ -d "$appex" ]] || die "$1 has no notification service extension"
  [[ "$(plutil -extract CFBundleIdentifier raw "$info")" == "$svc_bundle_id" ]] || die "service extension bundle id is not $svc_bundle_id"
  [[ "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$info")" == com.apple.usernotifications.service ]] \
    || die "the service extension is not a notification service extension"
  [[ "$(plutil -extract CFBundleShortVersionString raw "$info")" == "$marketing" ]] || die "the service extension's version differs from the app's"
  [[ "$(plutil -extract CFBundleVersion raw "$info")" == "$build_number" ]] || die "the service extension's build number differs from the app's"
  [[ "$(plutil -extract CmuxMobileKeychainGroup raw "$info")" == "$team.$bundle_id.push" ]] || die "the service extension's keychain group is not $team.$bundle_id.push"
  [[ "${2:-}" == signed ]] || { echo "ok: notification service extension ($svc_bundle_id)"; return 0; }
  codesign -d --entitlements - --xml "$appex" 2>/dev/null > "$private/svc-ent-check.plist"
  python3 -I -c '
import plistlib,sys
e=plistlib.load(open(sys.argv[1],"rb")); team,bid,app=sys.argv[2],sys.argv[3],sys.argv[4]
want={"application-identifier":f"{team}.{bid}","com.apple.developer.team-identifier":team,
      "get-task-allow":False,"beta-reports-active":True,"keychain-access-groups":[f"{team}.{app}.push"]}
bad=[f"{k}: {e.get(k)!r} != {v!r}" for k,v in want.items() if e.get(k)!=v]
extra=sorted(set(e)-set(want))
if bad or extra:
    print("\n".join(["  - "+b for b in bad]+["  - unexpected "+x for x in extra]),file=sys.stderr); sys.exit(1)
print("ok: service extension entitlements "+", ".join(sorted(e)))' "$private/svc-ent-check.plist" "$team" "$svc_bundle_id" "$bundle_id" \
    || die "$appex has the wrong entitlements"
}

# The Share extension: embedded exactly when $sha ships it in this configuration, its own id and
# version, and only the App Group beyond the profile's basics.
check_share_extension() {  # <CmuxMobileApp.app> [signed]
  local appex="$1/PlugIns/CmuxMobileShareExtension.appex" info
  info="$appex/Info.plist"
  if [[ "$share_extension" != YES ]]; then
    [[ ! -e "$appex" ]] || die "$1 embeds the Share extension, but $config leaves it out (CMUX_MOBILE_SHARE_EXTENSION)"
    return 0
  fi
  [[ -d "$appex" ]] || die "$1 has no Share extension"
  [[ "$(plutil -extract CFBundleIdentifier raw "$info")" == "$share_bundle_id" ]] || die "Share extension bundle id is not $share_bundle_id"
  [[ "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$info")" == com.apple.share-services ]] \
    || die "the Share extension is not a share extension"
  [[ "$(plutil -extract CFBundleShortVersionString raw "$info")" == "$marketing" ]] || die "the Share extension's version differs from the app's"
  [[ "$(plutil -extract CFBundleVersion raw "$info")" == "$build_number" ]] || die "the Share extension's build number differs from the app's"
  [[ "$(plutil -extract CmuxMobileShareAppGroup raw "$info")" == "$share_group" ]] || die "the Share extension's App Group is not $share_group"
  [[ "$(plutil -extract CmuxMobileShareAppGroup raw "$1/Info.plist")" == "$share_group" ]] || die "the app's share App Group is not $share_group"
  [[ "${2:-}" == signed ]] || { echo "ok: Share extension ($share_bundle_id)"; return 0; }
  codesign -d --entitlements - --xml "$appex" 2>/dev/null > "$private/share-ent-check.plist"
  python3 -I -c '
import plistlib,sys
e=plistlib.load(open(sys.argv[1],"rb")); team,bid,group=sys.argv[2],sys.argv[3],sys.argv[4]
want={"application-identifier":f"{team}.{bid}","com.apple.developer.team-identifier":team,
      "get-task-allow":False,"beta-reports-active":True,"com.apple.security.application-groups":[group]}
bad=[f"{k}: {e.get(k)!r} != {v!r}" for k,v in want.items() if e.get(k)!=v]
extra=sorted(set(e)-set(want))
if bad or extra:
    print("\n".join(["  - "+b for b in bad]+["  - unexpected "+x for x in extra]),file=sys.stderr); sys.exit(1)
print("ok: Share extension entitlements "+", ".join(sorted(e)))' "$private/share-ent-check.plist" "$team" "$share_bundle_id" "$share_group" \
    || die "$appex has the wrong entitlements"
}

log "checks: archived app"
check_app "$archived_app"
check_extension "$archived_app"
check_service_extension "$archived_app"
check_share_extension "$archived_app"

ipa="" validated="not run" signing="unsigned (--unsigned)"
if [[ -n "$from_archive" ]]; then
  # --- Sign the unsigned archived app with the profile (no export step) ----
  # An unsigned archive carries no entitlements, so `-exportArchive` would ship
  # none. Sign with exactly the set check_entitlements requires instead.
  log "sign (profile \"$profile_name\", identity $identity)"
  stage="$work/stage"; rm -rf "$stage"; mkdir -p "$stage/Payload"
  ditto "$archived_app" "$stage/Payload/CmuxMobileApp.app"
  app="$stage/Payload/CmuxMobileApp.app"
  appexes=$(find "$app/PlugIns" -maxdepth 1 -name '*.appex' 2>/dev/null | sort)
  [[ "$appexes" == "$(printf "$app/PlugIns/%s.appex\n" "${signed_appexes[@]}")" ]] \
    || die "unexpected app extensions: $appexes (these have profiles here: ${signed_appexes[*]})"
  cp "$profile_path" "$app/embedded.mobileprovision"
  python3 -I - "$private/sign-ent.plist" "$team" "$bundle_id" "$private/optional-ent.plist" <<'PY'
import plistlib,sys
team,bid=sys.argv[2],sys.argv[3]
ent={"application-identifier":f"{team}.{bid}","com.apple.developer.team-identifier":team,
  "aps-environment":"production","get-task-allow":False,"beta-reports-active":True,
  "com.apple.developer.applesignin":["Default"],"keychain-access-groups":[f"{team}.{bid}",f"{team}.{bid}.push"]}
ent.update(plistlib.load(open(sys.argv[4],"rb")))
plistlib.dump(ent,open(sys.argv[1],"wb"))
PY
  while IFS= read -r nested; do
    codesign --force --sign "$identity" --timestamp "$nested"
  done < <(find "$app" -depth \( -name '*.framework' -o -name '*.dylib' \) -print)
  content_appex="$app/PlugIns/CmuxMobileNotificationContent.appex"
  service_appex="$app/PlugIns/CmuxMobileNotificationService.appex"
  # The extensions first: each its own profile and the entitlements its check requires.
  cp "$svc_profile_path" "$service_appex/embedded.mobileprovision"
  python3 -I -c '
import plistlib,sys
team,bid,app=sys.argv[2],sys.argv[3],sys.argv[4]
plistlib.dump({"application-identifier":f"{team}.{bid}","com.apple.developer.team-identifier":team,
  "get-task-allow":False,"beta-reports-active":True,"keychain-access-groups":[f"{team}.{app}.push"]},open(sys.argv[1],"wb"))' \
    "$private/svc-ent.plist" "$team" "$svc_bundle_id" "$bundle_id"
  codesign --force --sign "$identity" --timestamp --generate-entitlement-der \
    --entitlements "$private/svc-ent.plist" "$service_appex"
  if [[ "$share_extension" == YES ]]; then
    share_appex="$app/PlugIns/CmuxMobileShareExtension.appex"
    cp "$share_profile_path" "$share_appex/embedded.mobileprovision"
    python3 -I -c '
import plistlib,sys
team,bid,group=sys.argv[2],sys.argv[3],sys.argv[4]
plistlib.dump({"application-identifier":f"{team}.{bid}","com.apple.developer.team-identifier":team,
  "get-task-allow":False,"beta-reports-active":True,"com.apple.security.application-groups":[group]},open(sys.argv[1],"wb"))' \
      "$private/share-ent.plist" "$team" "$share_bundle_id" "$share_group"
    codesign --force --sign "$identity" --timestamp --generate-entitlement-der \
      --entitlements "$private/share-ent.plist" "$share_appex"
  fi
  if [[ -n "$appexes" ]]; then
    cp "$ext_profile_path" "$content_appex/embedded.mobileprovision"
    python3 -I -c '
import plistlib,sys
team,bid,app=sys.argv[2],sys.argv[3],sys.argv[4]
plistlib.dump({"application-identifier":f"{team}.{bid}","com.apple.developer.team-identifier":team,
  "get-task-allow":False,"beta-reports-active":True,"keychain-access-groups":[f"{team}.{app}.push"]},open(sys.argv[1],"wb"))' \
      "$private/ext-ent.plist" "$team" "$ext_bundle_id" "$bundle_id"
    codesign --force --sign "$identity" --timestamp --generate-entitlement-der \
      --entitlements "$private/ext-ent.plist" "$content_appex"
  fi
  codesign --force --sign "$identity" --timestamp --generate-entitlement-der \
    --entitlements "$private/sign-ent.plist" "$app"
  ipa="$out/CmuxMobileApp.ipa"
  (cd "$stage" && zip -qry "$ipa" Payload)
  signing="distribution identity $identity, profile \"$profile_name\" ($profile_uuid), extension profiles \"$ext_profile_name\" ($ext_profile_uuid), \"$svc_profile_name\" ($svc_profile_uuid)${share_profile_uuid:+, \"$share_profile_name\" ($share_profile_uuid)}, signed from an unsigned archive"
elif [[ $unsigned == 0 ]]; then
  check_entitlements "$archived_app"
  check_extension "$archived_app" signed
  check_service_extension "$archived_app" signed
  # --- Export an App Store IPA ---------------------------------------------
  log "export (app-store-connect)"
  cat > "$out/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>teamID</key><string>$team</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>$identity</string>
  <key>provisioningProfiles</key><dict>
    <key>$bundle_id</key><string>$profile_uuid</string>
    <key>$ext_bundle_id</key><string>$ext_profile_uuid</string>
    <key>$svc_bundle_id</key><string>$svc_profile_uuid</string>
  </dict>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
  <key>testFlightInternalTestingOnly</key><$internal_only/>
</dict>
</plist>
EOF
  xcodebuild -exportArchive -archivePath "$archive" -exportPath "$work/export" \
    -exportOptionsPlist "$out/ExportOptions.plist" > "$out/logs/export.log" 2>&1 \
    || { grep -E "error" "$out/logs/export.log" | sort -u | head -20; die "export failed (logs/export.log)"; }
  ipa="$out/CmuxMobileApp.ipa"
  mv "$work/export/"*.ipa "$ipa"
  signing="distribution identity $identity, profile \"$profile_name\" ($profile_uuid), extension profiles \"$ext_profile_name\" ($ext_profile_uuid), \"$svc_profile_name\" ($svc_profile_uuid)"

fi
if [[ $unsigned == 0 ]]; then

  # --- Verify the IPA exactly as it would be uploaded ----------------------
  log "checks: exported IPA"
  rm -rf "$work/ipa" && mkdir -p "$work/ipa" && ditto -x -k "$ipa" "$work/ipa"
  check_app "$work/ipa/Payload/CmuxMobileApp.app"
  check_entitlements "$work/ipa/Payload/CmuxMobileApp.app"
  check_extension "$work/ipa/Payload/CmuxMobileApp.app" signed
  check_service_extension "$work/ipa/Payload/CmuxMobileApp.app" signed
  check_share_extension "$work/ipa/Payload/CmuxMobileApp.app" signed

  # --- Validate with Apple (no upload) -------------------------------------
  # altool reads the API key from a file: copy it out of the asc keychain item
  # into the private temp dir for this call only.
  write_p8() {
    if [[ $ci_asc == 1 ]]; then
      cp "$ASC_PRIVATE_KEY_PATH" "$private/AuthKey_$asc_key_id.p8"; chmod 600 "$private/AuthKey_$asc_key_id.p8"; return
    fi
    security find-generic-password -s asc -a "asc:credential:$asc_profile" -w 2>/dev/null \
      | python3 -I -c '
import json,sys,re
raw=sys.stdin.read().strip()
try:
    d=json.loads(raw); k=next((v for kk,v in d.items() if "private" in kk.lower() and "BEGIN" in str(v)),"")
except Exception:
    k=raw if "BEGIN PRIVATE KEY" in raw else ""
if not k: sys.exit(1)
open(sys.argv[1],"w").write(k if k.endswith("\n") else k+"\n")' "$private/AuthKey_$asc_key_id.p8" \
      || die "could not read the key for \"$asc_profile\" from the asc keychain item"
    chmod 600 "$private/AuthKey_$asc_key_id.p8"
  }
  if [[ $skip_validate == 0 ]]; then
    log "altool --validate-app"
    write_p8
    if xcrun altool --validate-app -f "$ipa" -t ios --apiKey "$asc_key_id" --apiIssuer "$asc_issuer" \
         --p8-file-path "$private/AuthKey_$asc_key_id.p8" --output-format json > "$out/logs/validate.json" 2> "$out/logs/validate.log"; then
      validated="passed ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
    else
      cat "$out/logs/validate.json" "$out/logs/validate.log" | tail -30
      die "Apple validation failed (logs/validate.json)"
    fi
    echo "validation: $validated"
  else
    validated="skipped (--skip-validate)"
    [[ $upload == 0 ]] || validated="by the upload (--skip-validate, internal only)"
  fi

  if [[ $upload == 1 ]]; then
    log "UPLOAD to $app_name ($app_id)"
    [[ -f "$private/AuthKey_$asc_key_id.p8" ]] || write_p8
    xcrun altool --upload-app -f "$ipa" -t ios --apiKey "$asc_key_id" --apiIssuer "$asc_issuer" \
      --p8-file-path "$private/AuthKey_$asc_key_id.p8" --output-format json > "$out/logs/upload.json" 2>&1 \
      || { tail -30 "$out/logs/upload.json"; die "upload failed"; }
    log "wait for App Store Connect to process $build_number"
    # 5 s, not asc's 30 s default: processing is 2.5-3 min, and the old poll ended up to 30 s late.
    asc_ builds wait --app "$app_id" --build-number "$build_number" --platform IOS --fail-on-invalid --timeout 45m --poll-interval 5s --output json > "$out/logs/process.json" 2>&1 \
      || { tail -20 "$out/logs/process.json"; die "build $build_number did not finish processing"; }
    if [[ -n "$what_to_test" ]]; then
      # App Store Connect makes the en-US entry on processing: update it.
      # Retries Apple 5xx; a failure only warns (the build is already uploaded).
      bash "$script_dir/set-test-notes.sh" "$out/logs/notes.json" -- \
        "${asc_cmd[@]}" builds test-notes update --app "$app_id" --build-number "$build_number" --platform IOS --locale en-US \
        --whats-new "$what_to_test" --output json
    fi
    notes+=("Uploaded to $app_name at $(date -u +%Y-%m-%dT%H:%M:%SZ); processed. Add What to Test notes from cmux-next-ios/verify/testflight-metadata.md.")
  fi
fi

# --- Manifest ---------------------------------------------------------------
{
  cat <<EOF
# cmux-next-ios TestFlight build $name

| | |
| --- | --- |
| Commit | \`$sha\` ($(git -C "$repo" log -1 --format='%s' "$sha")) |
| Built | $(date -u +%Y-%m-%dT%H:%M:%SZ) on $(scutil --get LocalHostName 2>/dev/null || hostname), $(xcodebuild -version | head -1) |
| App Store Connect | "$app_name", app id $app_id, bundle \`$bundle_id\` |
| Version | $marketing ($build_number); floor $max_marketing ($floor_kind $app_name), latest build $max_build |
| Configuration | $config: -O, \`$(config_setting SWIFT_ACTIVE_COMPILATION_CONDITIONS)\`, no DEBUG; Stack project \`$stack_project\`; Cloud \`$cloud_api_base\` |
| Service | \`$api_base\` |
| Signing | $signing |
| Internal-only | $internal_only |
| Apple validation | $validated |
| Uploaded | $([[ $upload == 1 ]] && echo yes || echo "no (upload with --upload)") |
EOF
  # What an update downloads: the IPA (once signed) and the app's largest files, as built and
  # deflated (the IPA's compression), so a build that grows or churns a file shows here.
  printf '\n## Size\n\n'
  [[ -z "$ipa" ]] || printf 'IPA: %s bytes\n\n' "$(stat -f %z "$ipa")"
  if python3 -I - "$archived_app" <<'PY'
import os, sys, zlib
app, rows = sys.argv[1], []
for d, _, files in os.walk(app):
    for f in files:
        p = os.path.join(d, f)
        if os.path.islink(p):
            continue
        b = open(p, "rb").read()
        z = zlib.compressobj(6, zlib.DEFLATED, -15)
        rows.append((len(b), len(z.compress(b)) + len(z.flush()), os.path.relpath(p, os.path.dirname(app))))
print(f"App: {sum(r[0] for r in rows)} bytes in {len(rows)} files, {sum(r[1] for r in rows)} deflated\n")
print("| Bytes | Deflated | File |\n| ---: | ---: | --- |")
for size, deflated, path in sorted(rows, reverse=True)[:20]:
    print(f"| {size} | {deflated} | `{path}` |")
PY
  then :; else echo "(the size table failed; the build is unaffected)"; fi
  [[ ${#notes[@]} == 0 ]] || printf '\n## Notes\n\n'
  for n in "${notes[@]+"${notes[@]}"}"; do echo "- $n"; done
} > "$out/MANIFEST.md"
rm -rf "$work"
log "done: $out"
cat "$out/MANIFEST.md"
