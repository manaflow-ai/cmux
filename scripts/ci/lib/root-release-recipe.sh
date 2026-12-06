# shellcheck shell=bash
# The unsigned root app's Release command. Callers prepare the same source and
# generated resources before using this command, and keep their own logging,
# diagnostics, helper prebuild and retry handling around it.
#
# cmux_root_release_recipe DERIVED ARCHS ONLY_ACTIVE SOURCE_PACKAGES PACKAGE_CACHE \
#   CACHE_ENABLED CACHE_LIMIT APP_ICON -- CACHE_SETTINGS... -- FINAL_SETTINGS... build
# Sets CMUX_ROOT_RELEASE_COMMAND as a Bash array. No command is executed here.
cmux_root_release_recipe() {
  CMUX_ROOT_RELEASE_COMMAND=()
  if (( $# < 11 )) || [[ "${9:-}" != -- ]]; then
    echo 'root Release recipe: expected eight inputs and two settings sections' >&2
    return 2
  fi
  local derived="$1" archs="$2" only_active="$3" source_packages="$4"
  local package_cache="$5" cache_enabled="$6" cache_limit="$7" app_icon="$8"
  if [[ -z "$derived" || -z "$archs" || -z "$source_packages" || -z "$package_cache" || -z "$app_icon" ]] ||
     [[ "$only_active" != YES && "$only_active" != NO ]] ||
     [[ "$cache_enabled" != YES && "$cache_enabled" != NO ]] ||
     [[ ! "$cache_limit" =~ ^[0-9]+$ ]]; then
    echo 'root Release recipe: missing path, architecture, icon, or invalid cache/architecture settings' >&2
    return 2
  fi
  shift 9
  local cache_settings=()
  while (( $# )) && [[ "$1" != -- ]]; do
    cache_settings+=("$1")
    shift
  done
  if (( $# < 2 )); then
    echo 'root Release recipe: expected final settings/action after second --' >&2
    return 2
  fi
  shift
  CMUX_ROOT_RELEASE_COMMAND=(
    env CMUX_NEXT_TUI_MODE=deferred CMUX_SKIP_ZIG_BUILD=1
    xcodebuild -skipPackagePluginValidation -scheme cmux -configuration Release
    -derivedDataPath "$derived" -destination 'generic/platform=macOS'
    -clonedSourcePackagesDirPath "$source_packages" -packageCachePath "$package_cache"
    -showBuildTimingSummary
    "ARCHS=$archs" "ONLY_ACTIVE_ARCH=$only_active"
    "COMPILATION_CACHE_ENABLE_CACHING=$cache_enabled"
    "COMPILATION_CACHE_LIMIT_SIZE=$cache_limit"
    ${cache_settings[@]+"${cache_settings[@]}"}
    COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO
    "ASSETCATALOG_COMPILER_APPICON_NAME=$app_icon"
    "$@"
  )
}
