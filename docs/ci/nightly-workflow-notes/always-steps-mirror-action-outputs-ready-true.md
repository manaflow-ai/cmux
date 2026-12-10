# nightly.yml: if: always() && steps.mirror-action.outputs.ready == 'true'

Served or not: a step timeout can kill the mirror checkout before its own cleanup.
