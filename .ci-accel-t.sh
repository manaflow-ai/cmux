bash tests/test_nightly_universal_build.sh; echo UNIV=$?
python3 tests/test_nightly_step_coverage.py > /tmp/cov-head.txt 2>&1; echo COV=$?
git show HEAD^:.github/workflows/nightly.yml > .github/workflows/nightly.yml
bash tests/test_nightly_universal_build.sh; echo UNIV_BASE=$?
python3 tests/test_nightly_step_coverage.py > /tmp/cov-base.txt 2>&1; echo COV_BASE=$?
git checkout -q HEAD -- .github/workflows/nightly.yml
diff <(grep -o "nightly.yml job [^\"]*" /tmp/cov-base.txt | tr ',' '\n') <(grep -o "nightly.yml job [^\"]*" /tmp/cov-head.txt | tr ',' '\n') | head -20; echo DIFFDONE
