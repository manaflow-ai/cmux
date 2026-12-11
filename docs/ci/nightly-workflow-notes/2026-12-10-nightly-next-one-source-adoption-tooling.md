# nightly.yml: nightly-next-one source adoption uses prepared tooling

`nightly-next-one` prepares publication tooling before source adoption while the warm build checkout is deferred.
The adoption step must call the prepared `PUBLISH_TOOLING` path so host-mirror and ordinary checkout runs use the
same script location. The regression assertion in `tests/test_nightly_workflow_scripts_before_checkout.py` keeps the
step tied to that path.
