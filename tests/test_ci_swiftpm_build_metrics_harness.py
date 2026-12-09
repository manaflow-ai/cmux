import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
NEW = ROOT / 'scripts/ci/swiftpm_build_metrics.py'
OLD = ROOT / 'scripts/ci/swiftpm_build_metrics_old.py'
FAKE = '''#!/usr/bin/env python3
import os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
if name != 'swift' or sys.argv[1:] == ['--version']:
    print({'swift': 'Swift version 6.2', 'xcodebuild': 'Xcode 26.6', 'xcrun': '26.6'}[name])
    raise SystemExit(0)
marker = pathlib.Path(os.environ['MARKER'])
if not marker.exists():
    marker.write_text('seen')
    print("<unknown>:0: error: file '/tmp/header.h' has been modified since the module file '/tmp/module.pcm' was built")
    raise SystemExit(1)
print('[1/2] Compiling Foo Foo.swift')
print('Build complete!')
'''

def run(wrapper, root):
    package = root / wrapper.stem
    package.mkdir()
    (package / '.build/debug').mkdir(parents=True)
    (package / '.build/Package.resolved').write_text('pins')
    bin_dir = root / (wrapper.stem + '-bin')
    bin_dir.mkdir()
    for name in ('swift', 'xcodebuild', 'xcrun'):
        path = bin_dir / name
        path.write_text(FAKE)
        path.chmod(0o755)
    output = root / (wrapper.stem + '-metrics')
    env = dict(os.environ, PATH=f'{bin_dir}:{os.environ["PATH"]}', MARKER=str(root / (wrapper.stem + '-marker')))
    result = subprocess.run([sys.executable, str(wrapper), '--role', 'daemon-test', '--output-dir', str(output), '--', 'swift', 'build', '--build-tests'], cwd=package, env=env, capture_output=True)
    receipt = json.loads((output / 'daemon-test.json').read_text())
    return result.returncode, receipt['attempts']

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    before = run(OLD, root)
    after = run(NEW, root)
    print(json.dumps({'before': {'failures': int(before[0] != 0), 'attempts': before[1]}, 'after': {'failures': int(after[0] != 0), 'attempts': after[1]}}))
    raise SystemExit(0 if before[0] != 0 and after[0] == 0 else 1)
