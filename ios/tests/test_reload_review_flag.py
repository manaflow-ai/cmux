"""ios/scripts/reload.sh --review argument contract; never invokes Apple tools.

--review is the end-of-task hand-off (AGENTS.md "Finishing a task"): the
authenticated install on every connected iPhone plus the fleet simulator check. Flags that would
drop a leg or skip the auth gate must be refused before anything is built.
Run: python3 ios/tests/test_reload_review_flag.py
"""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
RELOAD = ROOT / 'ios/scripts/reload.sh'
# The phone discovery --review shares with cmux-next-ios/scripts/review.sh.
PHONES_LIB = ROOT / 'scripts/lib/iphone-review-targets.sh'


def reload(*args):
    return subprocess.run(['bash', str(RELOAD), *args], cwd=ROOT, capture_output=True, text=True, timeout=30)


class ReviewFlagTests(unittest.TestCase):
    def test_review_sources_the_shared_phone_discovery(self):
        text = RELOAD.read_text()
        self.assertIn('source "$IOS_DIR/../scripts/lib/iphone-review-targets.sh"', text)
        self.assertNotIn('review_resolve_phones() {', text)

    def test_help_documents_review(self):
        result = reload('--help')
        self.assertEqual(result.returncode, 0)
        self.assertIn('--review', result.stdout)
        self.assertIn('verify-iphone-auth.sh', result.stdout)

    def test_review_refuses_flags_that_drop_a_leg_or_the_auth_gate(self):
        for extra in (['--simulator-only'], ['--device-only'], ['--no-launch'], ['--no-sign-in'],
                      ['--no-attach'], ['--no-setup'], ['--prod-auth'], ['--simulator', 'iPhone 17'],
                      ['--device-name', 'Phone']):
            with self.subTest(extra=extra):
                result = reload('--tag', 'review-test', '--review', *extra)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('--review always installs', result.stderr)

    def test_workspace_needs_review(self):
        result = reload('--tag', 'review-test', '--workspace', 'https://github.com/manaflow-ai/cmux/pull/1')
        self.assertEqual(result.returncode, 2)
        self.assertIn('--workspace applies only to --review', result.stderr)


def device(udid, name, product, boot='booted', paired='paired', reality='physical', transport='wired'):
    return {'identifier': udid.lower(), 'hardwareProperties': {'platform': 'iOS', 'reality': reality, 'udid': udid,
            'productType': product}, 'connectionProperties': {'pairingState': paired, 'transportType': transport,
            'tunnelState': 'connected'}, 'deviceProperties': {'bootState': boot, 'name': name,
            'developerModeStatus': 'enabled'}}


