#!/usr/bin/env bash
# nightly.yml visual-gate-nightly: "Diff the states against the previous nightly". Moved out of the workflow to keep
# nightly.yml under its size budget; the step's env: still sets GH_TOKEN. The perl wrapper bounds the diff at 480 s in
# its own process group (macOS has no timeout(1)) and exits 142 when it cuts it.
perl -e '$t=shift; defined($p=fork) or die "fork $!"; if(!$p){setpgrp; exec @ARGV or die "exec $ARGV[0] $!\n"} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 480 python3 -I scripts/ci/desktop_visual_diff.py --head-root "$RUNNER_TEMP/visual-gate" --head-sha "$BUILD_SHA" --fetch-baseline --work "$RUNNER_TEMP/desktop-visual-baseline" --out "$GITHUB_STEP_SUMMARY"
