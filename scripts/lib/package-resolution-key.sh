#!/usr/bin/env bash
# The content key of everything SwiftPM reads to resolve the cmux app's package graph, and the
# check reload.sh uses to skip resolution when it is unchanged (Debug reloads only).
#
#   cmux_package_resolution_key ROOT       prints a sha256: the Xcode version, every tracked
#                                          Package.swift and Package.resolved (content), and the
#                                          package reference sections of cmux.xcodeproj
#   cmux_package_resolution_current STAMP KEY SOURCE_PACKAGES_DIR
#                                          0 when STAMP holds KEY and the checkouts are there
#
# The key over-covers (every manifest in the repo, not only those the app reaches): a change it
# need not catch only costs one resolve. Nothing here downloads; a skipped resolve builds from the
# checkouts the last resolve left, at the revisions Package.resolved pins.

cmux_package_resolution_key() {
  local root="$1"
  {
    xcodebuild -version 2>/dev/null | head -1
    git -C "$root" ls-files -z -- '*Package.swift' '*Package.resolved' \
      | (cd "$root" && xargs -0 shasum -a 256)
    awk '/Begin XC(Local|Remote)SwiftPackageReference section/,/End XCSwiftPackageProductDependency section/' \
      "$root/cmux.xcodeproj/project.pbxproj"
  } | shasum -a 256 | awk '{print $1}'
}

cmux_package_resolution_current() {
  local stamp="$1" key="$2" packages="$3"
  [[ -n "$key" && -f "$stamp" && "$(cat "$stamp")" == "$key" ]] || return 1
  [[ -f "$packages/workspace-state.json" && -d "$packages/checkouts" ]] || return 1
}
