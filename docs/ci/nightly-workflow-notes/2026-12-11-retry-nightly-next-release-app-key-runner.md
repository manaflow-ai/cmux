# nightly.yml: retry-nightly-next runs on the secret-holding JIT VM

Moved out of nightly.yml to keep it under the workflow size guard (tests/test_ci_workflow_file_size.py).

The release App key (CMUX_RELEASE_APP_, #80259) is a signing-class secret: off owned Macs, on the one-job JIT VM the nightly's other secret-holding Linux jobs take (tests/test_ci_signing_owned_mac.py ClassificationTests).
