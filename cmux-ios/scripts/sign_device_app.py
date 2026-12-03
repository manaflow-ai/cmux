#!/usr/bin/env python3
"""Sign an unsigned device build of the cmux iPhone app (cmux-ios) for the phones it installs on.

  sign_device_app.py --app CmuxApp.app --checkout DIR --team 7WLXT3NR37 --device UDID [--device UDID ...]

The rules are the team's existing signer's (cmux-next-ios/scripts/sign_device_app.py: this Mac's
Apple Development identity, a development profile already on this Mac that names the bundle id or
the team wildcard and every target phone, nothing fetched or registered). This only tells that
signer which bundle this app is and which entitlements file its target signs with, read from
DIR/cmux-ios/App/CmuxApp.entitlements.
"""
import importlib.util
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SIGNER = os.path.normpath(os.path.join(HERE, "..", "..", "cmux-next-ios", "scripts", "sign_device_app.py"))


def load_signer():
    spec = importlib.util.spec_from_file_location("cmux_sign_device_app", SIGNER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main(argv=None):
    signer = load_signer()
    signer.ENTITLEMENTS = {"CmuxApp.app": "cmux-ios/App/CmuxApp.entitlements"}
    known = signer.entitlements

    def entitlements(source_text, team, bundle_id, app_bundle_id):
        # project.yml's own name for the app's bundle id.
        return known(source_text.replace("$(CMUX_BUNDLE_ID)", app_bundle_id), team, bundle_id, app_bundle_id)

    signer.entitlements = entitlements
    return signer.main(argv)


if __name__ == "__main__":
    sys.exit(main())
