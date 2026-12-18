# daemon-test: build only the products its suites execute

The test targets this job's suites live in `tests/test_cmux_next_daemon_test_products.py`. Swift Build links one
statically linked `.xctest` per test target, so `swift build --build-tests` built every target's bundle and filled
the runner's disk for the three bundles the suites run. `CMUX_NEXT_DAEMON_TEST_PRODUCTS` names those products so
the job builds only the bundles its test suites execute.
