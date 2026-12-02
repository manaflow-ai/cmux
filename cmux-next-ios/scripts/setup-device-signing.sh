#!/usr/bin/env bash
# One-time setup of a developer Mac for the cmux-next iPhone app's phone builds (try.sh, review.sh): the
# build arrives unsigned, and this Mac signs it with its own Apple Development identity and a development
# profile that names the phone, then installs it. Run it once per Mac, and again when a phone is new.
#
#   cmux-next-ios/scripts/setup-device-signing.sh [check] [--tag TAG] [--device-id UDID] [--json]
#       read only: Xcode, the identity, each connected iPhone (paired, Developer Mode) and a profile per
#       bundle per phone; one line per item with the exact fix. Exit 0 when a device install would sign.
#   cmux-next-ios/scripts/setup-device-signing.sh --fix [--yes] [--owner NAME] [--asc-profile NAME]
#       makes what is missing through App Store Connect (the asc CLI and the team's API key): registers the
#       phones, makes an identity when there is none, makes or refreshes your profile "cmux dev <owner>
#       wildcard" and installs it. Each App Store Connect write is asked first; --yes only when the person
#       said so. A second run changes nothing.
#   cmux-next-ios/scripts/setup-device-signing.sh --fix --udid UDID --owner LOGIN --cert-sha1 SHA1 --out FILE
#       an admin, for someone without the key; they run: setup-device-signing.sh install FILE
#
# Details: setup_device_signing.py's docstring; docs/ios-iterate.md, "Phone builds: one-time setup".
# Its tests: python3 ios/tests/test_cnx_review.py (SetupDeviceSigningTests)
set -euo pipefail
exec /usr/bin/python3 -I "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/setup_device_signing.py" "$@"