class ConnectedPhonesTests(unittest.TestCase):
    """--review installs on every connected phone and registers new ones."""

    def run_helpers(self, devices, body, known='', ignored='', agent='lane-a'):
        text = PHONES_LIB.read_text()
        funcs = ''.join(re.search(r'\n(%s\(\) \{\n.*?\n\})\n' % name, text, re.S).group(1) + '\n'
                        for name in ('review_phone_result', 'review_phone_audit', 'review_connected_phones', 'review_register_phone',
                                     'review_phone_listed', 'review_phone_owner', 'review_resolve_phones'))
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'bin').mkdir()
            (root / 'devices.json').write_text(json.dumps({'result': {'devices': devices}}))
            xcrun = root / 'bin/xcrun'
            xcrun.write_text('#!/bin/sh\n[ "$1" = devicectl ] || exit 1\nout=$5\ncp "%s" "$out"\n' % (root / 'devices.json'))
            xcrun.chmod(0o755)
            config = root / 'config'
            config.mkdir()
            if known:
                (config / 'iphone-device-ids').write_text(known)
            if ignored:
                (config / 'iphone-device-ids-ignored').write_text(ignored)
            script = ('set -u\nREVIEW_PHONES_FILE="$CMUX_CONFIG_DIR/iphone-device-ids"\nREVIEW_TARGETS=()\nREQUESTED_DEVICE_ID="${REQUESTED_DEVICE_ID:-}"\n'
                      'REVIEW_FAILED=0\nREVIEW_PHONE_STATUS=""\n' + funcs + body)
            env = dict(os.environ, PATH=f"{root / 'bin'}:{os.environ['PATH']}", CMUX_CONFIG_DIR=str(config),
                       ACPMUX_SESSION_NAME=agent)
            result = subprocess.run(['bash', '-c', script], env=env, capture_output=True, text=True, timeout=30)
            files = {f.name: f.read_text() for f in config.iterdir()}
            return result, files

    def test_every_connected_phone_is_a_target_and_new_ones_register(self):
        devices = [device('00008140-0000FA4E0000D0E0', 'iPhone', 'iPhone17,4'),
                   device('00008150-0000FA4E0000D0E1', 'Aziz', 'iPhone18,2', boot='unavailable'),
                   device('AAAA', 'Sim', 'iPhone18,3', reality='simulated'),
                   device('00008110-000000000000001E', 'Spare', 'iPhone14,2')]
        result, files = self.run_helpers(devices, 'DEFAULT_DEVICE_ID=00008150-0000FA4E0000D0E1; DEVICE_ID=$DEFAULT_DEVICE_ID; REQUESTED_DEVICE_ID=""\n'
                                         'review_resolve_phones; printf "%s\\n" "${REVIEW_TARGETS[@]}"; '
                                         'echo "FAILED=$REVIEW_FAILED"; echo "$REVIEW_PHONE_STATUS"',
                                         known='00008140-0000FA4E0000D0E0\tiPhone\tiPhone17,4\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('00008140-0000FA4E0000D0E0\tiPhone (iPhone17,4', result.stdout)
        self.assertIn('00008110-000000000000001E\tSpare (iPhone14,2', result.stdout)
        self.assertNotIn('AAAA', result.stdout)
        self.assertIn('new iPhone registered: Spare', result.stdout)
        self.assertNotIn('new iPhone registered: iPhone ', result.stdout)
        self.assertIn('FAILED=0', result.stdout)
        self.assertIn('00008150-0000FA4E0000D0E1 (default): not connected', result.stdout)
        self.assertIn('00008110-000000000000001E', files['iphone-device-ids'])
        self.assertEqual(files['iphone-device-id'].strip(), '00008140-0000FA4E0000D0E0')

    # Leo, 2026-11-26: "just now leo-prod review wanted to connect to the aziz test phone? why"
    def test_an_unknown_wifi_phone_is_someone_elses_and_is_skipped(self):
        devices = [device('00008140-0000FA4E0000D0E0', 'Leo iPhone', 'iPhone17,4', transport='localNetwork'),
                   device('00008150-0000FA4E0000D0E1', 'Aziz test phone', 'iPhone18,2', transport='localNetwork')]
        result, files = self.run_helpers(devices, 'DEFAULT_DEVICE_ID=00008140-0000FA4E0000D0E0; REQUESTED_DEVICE_ID=""\n'
                                         'review_resolve_phones; printf "T:%s\\n" "${REVIEW_TARGETS[@]}"; echo "$REVIEW_PHONE_STATUS"')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('T:00008140-0000FA4E0000D0E0\tLeo iPhone', result.stdout)
        self.assertNotIn('T:00008150', result.stdout)
        self.assertIn('Aziz test phone (00008150-0000FA4E0000D0E1): skipped, not registered on this Mac', result.stdout)
        self.assertNotIn('00008150', files.get('iphone-device-ids', ''))
        # The refusal and the connect are both audited, naming the agent that asked.
        audit = [line.split('\t') for line in files['iphone-connect-audit.log'].splitlines()]
        self.assertEqual([(row[2], row[4], row[5], row[6]) for row in audit],
                         [('lane-a', 'connect', 'owned', '00008140-0000FA4E0000D0E0'),
                          ('lane-a', 'refused', 'not-this-macs-phone', '00008150-0000FA4E0000D0E1')])
        self.assertEqual(audit[1][7:], ['Aziz test phone', 'localNetwork'])

    def test_a_known_wifi_phone_and_a_new_usb_phone_still_install(self):
        devices = [device('00008140-0000FA4E0000D0E0', 'iPhone', 'iPhone17,4', transport='localNetwork'),
                   device('00008110-000000000000001E', 'Spare', 'iPhone14,2', transport='wired')]
        result, files = self.run_helpers(devices, 'DEFAULT_DEVICE_ID=""; REQUESTED_DEVICE_ID=""\n'
                                         'review_resolve_phones; printf "T:%s\\n" "${REVIEW_TARGETS[@]}"',
                                         known='00008140-0000fa4e0000d0e0\tiPhone\tiPhone17,4\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('T:00008140-0000FA4E0000D0E0', result.stdout)
        self.assertIn('T:00008110-000000000000001E', result.stdout)
        self.assertIn('00008110-000000000000001E', files['iphone-device-ids'])

    def test_device_id_picks_an_unknown_wifi_phone_and_ignored_phones_stay_out(self):
        devices = [device('00008150-0000FA4E0000D0E1', 'Aziz test phone', 'iPhone18,2', transport='localNetwork'),
                   device('00008110-000000000000001E', 'Spare', 'iPhone14,2', transport='wired')]
        result, _ = self.run_helpers(devices, 'DEFAULT_DEVICE_ID=""; REQUESTED_DEVICE_ID=00008150-0000FA4E0000D0E1\n'
                                     'review_resolve_phones; printf "T:%s\\n" "${REVIEW_TARGETS[@]}"; echo "$REVIEW_PHONE_STATUS"',
                                     known='00008110-000000000000001E\tSpare\tiPhone14,2\n',
                                     ignored='# registered by mistake\n00008110-000000000000001e\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('T:00008150-0000FA4E0000D0E1', result.stdout)
        self.assertNotIn('T:00008110', result.stdout)
        self.assertIn('Spare (00008110-000000000000001E): skipped, listed in iphone-device-ids-ignored', result.stdout)

    def test_no_connected_phone_is_a_blocker(self):
        result, _ = self.run_helpers([], 'DEVICE_ID=""; DEFAULT_DEVICE_ID=""\nreview_resolve_phones')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('found no connected iPhone', result.stderr)

    def test_requested_phone_not_connected_fails(self):
        devices = [device('00008140-0000FA4E0000D0E0', 'iPhone', 'iPhone17,4')]
        result, _ = self.run_helpers(devices, 'DEVICE_ID=00008150-0000FA4E0000D0E1; REQUESTED_DEVICE_ID=$DEVICE_ID; DEFAULT_DEVICE_ID=""\n'
                                     'review_resolve_phones; echo "FAILED=$REVIEW_FAILED"')
        self.assertIn('FAILED=1', result.stdout)


class FleetSimulatorTests(unittest.TestCase):
    """--review never opens a simulator on the person's Mac: the simulator check runs on the fleet.

    review_fleet_simulator calls hq's scripts/verify-remote.sh (agent sign-in, a recording) and
    reports the evidence directory it prints; a failure is a blocker with the retry command.
    """

    def run_check(self, verify_body):
        func = re.search(r'\n(review_fleet_simulator\(\) \{\n.*?\n\})\n', RELOAD.read_text(), re.S).group(1)
        with tempfile.TemporaryDirectory() as temp:
            hq = Path(temp) / 'hq'
            (hq / 'scripts').mkdir(parents=True)
            evidence = Path(temp) / 'evidence'
            evidence.mkdir()
            verify = hq / 'scripts/verify-remote.sh'
            verify.write_text('#!/bin/sh\necho "$*" > "%s/args"\n' % temp + verify_body.replace('EVIDENCE', str(evidence)))
            verify.chmod(0o755)
            script = (f'set -u\nTAG=review-test\nREVIEW_VERIFY_REMOTE="{verify}"\nREVIEW_SIM_STATUS=""\n{func}\n'
                      'review_fleet_simulator; rc=$?; echo "STATUS=$REVIEW_SIM_STATUS"; exit $rc')
            result = subprocess.run(['bash', '-c', script], capture_output=True, text=True, timeout=30)
            args = (Path(temp) / 'args').read_text() if (Path(temp) / 'args').exists() else ''
            return result, args, evidence

    def test_reports_the_fleet_evidence_directory(self):
        result, args, evidence = self.run_check('echo "verify-remote: progress" >&2\necho EVIDENCE\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(args.split(), ['ios', '--tag', 'review-test', '--sign-in', 'agent', '--record-secs', '15'])
        self.assertIn(f'STATUS=fleet simulator, signed in (agent account): {evidence}', result.stdout)

    def test_a_failed_fleet_check_is_a_blocker_with_its_retry(self):
        result, _, _ = self.run_check('exit 1\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('STATUS=BLOCKED: the fleet simulator check failed', result.stdout)
        self.assertIn('verify-remote.sh ios --tag review-test --sign-in agent', result.stdout)

    def test_review_never_boots_a_local_simulator(self):
        text = RELOAD.read_text()
        handoff = re.search(r'\nreview_fleet_handoff\(\) \{\n.*?\n\}\n', text, re.S).group(0)
        self.assertIn('--device-only', handoff)
        self.assertNotIn('simctl boot', text[text.index('# --- --review'):text.index('# Keep the linked xcframework')])
        self.assertIn('RELOAD_SIMULATOR=0', text)

class FleetToolDiscoveryTests(unittest.TestCase):
    """Where --review finds the fleet installer and the simulator check, and that a team machine
    never falls back to building on the person's Mac."""

    def resolve(self, layout, explicit=False, ios_dev=False, cmux_ci=True):
        text = RELOAD.read_text()
        funcs = ''.join(re.search(r'\n(%s\(\) \{\n.*?\n\})\n' % n, text, re.S).group(1) + '\n'
                        for n in ('review_cmux_ci', 'review_resolve_fleet_tools', 'review_resolve_verify_remote'))
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            home = root / 'home'
            (home / '.local/bin').mkdir(parents=True)
            checkout = root / 'hq-checkout'
            release = root / 'hq-release'
            (checkout / 'build-fleet').mkdir(parents=True)
            (checkout / 'scripts').mkdir(parents=True)
            (release / 'scripts').mkdir(parents=True)
            if 'checkout' in layout:
                (checkout / 'build-fleet/ios-reload.py').write_text('')
                (checkout / 'scripts/verify-remote.sh').write_text('#!/bin/sh\n')
                (checkout / 'scripts/verify-remote.sh').chmod(0o755)
            (release / 'scripts/verify-remote.sh').write_text('#!/bin/sh\n')
            (release / 'scripts/verify-remote.sh').chmod(0o755)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            names = [str(checkout)] if 'checkout' in layout else []
            names.append(str(release))
            if cmux_ci:
                rows = ''.join(f'printf "%s\\tkind\\twhy\\n" "{n}"\n' for n in names)
                (home / '.local/bin/cmux-ci').write_text('#!/bin/sh\n[ "$1" = hq-root ] || exit 9\n' + rows)
                (home / '.local/bin/cmux-ci').chmod(0o755)
            if ios_dev:
                (home / '.local/bin/cmux-ios-dev').write_text('#!/bin/sh\n')
                (home / '.local/bin/cmux-ios-dev').chmod(0o755)
            env = dict(HOME=str(home), PATH=f"{bin_dir}:/usr/bin:/bin")
            if explicit:
                env['CMUX_HQ_ROOT'] = str(checkout)
            script = ('set -u\nREVIEW_IOS_RELOAD=()\nREVIEW_VERIFY_REMOTE=""\n' + funcs +
                      'review_resolve_fleet_tools; rc=$?; echo "RELOAD=${REVIEW_IOS_RELOAD[*]:-}"; '
                      'echo "VERIFY=$REVIEW_VERIFY_REMOTE"; exit $rc')
            result = subprocess.run(['bash', '-c', script], env=env, capture_output=True, text=True, timeout=30)
            return result, checkout, release, home

    def test_installed_ios_workflow_wins_over_an_hq_checkout(self):
        result, checkout, release, home = self.resolve('checkout', ios_dev=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'RELOAD={home}/.local/bin/cmux-ios-dev', result.stdout)
        self.assertIn(f'VERIFY={checkout}/scripts/verify-remote.sh', result.stdout)

    def test_explicit_hq_root_wins(self):
        result, checkout, _, _ = self.resolve('checkout', explicit=True, ios_dev=True)
        self.assertIn(f'RELOAD=/usr/bin/python3 {checkout}/build-fleet/ios-reload.py', result.stdout)

    def test_release_only_gives_the_simulator_check_but_no_installer(self):
        result, _, release, _ = self.resolve('release')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('RELOAD=\n', result.stdout)
        self.assertIn(f'VERIFY={release}/scripts/verify-remote.sh', result.stdout)

    def test_a_team_machine_without_an_installer_refuses_to_build_locally(self):
        text = RELOAD.read_text()
        block = text[text.index('if review_resolve_fleet_tools; then'):text.index('# Keep the linked xcframework')]
        self.assertIn('agents never build on this Mac', block)
        self.assertIn('install-ios-workflow.py', block)
        refuse = block.index('if [[ -n "$(review_cmux_ci)" ]]')
        self.assertLess(refuse, block.index('building locally'))


class LocalInstallLoopTests(unittest.TestCase):
    """The local --review loop must see a failed install as a failure (set -e inside the subshell)."""

    def run_loop(self, reload_device_body, no_auth=0):
        text = RELOAD.read_text()
        start = text.index('  for target in "${REVIEW_TARGETS[@]}"; do\n    DEVICE_ID=')
        loop = text[start:text.index('  done\n', start) + len('  done\n')]
        script = (f'set -euo pipefail\nREVIEW_NO_AUTH={no_auth}\nREVIEW_TARGETS=("UDID1\tPhone (Model, UDID1)")\nREVIEW_INSTALLED=()\nREVIEW_FAILED=0\n'
                  'REVIEW_PHONE_STATUS=""\nreview_phone_result() { REVIEW_PHONE_STATUS+="$1;"; }\n'
                  'reload_device() {\n' + reload_device_body + '\n}\n' + loop +
                  'echo "FAILED=$REVIEW_FAILED STATUS=$REVIEW_PHONE_STATUS"\n')
        return subprocess.run(['bash', '-c', script], capture_output=True, text=True, timeout=30)

    def test_a_failed_install_is_blocked_not_passed(self):
        result = self.run_loop('  false  # the install fails\n  echo "launched an older build"')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('FAILED=1', result.stdout)
        self.assertIn('BLOCKED, install or auth gate failed', result.stdout)
        self.assertNotIn('launched an older build', result.stdout)

    def test_a_good_install_passes(self):
        result = self.run_loop('  true')
        self.assertIn('FAILED=0', result.stdout)
        self.assertIn('installed, signed in', result.stdout)

    def test_a_no_auth_install_says_not_signed_in(self):
        result = self.run_loop('  true', no_auth=1)
        self.assertIn('FAILED=0', result.stdout)
        self.assertIn('installed, not signed in (--no-auth)', result.stdout)
        self.assertNotIn('signed in (iPhone auth gate PASS)', result.stdout)


class ReviewModeFlagTests(unittest.TestCase):
    """--review --no-auth is the explicit unauthenticated install; --manual-pairing is accepted and ignored."""

    def test_flags_need_review(self):
        for flag in ('--no-auth', '--manual-pairing'):
            with self.subTest(flag=flag):
                result = reload('--tag', 'review-test', flag)
                self.assertEqual(result.returncode, 2)
                self.assertIn('apply only to --review', result.stderr)

    def test_help_documents_both(self):
        out = reload('--help').stdout
        self.assertIn('--review --no-auth', out)
        self.assertIn('--manual-pairing is accepted and', out)

    def test_no_auth_passes_the_gate_only_when_passed(self):
        text = RELOAD.read_text()
        gate = text[text.index('# iPhone auth gate: installed-but-signed-out'):text.index('# Isolated per-tag simulator')]
        self.assertIn('"$REVIEW_NO_AUTH" -ne 1', gate)
        self.assertIn('CMUX_ALLOW_UNAUTHENTICATED_INSTALL', gate)
        review = text[text.index('if [[ "$REVIEW" -eq 1 ]]; then\n  # The review hand-off'):]
        review = review[:review.index('elif [[ -n "$REVIEW_WORKSPACE" ]]')]
        # Only the explicit flag sets NO_SIGN_IN on --review, and only after --no-sign-in itself is refused.
        self.assertLess(review.index('--review always installs'), review.index('NO_SIGN_IN=1'))
        self.assertIn('if [[ "$REVIEW_NO_AUTH" -eq 1 ]]; then', review)

    def test_no_auth_refuses_the_fleet_installer(self):
        text = RELOAD.read_text()
        self.assertIn('if [[ "$REVIEW_NO_AUTH" -eq 1 ]] && review_resolve_fleet_tools; then', text)
        self.assertIn('has no unauthenticated install', text)

    def test_no_auth_clears_the_tags_session_on_its_launch(self):
        text = RELOAD.read_text()
        self.assertIn('[[ "$REVIEW_NO_AUTH" -eq 1 ]] && clear_auth=(env DEVICECTL_CHILD_CMUX_UITEST_CLEAR_AUTH=1)', text)


if __name__ == '__main__':
    unittest.main()
